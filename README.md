# BetterAPP

A better WhatsApp for VoiceOver users. An unofficial, VoiceOver-first native Mac client for WhatsApp. Not affiliated with or endorsed by WhatsApp or Meta.

A native macOS app (SwiftUI) for VoiceOver users. It links to your existing WhatsApp account as a linked device. There is no web page.

It talks to WhatsApp through a small Go helper built on the unofficial whatsmeow library. WhatsApp's terms do not allow unofficial clients, so the number can be temporarily or permanently banned. Use at your own risk.

## Build

Needs Xcode and Go (brew install go).

    cd ~/Desktop/Development/BetterAPP
    ./build.sh

This installs /Applications/Accessible WhatsApp Native.app.

## Link your account

1. Open the app. Type your phone number with country code.
2. Choose Get linking code. The app announces the 8-character code.
3. On your phone: WhatsApp, Linked devices, Link a device, Link with phone number instead, type the code.
4. Keep your phone unlocked until chats appear. Recent history syncs in the first minutes.

## Shortcuts

Go:
- Command 1: chat list. Command 2: message box. Command 3: messages.
- Command [ and ]: previous and next message. Up and Down arrows also move.
- Command F: search chats. Command Shift B: archived chats, and back.

Message:
- Command N: new message by phone number. Command Return: send.
- Command L: read the newest message. Command Shift T: say the open chat.
- Command Shift C: copy message text. Command Option Delete: delete your message for everyone.

Chat (acts on the chat you are on in the list, or the open chat):
- Command E: archive or unarchive. Command Shift P: pin or unpin.
- Command Shift M: mute or unmute. Command Shift U: mark read or unread.
- Command Shift Delete: delete chat. Command Shift G: leave group.
- Deleting and leaving ask for confirmation.

Calls:
- Command Shift D: decline an incoming call.

All of these are also in the menu bar.

## Notifications and calls

Messages and calls show desktop notifications and are spoken by VoiceOver. Muted chats stay quiet. Closing the window keeps BetterAPP running; click its Dock icon to bring it back. BetterAPP can show and decline incoming calls but cannot answer or place them. Answer on your phone.

## Security

Linking uses WhatsApp's own linked-device code. The code is single use, expires in minutes and must be typed on your own phone, so a phone number alone gives no access. Your linked session and messages are stored on this Mac in
~/Library/Application Support/BetterAPP (readable by your user only). Turn on FileVault so they are encrypted at rest. To revoke access, use Account, Unlink This Device, or Linked devices on your phone.

## What works

Linking by code, chat list, reading and sending text messages, incoming message announcements (VoiceOver announcement, system notification, Dock badge), reading chats as read.

## What does not work yet

Placing or answering calls, sending or playing photos, voice messages, files, calls, reactions, replies, group management, message search, older history beyond what WhatsApp syncs. Media messages show as labels like Photo or Voice message.

## Test list for VoiceOver

1. Launch: does VoiceOver read the link screen? Does focus land in the phone field?
2. Get linking code: is the code spoken clearly?
3. After linking: are chats announced and listed? Does each row read name, unread, last message, time?
4. Open a chat with Return: do messages read as sender, text, time? Does Command 3 and Command [ ] work?
5. Type a message and send with Return and with Command Return.
6. Receive a message: is it announced? In the open chat and in another chat?
7. Quit and reopen: still linked?
