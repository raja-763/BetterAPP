import SwiftUI
import AVFoundation
import UserNotifications

struct Chat: Identifiable, Hashable {
    let id: String
    var name: String
    var ts: Int
    var unread: Int
    var last: String
    var lastSender: String
    var isGroup: Bool
    var archived: Bool
    var pinned: Bool
    var muted: Bool
}

struct Msg: Identifiable, Hashable {
    let id: String
    var sender: String
    var fromMe: Bool
    var text: String
    var kind: String
    var ts: Int
}

struct CallRecord: Identifiable, Equatable {
    var id: String
    var jid: String
    var name: String
    var ts: Int
    var video: Bool
    var outcome: String

    var label: String {
        let kind = video ? "Video call" : "Voice call"
        let what: String
        switch outcome {
        case "declined": what = "declined"
        case "answered": what = "answered"
        default: what = "missed"
        }
        return "\(what.capitalized) \(kind.lowercased()) from \(name), \(timeString(ts))"
    }
}

struct IncomingCall: Equatable {
    var callID: String
    var from: String
    var name: String
    var video: Bool
}

enum Focus: Hashable {
    case search, composer, phone, chats, messages
}

enum Mode { case loading, link, main }

enum Confirm: Identifiable {
    case deleteChat(id: String, name: String)
    case leaveGroup(id: String, name: String)
    case deleteMessage(chat: String, id: String)
    var id: String {
        switch self {
        case .deleteChat(let i, _): return "dc" + i
        case .leaveGroup(let i, _): return "lg" + i
        case .deleteMessage(_, let i): return "dm" + i
        }
    }
}

func timeString(_ ts: Int) -> String {
    let d = Date(timeIntervalSince1970: TimeInterval(ts))
    let f = DateFormatter()
    f.dateFormat = Calendar.current.isDateInToday(d) ? "h:mm a" : "MMM d, h:mm a"
    return f.string(from: d)
}

func describe(_ m: Msg) -> String {
    [m.fromMe ? "You" : m.sender, m.text, timeString(m.ts)].filter { !$0.isEmpty }.joined(separator: ", ")
}

@MainActor
final class Model: ObservableObject {
    @Published var mode: Mode = .loading
    @Published var code: String?
    @Published var chats: [Chat] = []
    @Published var selected: String?
    @Published var messages: [Msg] = []
    @Published var draft = ""
    @Published var search = ""
    @Published var showNewChat = false
    @Published var showArchived = false
    @Published var confirm: Confirm?
    @Published var call: IncomingCall?
    @Published var calls: [CallRecord] = []
    @Published var showCalls = false
    @Published var showShortcuts = false
    @Published var showSettings = false
    @Published var recording = false
    @Published var contacts: [(jid: String, name: String, saved: Bool)] = []
    private var player: AVAudioPlayer?
    private var playerDelegate: PlayerDelegate?
    private var playingID: String?
    private var wantedAudio: String?
    private var recorder: AVAudioRecorder?
    private var recordURL: URL?
    private var recordChat: String?
    @Published var privacy: [String: String] = [:]
    @Published var blocked: [(jid: String, name: String)] = []
    @Published var profileName = ""
    private var codeTimer: Timer?
    private var linkPhone = ""
    @Published var focusTarget: Focus = .search
    @Published var focusToken = 0
    @Published var connection = ""
    @Published var messageSelection: String?
    private var awaitingFirstChats = false

    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var started = false
    private var restarts = 0
    private var ringTimer: Timer?

    // MARK: Derived

    var visibleChats: [Chat] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return chats
            .filter { $0.archived == showArchived }
            .filter { q.isEmpty || $0.name.lowercased().contains(q) || $0.last.lowercased().contains(q) }
            .sorted { ($0.pinned ? 1 : 0, $0.ts) > ($1.pinned ? 1 : 0, $1.ts) }
    }

    var archivedCount: Int { chats.filter(\.archived).count }

    var selectedName: String {
        guard let s = selected else { return "" }
        if let c = chats.first(where: { $0.id == s }) { return c.name }
        return "+" + s.split(separator: "@").first.map(String.init)!.filter(\.isNumber)
    }

    /// The chat the chat commands act on: the open one.
    var targetChat: Chat? { chats.first(where: { $0.id == selected }) }

    // MARK: Helper process

    func start() {
        guard !started else { return }
        started = true
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, _ in
            if !granted {
                Task { @MainActor in
                    self?.announce("Notifications are off. To get alerts for messages and calls, turn on notifications for BetterAPP in System Settings.")
                }
            }
        }

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = support.appendingPathComponent("BetterAPP")
        // Earlier builds used other folder names; move the data so the existing link survives.
        for old in ["AccessibleWhatsAppNative", "Hearsay"] {
            let o = support.appendingPathComponent(old)
            if !FileManager.default.fileExists(atPath: dir.path), FileManager.default.fileExists(atPath: o.path) {
                try? FileManager.default.moveItem(at: o, to: dir)
            }
        }
        guard let exe = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("awahelper"),
              FileManager.default.isExecutableFile(atPath: exe.path) else {
            announce("The WhatsApp helper is missing. Rebuild the app.")
            return
        }
        let p = Process()
        p.executableURL = exe
        p.arguments = [dir.path]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { return }
            Task { @MainActor in self?.consume(d) }
        }
        p.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.connection = "Restarting"
                self.restarts += 1
                if self.restarts > 5 {
                    self.announce("The WhatsApp helper keeps stopping. Quit and reopen BetterAPP.")
                    return
                }
                self.announce("Reconnecting.")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self.started = false
                self.start()
            }
        }
        do { try p.run() } catch { announce("Could not start the helper: \(error.localizedDescription)"); return }
        process = p
        input = inPipe.fileHandleForWriting
    }

    func stop() {
        send(["cmd": "quit"])
        process?.terminate()
    }

    func send(_ obj: [String: Any]) {
        guard let input, let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        input.write(data + Data([10]))
    }

    private func consume(_ d: Data) {
        buffer.append(d)
        while let i = buffer.firstIndex(of: 10) {
            let line = buffer.subdata(in: buffer.startIndex..<i)
            buffer.removeSubrange(buffer.startIndex...i)
            if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { handle(obj) }
        }
    }

    // MARK: Events

    private func handle(_ o: [String: Any]) {
        switch o["type"] as? String ?? "" {
        case "status": handleStatus(o)
        case "chats":
            let raw = o["chats"] as? [[String: Any]] ?? []
            chats = raw.map {
                Chat(id: $0["jid"] as? String ?? "", name: $0["name"] as? String ?? "",
                     ts: ($0["ts"] as? NSNumber)?.intValue ?? 0, unread: ($0["unread"] as? NSNumber)?.intValue ?? 0,
                     last: $0["last"] as? String ?? "", lastSender: $0["last_sender"] as? String ?? "",
                     isGroup: $0["is_group"] as? Bool ?? false, archived: $0["archived"] as? Bool ?? false,
                     pinned: $0["pinned"] as? Bool ?? false, muted: $0["muted"] as? Bool ?? false)
            }
            let total = chats.filter { !$0.archived && !$0.muted }.reduce(0) { $0 + $1.unread }
            NSApp.dockTile.badgeLabel = total > 0 ? String(total) : nil
            if awaitingFirstChats && !chats.isEmpty {
                awaitingFirstChats = false
                send(["cmd": "calls"])
                announce("\(visibleChats.count) chats. Press Command 1 for the chat list.")
                focusChats()
            }
        case "history":
            guard (o["chat"] as? String) == selected else { return }
            messages = (o["messages"] as? [[String: Any]] ?? []).map(parseMsg)
        case "message": handleIncoming(o)
        case "chats_changed":
            send(["cmd": "chats"])
            if let s = selected { send(["cmd": "history", "chat": s]) }
        case "sent":
            if (o["ok"] as? Bool) == true {
                if let c = o["chat"] as? String { send(["cmd": "history", "chat": c]) }
                send(["cmd": "chats"])
            } else {
                announce("Message not sent. " + (o["error"] as? String ?? ""))
            }
        case "action": handleAction(o)
        case "contacts":
            contacts = (o["contacts"] as? [[String: Any]] ?? []).map {
                (jid: $0["jid"] as? String ?? "", name: $0["name"] as? String ?? "", saved: $0["saved"] as? Bool ?? false)
            }
        case "audio": audioReady(o)
        case "settings":
            privacy = (o["privacy"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
            blocked = (o["blocked"] as? [[String: Any]] ?? []).map { (jid: $0["jid"] as? String ?? "", name: $0["name"] as? String ?? "") }
            profileName = o["push_name"] as? String ?? ""
        case "calls":
            calls = (o["calls"] as? [[String: Any]] ?? []).map {
                CallRecord(id: $0["id"] as? String ?? "", jid: $0["jid"] as? String ?? "", name: $0["name"] as? String ?? "Someone",
                           ts: ($0["ts"] as? NSNumber)?.intValue ?? 0, video: $0["video"] as? Bool ?? false,
                           outcome: $0["outcome"] as? String ?? "missed")
            }
        case "call": handleCall(o)
        case "call_ended":
            if call != nil, (o["call_id"] as? String) == call?.callID {
                endRinging()
                announce("Call ended.")
            }
        case "error": announce(o["text"] as? String ?? "Error")
        default: break
        }
    }

    private func parseMsg(_ m: [String: Any]) -> Msg {
        Msg(id: m["id"] as? String ?? UUID().uuidString, sender: m["sender"] as? String ?? "",
            fromMe: m["from_me"] as? Bool ?? false, text: m["text"] as? String ?? "",
            kind: m["kind"] as? String ?? "", ts: (m["ts"] as? NSNumber)?.intValue ?? 0)
    }

    private func handleStatus(_ o: [String: Any]) {
        let s = o["state"] as? String ?? ""
        switch s {
        case "unpaired":
            mode = .link
            code = nil
            announce("WhatsApp is not linked yet. Type your phone number, then choose Get linking code.")
            focus(.phone)
        case "pairing_code":
            let c = o["code"] as? String ?? ""
            let isNew = code != nil
            code = c
            scheduleCodeRotation()
            if isNew {
                announce("Your linking code was renewed. The new code is \(spell(c)).")
                return
            }
            announce("Your linking code is \(spell(c)). On your phone, open WhatsApp, Linked devices, Link a device, Link with phone number instead, and type the code.")
        case "paired":
            codeTimer?.invalidate()
            mode = .main
            announce("Linked. Loading your chats. This can take a couple of minutes.")
        case "connecting":
            if mode == .loading { mode = .main }
            connection = "Connecting"
        case "connected":
            mode = .main
            connection = ""
            awaitingFirstChats = true
            send(["cmd": "chats"])
            announce("Connected. Loading chats.")
        case "disconnected":
            connection = "Disconnected, reconnecting"
        default: break
        }
    }

    private func notify(title: String, body: String, urgent: Bool = false) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        if urgent { c.interruptionLevel = .timeSensitive }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    private func handleIncoming(_ o: [String: Any]) {
        let chat = o["chat"] as? String ?? ""
        let fromMe = o["from_me"] as? Bool ?? false
        let sender = o["sender"] as? String ?? ""
        let name = o["name"] as? String ?? ""
        let text = o["text"] as? String ?? ""
        let muted = chats.first(where: { $0.id == chat })?.muted ?? false
        send(["cmd": "chats"])
        let isOpen = chat == selected && NSApp.isActive
        if chat == selected {
            let m = parseMsg(["id": o["id"] as Any, "sender": sender, "from_me": fromMe, "text": text,
                              "kind": o["kind"] as Any, "ts": o["ts"] as Any])
            if !messages.contains(where: { $0.id == m.id }) { messages.append(m) }
            if !fromMe { send(["cmd": "open", "chat": chat]) }
        }
        guard !fromMe, !muted else { return }
        let who = sender == name ? name : "\(sender) in \(name)"
        if isOpen {
            announce("\(sender): \(text)")
        } else {
            announce("New message from \(who): \(text)")
            notify(title: name, body: sender == name ? text : "\(sender): \(text)")
        }
    }

    private func handleAction(_ o: [String: Any]) {
        let action = o["action"] as? String ?? ""
        guard (o["ok"] as? Bool) == true else {
            announce("Could not do that. " + (o["error"] as? String ?? ""))
            return
        }
        let chat = o["chat"] as? String ?? ""
        let name = chats.first(where: { $0.id == chat })?.name ?? "Chat"
        switch action {
        case "archive":
            if chat == selected { select(nil) }
        case "delete":
            if chat == selected { select(nil) }
            announce("\(name) deleted.")
        case "leave": announce("You left \(name).")
        case "revoke": announce("Message deleted for everyone.")
        default: break
        }
    }

    // MARK: Calls

    private func handleCall(_ o: [String: Any]) {
        let c = IncomingCall(callID: o["call_id"] as? String ?? "", from: o["from"] as? String ?? "",
                             name: o["name"] as? String ?? "Someone", video: o["video"] as? Bool ?? false)
        guard call?.callID != c.callID else { return }
        call = c
        let kind = c.video ? "video call" : "voice call"
        let text = "Incoming \(kind) from \(c.name). Command Shift D to decline. Answer on your phone, BetterAPP can't answer calls yet."
        announce(text)
        notify(title: "WhatsApp \(kind)", body: "\(c.name) is calling. Answer on your phone.", urgent: true)
        var repeats = 0
        ringTimer?.invalidate()
        ringTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { [weak self] t in
            Task { @MainActor in
                guard let self, self.call != nil, repeats < 6 else { t.invalidate(); self?.endRinging(); return }
                repeats += 1
                self.announce("\(c.name) is still calling.")
            }
        }
    }

    func toggleCallHistory() {
        showCalls.toggle()
        if showCalls {
            send(["cmd": "calls"])
            announce(calls.isEmpty ? "Call history. No calls yet." : "Call history. \(calls.count) calls. Press Escape or Command 1 to go back.")
        } else {
            announce("Chats.")
            focusChats()
        }
    }

    /// Open the chat with the person from a call, so you can message them back.
    func messageCaller(_ r: CallRecord) {
        showCalls = false
        select(r.jid)
        focus(.composer)
    }

    private func endRinging() {
        ringTimer?.invalidate()
        ringTimer = nil
        call = nil
    }

    func declineCall() {
        guard let c = call else { announce("No incoming call."); return }
        send(["cmd": "reject_call", "chat": c.from, "id": c.callID])
        announce("Call declined.")
        endRinging()
    }

    // MARK: Actions

    /// Linking codes stop working after a while, so get a fresh one every 5 minutes until the phone links.
    private func scheduleCodeRotation() {
        codeTimer?.invalidate()
        codeTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.mode == .link, !self.linkPhone.isEmpty else { return }
                self.send(["cmd": "pair", "phone": self.linkPhone])
            }
        }
    }

    // MARK: Voice messages

    func toggleRecording() {
        if recording { finishRecording(send: true); return }
        guard let chat = selected else { announce("Open a chat first, then record a voice message."); return }
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            Task { @MainActor in
                guard ok else {
                    self.announce("Microphone access is off. Turn it on for BetterAPP in System Settings, Privacy and Security, Microphone.")
                    return
                }
                let tmp = FileManager.default.temporaryDirectory
                var url = tmp.appendingPathComponent("voice-\(UUID().uuidString).caf")
                let opus: [String: Any] = [AVFormatIDKey: kAudioFormatOpus, AVSampleRateKey: 48000,
                                           AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 24000]
                var rec = try? AVAudioRecorder(url: url, settings: opus)
                if rec == nil || rec?.record() != true {
                    url = tmp.appendingPathComponent("voice-\(UUID().uuidString).m4a")
                    let aac: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000,
                                              AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 24000]
                    rec = try? AVAudioRecorder(url: url, settings: aac)
                    _ = rec?.record()
                }
                guard let r = rec, r.isRecording else {
                    self.announce("Could not start recording.")
                    return
                }
                self.recorder = r; self.recordURL = url; self.recordChat = chat; self.recording = true
                self.announce("Recording to \(self.selectedName). Press Shift Command R to send, or Option Command R to cancel.")
            }
        }
    }

    func finishRecording(send doSend: Bool) {
        guard recording, let r = recorder, let url = recordURL, let chat = recordChat else { return }
        let secs = Int(r.currentTime.rounded())
        r.stop()
        recording = false; recorder = nil; recordURL = nil; recordChat = nil
        if doSend && secs >= 1 {
            var path = url.path
            if url.pathExtension == "caf" {
                let ogg = url.deletingPathExtension().appendingPathExtension("ogg")
                do {
                    try OggOpus.convertRecordingToOgg(caf: url, to: ogg)
                    path = ogg.path
                } catch {
                    announce("Could not prepare the voice message. \(error)")
                    return
                }
                try? FileManager.default.removeItem(at: url)
            }
            send(["cmd": "send_audio", "chat": chat, "text": path, "id": String(secs)])
            announce("Sending voice message, \(secs) seconds.")
        } else {
            try? FileManager.default.removeItem(at: url)
            announce(doSend ? "Too short, not sent." : "Recording cancelled.")
        }
    }

    // MARK: Playing voice messages

    /// Play or pause: the selected message if it is a voice message, otherwise the newest one.
    func togglePlayback() {
        if let p = player, p.isPlaying { p.pause(); announce("Paused."); return }
        if let p = player, playingID != nil { p.play(); announce("Playing."); return }
        let pick = messages.first(where: { $0.id == messageSelection && ($0.kind == "voice" || $0.kind == "audio") })
            ?? messages.last(where: { $0.kind == "voice" || $0.kind == "audio" })
        guard let msg = pick, let chat = selected else { announce("No voice message in this chat."); return }
        wantedAudio = msg.id
        announce("Loading voice message from \(msg.fromMe ? "you" : msg.sender).")
        send(["cmd": "get_audio", "chat": chat, "id": msg.id])
    }

    func stopPlayback() {
        player?.stop(); player = nil; playingID = nil
    }

    private func audioReady(_ o: [String: Any]) {
        guard (o["id"] as? String) == wantedAudio else { return }
        guard (o["ok"] as? Bool) == true, let path = o["path"] as? String else {
            announce(o["error"] as? String ?? "Could not play the voice message.")
            return
        }
        do {
            var url = URL(fileURLWithPath: path)
            if url.pathExtension == "ogg" { url = try OggOpus.decodeToPlayable(url) }
            let p = try AVAudioPlayer(contentsOf: url)
            let d = PlayerDelegate { [weak self] in
                Task { @MainActor in
                    self?.player = nil; self?.playingID = nil
                    self?.announce("Finished.")
                }
            }
            p.delegate = d
            playerDelegate = d
            player = p
            playingID = wantedAudio
            p.play()
            announce("Playing, \(Int(p.duration.rounded())) seconds. Press Option Command P to pause.")
        } catch {
            announce("Could not play the voice message.")
        }
    }

    func loadOlder() {
        guard let chat = selected else { announce("Open a chat first."); return }
        send(["cmd": "older", "chat": chat])
        announce("Asking your phone for older messages and voice messages. Keep your phone connected. Give it a few seconds, then press Option Command P to play, or run this again to go further back.")
    }

    func openSettings() {
        send(["cmd": "settings"])
        showSettings = true
    }

    func setPrivacy(_ name: String, _ value: String) {
        privacy[name] = value
        send(["cmd": "set_privacy", "chat": name, "id": value])
        announce("Setting changed.")
    }

    func unblock(_ jid: String, name: String) {
        blocked.removeAll { $0.jid == jid }
        send(["cmd": "unblock", "chat": jid])
        announce("Unblocked \(name).")
    }

    func pair(_ phone: String) {
        linkPhone = phone
        announce("Requesting a linking code.")
        send(["cmd": "pair", "phone": phone])
    }

    func select(_ id: String?) {
        if let old = selected, old != id { send(["cmd": "close", "chat": old]) }
        selected = id
        messages = []
        messageSelection = nil
        guard let id else { return }
        send(["cmd": "open", "chat": id])
        send(["cmd": "history", "chat": id])
        send(["cmd": "chats"])
        let c = chats.first(where: { $0.id == id })
        announce("Opened \(c?.name ?? selectedName)." + ((c?.unread ?? 0) > 0 ? " \(c!.unread) unread." : "") + " Command 3 for messages, Command 2 to reply.")
    }

    func loadContacts() { send(["cmd": "contacts"]) }

    func open(chat jid: String) {
        showNewChat = false
        select(jid)
        focus(.composer)
    }

    func startChat(phone: String) {
        let digits = phone.filter(\.isNumber)
        guard digits.count >= 6 else { announce("That does not look like a phone number with country code."); return }
        showNewChat = false
        select(digits + "@s.whatsapp.net")
        focus(.composer)
    }

    func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let chat = selected, !text.isEmpty else { return }
        draft = ""
        send(["cmd": "send", "chat": chat, "text": text])
        announce("Sending.")
    }

    // Chat commands

    func toggleArchive() {
        guard let c = targetChat else { announce("No chat selected."); return }
        send(["cmd": "archive", "chat": c.id, "on": !c.archived])
        announce(c.archived ? "Unarchiving \(c.name)." : "Archiving \(c.name).")
    }

    func togglePin() {
        guard let c = targetChat else { announce("No chat selected."); return }
        send(["cmd": "pin", "chat": c.id, "on": !c.pinned])
        announce(c.pinned ? "Unpinned \(c.name)." : "Pinned \(c.name).")
    }

    func toggleMute() {
        guard let c = targetChat else { announce("No chat selected."); return }
        send(["cmd": "mute", "chat": c.id, "on": !c.muted])
        announce(c.muted ? "Unmuted \(c.name)." : "Muted \(c.name).")
    }

    func toggleRead() {
        guard let c = targetChat else { announce("No chat selected."); return }
        let markRead = c.unread > 0
        send(["cmd": "markread", "chat": c.id, "on": markRead])
        announce(markRead ? "Marked \(c.name) as read." : "Marked \(c.name) as unread.")
    }

    func askDeleteChat() {
        guard let c = targetChat else { announce("No chat selected."); return }
        confirm = .deleteChat(id: c.id, name: c.name)
    }

    func askLeaveGroup() {
        guard let c = targetChat, c.isGroup else { announce("This is not a group."); return }
        confirm = .leaveGroup(id: c.id, name: c.name)
    }

    func askDeleteMessage() {
        guard let chat = selected, let id = messageSelection,
              let m = messages.first(where: { $0.id == id }) else { announce("Focus a message first with Command 3."); return }
        guard m.fromMe else { announce("You can only delete your own messages."); return }
        confirm = .deleteMessage(chat: chat, id: id)
    }

    func perform(_ c: Confirm) {
        switch c {
        case .deleteChat(let id, _): send(["cmd": "delete", "chat": id])
        case .leaveGroup(let id, _): send(["cmd": "leave", "chat": id])
        case .deleteMessage(let chat, let id): send(["cmd": "revoke", "chat": chat, "id": id])
        }
    }

    func copyMessage() {
        guard let id = messageSelection, let m = messages.first(where: { $0.id == id }) else { announce("Focus a message first with Command 3."); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(m.text, forType: .string)
        announce("Copied.")
    }

    func toggleArchivedView() {
        showArchived.toggle()
        search = ""
        announce(showArchived ? "Archived chats. \(visibleChats.count) chats." : "Chats.")
        focusChats()
    }

    // MARK: Focus

    func focus(_ f: Focus) {
        focusTarget = f
        focusToken += 1
    }

    func focusChats() {
        if showCalls { showCalls = false }
        guard !visibleChats.isEmpty else { announce(chats.isEmpty ? "No chats loaded yet. WhatsApp may still be syncing." : "No chats here."); return }
        focus(.chats)
    }

    func focusMessages() {
        guard let last = messages.last else { announce("No messages. Open a chat first."); return }
        if messageSelection == nil { messageSelection = last.id }
        focus(.messages)
    }

    func moveMessage(_ delta: Int) {
        guard !messages.isEmpty else { announce("No messages. Open a chat first."); return }
        guard let cur = messages.firstIndex(where: { $0.id == messageSelection }) else { focusMessages(); return }
        let j = cur + delta
        guard messages.indices.contains(j) else { announce(delta < 0 ? "Oldest loaded message." : "Newest message."); return }
        messageSelection = messages[j].id
        focus(.messages)
    }

    func refreshFromPhone() {
        send(["cmd": "resync"])
        announce("Refreshing archived chats and contacts from your phone. This can take a minute.")
    }

    func readLast() {
        guard let m = messages.last else { announce("No messages. Open a chat first."); return }
        announce(describe(m))
    }

    func readTitle() {
        announce(selected == nil ? "No chat is open." : "Open chat: \(selectedName)")
    }

    func logout() { send(["cmd": "logout"]) }

    func spell(_ code: String) -> String {
        code.map { $0 == "-" ? "," : String($0) }.joined(separator: " ")
    }

    func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

final class PlayerDelegate: NSObject, AVAudioPlayerDelegate {
    let done: () -> Void
    init(_ done: @escaping () -> Void) { self.done = done }
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { done() }
}
