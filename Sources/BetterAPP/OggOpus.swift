import AVFoundation
import AudioToolbox

/// Reading and writing Ogg Opus, the format WhatsApp voice messages use.
/// macOS can encode and decode Opus packets but cannot open .ogg Opus files itself.
enum OggOpus {
    struct Failure: Error { let message: String }

    // MARK: Ogg framing

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var r = UInt32(i) << 24
        for _ in 0..<8 { r = (r & 0x8000_0000) != 0 ? (r << 1) ^ 0x04C1_1DB7 : r << 1 }
        return r
    }

    private static func crc(_ d: [UInt8]) -> UInt32 {
        var c: UInt32 = 0
        for b in d { c = (c << 8) ^ crcTable[Int(((c >> 24) & 0xFF) ^ UInt32(b))] }
        return c
    }

    private static func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xFF) } }
    private static func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }

    private static func page(flags: UInt8, granule: Int64, serial: UInt32, seq: UInt32, packets: [[UInt8]]) -> [UInt8] {
        var lacing: [UInt8] = []
        var body: [UInt8] = []
        for p in packets {
            var n = p.count
            while n >= 255 { lacing.append(255); n -= 255 }
            lacing.append(UInt8(n))
            body += p
        }
        var h: [UInt8] = Array("OggS".utf8) + [0, flags]
        h += (0..<8).map { UInt8((UInt64(bitPattern: granule) >> (8 * UInt64($0))) & 0xFF) }
        h += le32(serial) + le32(seq) + [0, 0, 0, 0] + [UInt8(lacing.count)] + lacing
        var all = h + body
        let c = crc(all)
        for (i, b) in le32(c).enumerated() { all[22 + i] = b }
        return all
    }

    /// Samples at 48 kHz in one Opus packet, from its table-of-contents byte.
    static func packetSamples(_ p: [UInt8]) -> Int {
        guard let toc = p.first else { return 0 }
        let config = Int(toc >> 3)
        let ms: Double
        switch config {
        case 0...11: ms = [10, 20, 40, 60][config % 4]
        case 12...15: ms = [10, 20][config % 2]
        default: ms = [2.5, 5, 10, 20][config % 4]
        }
        var frames = 1
        switch toc & 3 {
        case 1, 2: frames = 2
        case 3: frames = p.count > 1 ? Int(p[1] & 0x3F) : 1
        default: break
        }
        return Int(ms * 48.0) * frames
    }

    static func mux(packets: [[UInt8]], preSkip: UInt16 = 312, inputRate: UInt32 = 48000) -> Data {
        let serial = UInt32.random(in: 1...UInt32.max)
        var out: [UInt8] = []
        let head: [UInt8] = Array("OpusHead".utf8) + [1, 1] + le16(preSkip) + le32(inputRate) + le16(0) + [0]
        let vendor = Array("BetterAPP".utf8)
        let tags: [UInt8] = Array("OpusTags".utf8) + le32(UInt32(vendor.count)) + vendor + le32(0)
        out += page(flags: 2, granule: 0, serial: serial, seq: 0, packets: [head])
        out += page(flags: 0, granule: 0, serial: serial, seq: 1, packets: [tags])
        var seq: UInt32 = 2
        var granule: Int64 = Int64(preSkip)
        var i = 0
        while i < packets.count {
            var chunk: [[UInt8]] = []
            var segs = 0
            while i < packets.count {
                let p = packets[i]
                let need = p.count / 255 + 1
                if segs + need > 250 || chunk.count >= 25 { break }
                chunk.append(p); segs += need
                granule += Int64(packetSamples(p))
                i += 1
            }
            if chunk.isEmpty { chunk = [packets[i]]; granule += Int64(packetSamples(packets[i])); i += 1 }
            out += page(flags: i >= packets.count ? 4 : 0, granule: granule, serial: serial, seq: seq, packets: chunk)
            seq += 1
        }
        return Data(out)
    }

    /// Splits an Ogg Opus file into its header values and audio packets.
    static func demux(_ data: Data) throws -> (preSkip: Int, channels: Int, packets: [[UInt8]]) {
        let b = [UInt8](data)
        var pos = 0
        var packets: [[UInt8]] = []
        var partial: [UInt8] = []
        while pos + 27 <= b.count {
            guard b[pos] == 0x4F, b[pos + 1] == 0x67, b[pos + 2] == 0x67, b[pos + 3] == 0x53 else {
                throw Failure(message: "Not an Ogg file.")
            }
            let nseg = Int(b[pos + 26])
            guard pos + 27 + nseg <= b.count else { break }
            var p = pos + 27 + nseg
            for s in 0..<nseg {
                let n = Int(b[pos + 27 + s])
                guard p + n <= b.count else { break }
                partial += b[p..<(p + n)]
                p += n
                if n < 255 { packets.append(partial); partial = [] }
            }
            pos = p
        }
        guard packets.count >= 3, packets[0].starts(with: Array("OpusHead".utf8)), packets[0].count >= 12 else {
            throw Failure(message: "Not an Opus audio file.")
        }
        let channels = Int(packets[0][9])
        let preSkip = Int(packets[0][10]) | Int(packets[0][11]) << 8
        return (preSkip, channels, Array(packets.dropFirst(2)))
    }

    // MARK: Decode

    /// Decodes an Ogg Opus file to a playable 48 kHz mono CAF file next to it.
    static func decodeToPlayable(_ url: URL) throws -> URL {
        let parsed = try demux(try Data(contentsOf: url))
        var asbd = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
                                               mBytesPerPacket: 0, mFramesPerPacket: 960, mBytesPerFrame: 0,
                                               mChannelsPerFrame: UInt32(parsed.channels), mBitsPerChannel: 0, mReserved: 0)
        guard let inFormat = AVAudioFormat(streamDescription: &asbd),
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                            channels: AVAudioChannelCount(parsed.channels), interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat)
        else { throw Failure(message: "This Mac can't decode the audio.") }

        let outURL = url.deletingPathExtension().appendingPathExtension("caf")
        let file = try AVAudioFile(forWriting: outURL, settings: outFormat.settings)
        var skip = parsed.preSkip
        for p in parsed.packets where !p.isEmpty {
            let comp = AVAudioCompressedBuffer(format: inFormat, packetCapacity: 1, maximumPacketSize: p.count)
            p.withUnsafeBytes { comp.data.copyMemory(from: $0.baseAddress!, byteCount: p.count) }
            comp.packetCount = 1
            comp.byteLength = UInt32(p.count)
            comp.packetDescriptions![0] = AudioStreamPacketDescription(mStartOffset: 0,
                                              mVariableFramesInPacket: UInt32(packetSamples(p)), mDataByteSize: UInt32(p.count))
            let frames = AVAudioFrameCount(packetSamples(p))
            guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: frames) else { continue }
            var given = false
            var err: NSError?
            let status = converter.convert(to: pcm, error: &err) { _, st in
                if given { st.pointee = .noDataNow; return nil }
                given = true
                st.pointee = .haveData
                return comp
            }
            if status == .error || pcm.frameLength == 0 { continue }
            if skip > 0 {
                let drop = min(skip, Int(pcm.frameLength))
                skip -= drop
                if drop == Int(pcm.frameLength) { continue }
                let rest = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: pcm.frameLength - AVAudioFrameCount(drop))!
                rest.frameLength = pcm.frameLength - AVAudioFrameCount(drop)
                for c in 0..<Int(outFormat.channelCount) {
                    memcpy(rest.floatChannelData![c], pcm.floatChannelData![c] + drop, Int(rest.frameLength) * 4)
                }
                try file.write(from: rest)
            } else {
                try file.write(from: pcm)
            }
        }
        return outURL
    }

    // MARK: Encode

    /// Reads the Opus packets out of a CAF file recorded by AVAudioRecorder.
    static func packetsFromCAF(_ url: URL) throws -> [[UInt8]] {
        var fileID: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &fileID) == noErr, let f = fileID else {
            throw Failure(message: "Could not read the recording.")
        }
        defer { AudioFileClose(f) }
        var count: UInt64 = 0
        var size = UInt32(MemoryLayout<UInt64>.size)
        AudioFileGetProperty(f, kAudioFilePropertyAudioDataPacketCount, &size, &count)
        var maxSize: UInt32 = 0
        size = 4
        AudioFileGetProperty(f, kAudioFilePropertyPacketSizeUpperBound, &size, &maxSize)
        var packets: [[UInt8]] = []
        var buf = [UInt8](repeating: 0, count: Int(max(maxSize, 4096)))
        for i in 0..<Int64(count) {
            var n: UInt32 = 1
            var bytes = UInt32(buf.count)
            var desc = AudioStreamPacketDescription()
            guard AudioFileReadPacketData(f, false, &bytes, &desc, i, &n, &buf) == noErr, n == 1 else { continue }
            packets.append(Array(buf[Int(desc.mStartOffset)..<Int(desc.mStartOffset) + Int(desc.mDataByteSize)]))
        }
        return packets
    }

    static func convertRecordingToOgg(caf: URL, to ogg: URL) throws {
        let packets = try packetsFromCAF(caf)
        guard !packets.isEmpty else { throw Failure(message: "The recording was empty.") }
        try mux(packets: packets).write(to: ogg)
    }
}
