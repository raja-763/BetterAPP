import SwiftUI
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    // Keep running with the window closed so messages and calls still arrive.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { true }

    // Show desktop banners even while BetterAPP is in front.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler handler: @escaping (UNNotificationPresentationOptions) -> Void) {
        handler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler handler: @escaping () -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first?.makeKeyAndOrderFront(nil)
        handler()
    }
}

@main
struct BetterAPPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = Model()

    var body: some Scene {
        Window("BetterAPP", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 700, minHeight: 480)
                .onAppear { model.start() }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Message") { model.showNewChat = true }.keyboardShortcut("n")
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.openSettings() }.keyboardShortcut(",")
            }
            CommandGroup(replacing: .help) {
                Button("BetterAPP Keyboard Shortcuts") { model.showShortcuts = true }.keyboardShortcut("/", modifiers: [.command, .shift])
            }
            CommandMenu("Go") {
                Button("Chat List") { model.showSettings = false; model.focusChats() }.keyboardShortcut("1")
                Button("Settings") { if model.showSettings { model.showSettings = false } else { model.openSettings() } }.keyboardShortcut("3")
                Button("Message Box") { model.focus(.composer) }.keyboardShortcut("k")
                Button("Messages") { model.focusMessages() }.keyboardShortcut("j")
                Button("Previous Message") { model.moveMessage(-1) }.keyboardShortcut("[")
                Button("Next Message") { model.moveMessage(1) }.keyboardShortcut("]")
                Button("Search Chats") { model.focus(.search) }.keyboardShortcut("f")
                Button("Show Archived Chats or Back") { model.toggleArchivedView() }.keyboardShortcut("b", modifiers: [.command, .shift])
            }
            CommandMenu("Message") {
                Button("Send") { model.sendDraft() }.keyboardShortcut(.return, modifiers: .command)
                Button(model.recording ? "Send Voice Message" : "Record Voice Message") { model.toggleRecording() }.keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Play or Pause Voice Message") { model.togglePlayback() }.keyboardShortcut("p", modifiers: [.command, .option])
                Button("Load Older Messages and Voice Messages") { model.loadOlder() }.keyboardShortcut("o", modifiers: [.command, .option])
                Button("Cancel Voice Message") { model.finishRecording(send: false) }.keyboardShortcut("r", modifiers: [.command, .option])
                Button("Read Last Message") { model.readLast() }.keyboardShortcut("l")
                Button("Read Conversation Name") { model.readTitle() }.keyboardShortcut("t", modifiers: [.command, .shift])
                Button("Copy Message Text") { model.copyMessage() }.keyboardShortcut("c", modifiers: [.command, .shift])
                Button("Delete Message for Everyone") { model.askDeleteMessage() }.keyboardShortcut(.delete, modifiers: [.command, .option])
            }
            CommandMenu("Chat") {
                Button("Archive or Unarchive Chat") { model.toggleArchive() }.keyboardShortcut("e")
                Button("Pin or Unpin Chat") { model.togglePin() }.keyboardShortcut("p", modifiers: [.command, .shift])
                Button("Mute or Unmute Chat") { model.toggleMute() }.keyboardShortcut("m", modifiers: [.command, .shift])
                Button("Mark as Read or Unread") { model.toggleRead() }.keyboardShortcut("u", modifiers: [.command, .shift])
                Button("Delete Chat") { model.askDeleteChat() }.keyboardShortcut(.delete, modifiers: [.command, .shift])
                Button("Leave Group") { model.askLeaveGroup() }.keyboardShortcut("g", modifiers: [.command, .shift])
            }
            CommandMenu("Calls") {
                Button("Call History") { model.toggleCallHistory() }.keyboardShortcut("2")
                Button("Decline Incoming Call") { model.declineCall() }.keyboardShortcut("d", modifiers: [.command, .shift])
            }
            CommandMenu("Account") {
                Button("Refresh Archived Chats and Contacts") { model.refreshFromPhone() }
                Button("Unlink This Device") { model.logout() }
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: Model
    @FocusState private var focus: Focus?

    var body: some View {
        Group {
            switch model.mode {
            case .loading:
                ProgressView("Starting").accessibilityLabel("Starting BetterAPP")
            case .link:
                LinkView(model: model, focus: $focus)
            case .main:
                MainView(model: model, focus: $focus)
            }
        }
        .onChange(of: model.focusToken) { _, _ in focus = model.focusTarget }
        .sheet(isPresented: $model.showNewChat) { NewChatView(model: model) }
        .sheet(isPresented: $model.showShortcuts) { ShortcutsView(model: model) }
        .sheet(isPresented: $model.showSettings) { SettingsView(model: model) }
        .alert(item: $model.confirm) { c in
            switch c {
            case .deleteChat(_, let name):
                return Alert(title: Text("Delete chat with \(name)?"), message: Text("The chat is deleted from your devices."),
                             primaryButton: .destructive(Text("Delete")) { model.perform(c) }, secondaryButton: .cancel())
            case .leaveGroup(_, let name):
                return Alert(title: Text("Leave \(name)?"), message: Text("You will stop receiving messages from this group."),
                             primaryButton: .destructive(Text("Leave")) { model.perform(c) }, secondaryButton: .cancel())
            case .deleteMessage:
                return Alert(title: Text("Delete this message for everyone?"), message: Text("This cannot be undone."),
                             primaryButton: .destructive(Text("Delete")) { model.perform(c) }, secondaryButton: .cancel())
            }
        }
    }
}

struct LinkView: View {
    @ObservedObject var model: Model
    var focus: FocusState<Focus?>.Binding
    @State private var phone = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Link your WhatsApp account").font(.largeTitle).accessibilityAddTraits(.isHeader)
            Text("This links to your existing account as a linked device. No new account is created. Your phone must confirm the code, so the phone number alone gives no access.")
            TextField("Phone number with country code, digits only", text: $phone)
                .focused(focus, equals: .phone)
                .onSubmit { model.pair(phone) }
            Button("Get linking code") { model.pair(phone) }
                .disabled(phone.filter(\.isNumber).count < 6)
            if let code = model.code {
                Text(code)
                    .font(.system(size: 44, weight: .bold, design: .monospaced))
                    .textSelection(.enabled)
                    .accessibilityLabel("Your linking code is \(model.spell(code))")
                Text("On your phone: WhatsApp, Linked devices, Link a device, Link with phone number instead. Then type this code. The code renews itself every 5 minutes; you will hear the new one.")
            }
        }
        .padding(30)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { focus.wrappedValue = .phone }
    }
}

struct MainView: View {
    @ObservedObject var model: Model
    var focus: FocusState<Focus?>.Binding

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                TextField("Search chats", text: $model.search)
                    .focused(focus, equals: .search)
                    .padding(8)
                if model.showCalls {
                    CallsView(model: model)
                } else {
                    ChatListView(model: model, focus: focus)
                }
            }
            .frame(minWidth: 260, idealWidth: 330, maxWidth: 480)
            ChatView(model: model, focus: focus)
                .frame(minWidth: 380)
        }
        .overlay(alignment: .top) {
            if !model.connection.isEmpty {
                Text(model.connection).padding(6).background(.thinMaterial)
                    .accessibilityLabel("Connection: \(model.connection)")
            }
        }
    }
}

struct ChatListView: View {
    @ObservedObject var model: Model
    var focus: FocusState<Focus?>.Binding

    var body: some View {
        VStack(spacing: 0) {
            if model.showArchived {
                Button("Back to chats") { model.toggleArchivedView() }.padding(6)
            } else if model.archivedCount > 0 {
                Button("Archived chats, \(model.archivedCount)") { model.toggleArchivedView() }.padding(6)
            }
            List(model.visibleChats, selection: Binding(get: { model.selected }, set: { model.select($0) })) { c in
                ChatRow(chat: c, selected: c.id == model.selected).tag(c.id)
            }
            .focused(focus, equals: .chats)
            .accessibilityLabel(model.showArchived ? "Archived chats" : "Chat list")
            if model.chats.isEmpty {
                Text("No chats loaded yet. WhatsApp may still be syncing. Keep your phone unlocked and wait a few minutes.")
                    .padding(8)
            } else if model.visibleChats.isEmpty {
                Text(model.showArchived ? "No archived chats." : "No matching chats.").padding(8)
            }
        }
    }
}

struct ChatRow: View {
    let chat: Chat
    let selected: Bool

    var label: String {
        var parts = [chat.name]
        if chat.unread > 0 { parts.append("\(chat.unread) unread") }
        if chat.pinned { parts.append("pinned") }
        if chat.muted { parts.append("muted") }
        if !chat.last.isEmpty {
            parts.append(chat.isGroup && !chat.lastSender.isEmpty ? "\(chat.lastSender): \(chat.last)" : chat.last)
        }
        if chat.ts > 0 { parts.append(timeString(chat.ts)) }
        if selected { parts.append("open") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text(chat.name).bold()
            Text(chat.last).lineLimit(1).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}

struct ChatView: View {
    @ObservedObject var model: Model
    var focus: FocusState<Focus?>.Binding

    var body: some View {
        if model.selected == nil {
            Text("Choose a chat from the list, or press Command N for a new message.")
                .padding()
        } else {
            VStack(spacing: 0) {
                Text(model.selectedName)
                    .font(.title2).bold()
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                MessagesView(model: model, focus: focus)
                HStack {
                    TextField("Message to \(model.selectedName)", text: $model.draft)
                        .focused(focus, equals: .composer)
                        .onSubmit { model.sendDraft() }
                    Button("Send") { model.sendDraft() }
                        .disabled(model.draft.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(8)
            }
        }
    }
}

struct MessagesView: View {
    @ObservedObject var model: Model
    var focus: FocusState<Focus?>.Binding

    var body: some View {
        ScrollViewReader { proxy in
            List(model.messages, selection: $model.messageSelection) { m in
                MessageRow(msg: m).tag(m.id).id(m.id)
            }
            .focused(focus, equals: .messages)
            .accessibilityLabel("Messages")
            .onChange(of: model.messages.last?.id) { _, id in
                if let id { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
    }
}

struct MessageRow: View {
    let msg: Msg

    var body: some View {
        VStack(alignment: msg.fromMe ? .trailing : .leading, spacing: 2) {
            Text(msg.fromMe ? "You" : msg.sender).font(.caption).foregroundStyle(.secondary)
            Text(msg.text).textSelection(.enabled)
            Text(timeString(msg.ts)).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: msg.fromMe ? .trailing : .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(describe(msg))
        .accessibilityHint(msg.kind == "voice" || msg.kind == "audio" ? "Press Option Command P to play." : "")
    }
}

struct NewChatView: View {
    @ObservedObject var model: Model
    @State private var query = ""
    @FocusState private var focused: Bool

    struct Match: Identifiable { let id: String; let name: String; let note: String }

    var digits: String { query.filter(\.isNumber) }

    var matches: [Match] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "@", with: "")
        var out: [Match] = []
        var seen = Set<String>()
        if digits.count >= 6, q.allSatisfy({ $0.isNumber || " +-()".contains($0) }) {
            out.append(Match(id: digits + "@s.whatsapp.net", name: "+" + digits, note: "Phone number"))
            seen.insert(digits + "@s.whatsapp.net")
        }
        guard !q.isEmpty else { return out }
        for c in model.chats where !seen.contains(c.id) && c.name.lowercased().contains(q) {
            out.append(Match(id: c.id, name: c.name, note: c.isGroup ? "Group" : "Chat")); seen.insert(c.id)
        }
        for c in model.contacts where !seen.contains(c.jid) && (c.name.lowercased().contains(q) || (digits.count >= 3 && c.jid.contains(digits))) {
            out.append(Match(id: c.jid, name: c.name, note: c.saved ? "Contact" : "Seen on WhatsApp")); seen.insert(c.jid)
        }
        return Array(out.prefix(50))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New message").font(.title2).accessibilityAddTraits(.isHeader)
            TextField("Type a name, phone number with country code, or username", text: $query)
                .focused($focused)
                .onSubmit { if let m = matches.first { model.open(chat: m.id) } }
            Text("Press Return to open the first result, or use the list below. WhatsApp usernames can't be looked up by this app, but the name a person set for themselves is searched.")
                .font(.callout)
            if !query.isEmpty && matches.isEmpty {
                Text("No matches. For someone who isn't in your contacts, type their full phone number with country code.")
            }
            List(matches) { m in
                Button { model.open(chat: m.id) } label: {
                    VStack(alignment: .leading) { Text(m.name).bold(); Text(m.note) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(m.name), \(m.note)")
            }
            .accessibilityLabel("Results")
            .frame(minHeight: 160)
            HStack {
                Button("Cancel") { model.showNewChat = false }.keyboardShortcut(.cancelAction)
                Button("Open first result") { if let m = matches.first { model.open(chat: m.id) } }
                    .keyboardShortcut(.defaultAction).disabled(matches.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480, height: 440)
        .onAppear { focused = true; model.loadContacts() }
    }
}

struct CallsView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(spacing: 0) {
            Text("Call history").font(.title3).bold().padding(6).accessibilityAddTraits(.isHeader)
            Button("Back to chats") { model.toggleCallHistory() }.keyboardShortcut(.cancelAction).padding(.bottom, 6)
            if model.calls.isEmpty {
                Text("No calls yet. Incoming calls are listed here. Answer calls on your phone, BetterAPP can't answer or place calls.")
                    .padding(8)
            }
            List(model.calls) { c in
                Button { model.messageCaller(c) } label: {
                    VStack(alignment: .leading) {
                        Text(c.name).bold()
                        Text("\(c.outcome.capitalized) \(c.video ? "video" : "voice") call, \(timeString(c.ts))")
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(c.label + ". Press to message them.")
            }
            .accessibilityLabel("Call history")
        }
    }
}

struct ShortcutsView: View {
    @ObservedObject var model: Model
    static let items: [(String, String)] = [
        ("Command 1", "Chats"), ("Command 2", "Call history"), ("Command 3", "Settings"), ("Command K", "Message box"), ("Command J", "Messages"),
        ("Shift Command R", "Record or send voice message"), ("Option Command R", "Cancel voice message"), ("Option Command P", "Play or pause voice message"), ("Option Command O", "Load older messages and voice messages"),
        ("Command [ and ]", "Previous and next message"), ("Command F", "Search chats"),
        ("Shift Command B", "Archived chats"), ("Command N", "New message"), ("Command Return", "Send"),
        ("Command L", "Read last message"), ("Shift Command T", "Read conversation name"), ("Shift Command C", "Copy message text"),
        ("Option Command Delete", "Delete message for everyone"), ("Command E", "Archive or unarchive chat"),
        ("Shift Command P", "Pin or unpin chat"), ("Shift Command M", "Mute or unmute chat"),
        ("Shift Command U", "Mark read or unread"), ("Shift Command Delete", "Delete chat"),
        ("Shift Command G", "Leave group"), ("Shift Command D", "Decline incoming call"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Keyboard shortcuts").font(.title2).accessibilityAddTraits(.isHeader)
            List(Self.items, id: \.0) { item in
                Text("\(item.0): \(item.1)").accessibilityLabel("\(item.1): \(item.0)")
            }
            .accessibilityLabel("Shortcuts")
            Button("Close") { model.showShortcuts = false }.keyboardShortcut(.cancelAction).keyboardShortcut(.defaultAction)
        }
        .padding(20)
        .frame(width: 460, height: 460)
    }
}

struct SettingsView: View {
    @ObservedObject var model: Model

    private func picker(_ title: String, _ key: String, _ options: [(String, String)]) -> some View {
        Picker(title, selection: Binding(get: { model.privacy[key] ?? "" }, set: { model.setPrivacy(key, $0) })) {
            if model.privacy[key] == nil || model.privacy[key] == "" { Text("Loading").tag("") }
            ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Settings").font(.title2).accessibilityAddTraits(.isHeader)
            Form {
                Section("Privacy, same as your phone") {
                    picker("Last seen", "last", [("all", "Everyone"), ("contacts", "My contacts"), ("contact_blacklist", "My contacts except..."), ("none", "Nobody")])
                    picker("Profile photo", "profile", [("all", "Everyone"), ("contacts", "My contacts"), ("contact_blacklist", "My contacts except..."), ("none", "Nobody")])
                    picker("Status", "status", [("all", "Everyone"), ("contacts", "My contacts"), ("contact_blacklist", "My contacts except..."), ("none", "Nobody")])
                    picker("Who can add me to groups", "groupadd", [("all", "Everyone"), ("contacts", "My contacts"), ("contact_blacklist", "My contacts except..."), ("none", "Nobody")])
                    picker("Read receipts", "readreceipts", [("all", "On"), ("none", "Off")])
                    picker("Online status", "online", [("all", "Everyone"), ("match_last_seen", "Same as last seen")])
                    picker("Calls from unknown numbers", "calladd", [("all", "Everyone"), ("known", "Silence unknown callers")])
                    picker("Messages from unknown numbers", "messages", [("all", "Everyone"), ("contacts", "Contacts only")])
                }
                Section("Blocked contacts, \(model.blocked.count)") {
                    if model.blocked.isEmpty { Text("No blocked contacts.") }
                    ForEach(model.blocked, id: \.jid) { b in
                        Button("Unblock \(b.name)") { model.unblock(b.jid, name: b.name) }
                    }
                }
                Section("About") {
                    Text("Your WhatsApp name: \(model.profileName.isEmpty ? "not set" : model.profileName)")
                    Text("Chat archive, pin and mute state and contact names are copied from your phone. Notification sounds, wallpaper, theme and backups are not.")
                }
            }
            .formStyle(.grouped)
            Button("Close") { model.showSettings = false }.keyboardShortcut(.cancelAction).keyboardShortcut(.defaultAction)
        }
        .padding(20)
        .frame(width: 520, height: 560)
    }
}
