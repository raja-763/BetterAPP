// awahelper: talks to WhatsApp (via the unofficial whatsmeow library) and speaks
// JSON lines on stdin/stdout to the native Swift app.
package main

import (
	"bufio"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"os"
	"strconv"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"

	_ "github.com/mattn/go-sqlite3"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	"google.golang.org/protobuf/proto"
)

var (
	outMu  sync.Mutex
	db     *sql.DB
	cli    *whatsmeow.Client
	ctx    = context.Background()
	groups sync.Map // jid string -> subject

	pendingPhone string
	pairing      sync.Mutex
	activeChat   string
	activeMu     sync.Mutex
)

func emit(v any) {
	outMu.Lock()
	defer outMu.Unlock()
	b, _ := json.Marshal(v)
	os.Stdout.Write(append(b, '\n'))
}
func status(state string, extra map[string]any) {
	m := map[string]any{"type": "status", "state": state}
	for k, v := range extra {
		m[k] = v
	}
	emit(m)
}
func fail(text string) { emit(map[string]any{"type": "error", "text": text}) }

func initDB(dir string) error {
	var err error
	db, err = sql.Open("sqlite3", "file:"+filepath.Join(dir, "messages.db")+"?_busy_timeout=5000")
	if err != nil {
		return err
	}
	_, err = db.Exec(`
CREATE TABLE IF NOT EXISTS messages(
  chat TEXT NOT NULL, id TEXT NOT NULL, sender TEXT, sender_jid TEXT, from_me INTEGER,
  text TEXT, kind TEXT, ts INTEGER, PRIMARY KEY(chat,id));
CREATE TABLE IF NOT EXISTS chats(
  jid TEXT PRIMARY KEY, last_ts INTEGER DEFAULT 0, unread INTEGER DEFAULT 0);`)
	if err != nil {
		return err
	}
	db.Exec("ALTER TABLE messages ADD COLUMN media BLOB") // ignore "duplicate column"
	for _, col := range []string{"archived", "pinned", "muted"} {
		db.Exec("ALTER TABLE chats ADD COLUMN " + col + " INTEGER DEFAULT 0") // ignore "duplicate column"
	}
	return nil
}

// ---------- name helpers ----------

func normalize(j types.JID) types.JID {
	if j.Server == types.HiddenUserServer && cli != nil && cli.Store != nil && cli.Store.LIDs != nil {
		if pn, err := cli.Store.LIDs.GetPNForLID(ctx, j); err == nil && !pn.IsEmpty() {
			return pn
		}
	}
	return j
}

func contactName(j types.JID) string {
	j = normalize(j)
	if cli != nil && cli.Store != nil && cli.Store.Contacts != nil {
		if c, err := cli.Store.Contacts.GetContact(ctx, j.ToNonAD()); err == nil {
			for _, n := range []string{c.FullName, c.FirstName, c.PushName, c.BusinessName} {
				if n != "" {
					return n
				}
			}
		}
	}
	if j.Server == types.DefaultUserServer {
		return "+" + j.User
	}
	return j.User
}

func chatName(jid string) string {
	j, err := types.ParseJID(jid)
	if err != nil {
		return jid
	}
	if j.Server == types.GroupServer {
		if v, ok := groups.Load(jid); ok {
			return v.(string)
		}
		return "Group " + j.User
	}
	return contactName(j)
}

// ---------- message parsing and storage ----------

func extract(m *waE2E.Message) (kind, text string) {
	if m == nil {
		return "", ""
	}
	switch {
	case m.GetConversation() != "":
		return "text", m.GetConversation()
	case m.GetExtendedTextMessage() != nil:
		return "text", m.GetExtendedTextMessage().GetText()
	case m.GetImageMessage() != nil:
		return "image", withCaption("Photo", m.GetImageMessage().GetCaption())
	case m.GetVideoMessage() != nil:
		return "video", withCaption("Video", m.GetVideoMessage().GetCaption())
	case m.GetAudioMessage() != nil:
		if m.GetAudioMessage().GetPTT() {
			return "voice", "Voice message"
		}
		return "audio", "Audio"
	case m.GetDocumentMessage() != nil:
		return "document", withCaption("Document "+m.GetDocumentMessage().GetFileName(), m.GetDocumentMessage().GetCaption())
	case m.GetStickerMessage() != nil:
		return "sticker", "Sticker"
	case m.GetLocationMessage() != nil:
		return "location", "Location"
	case m.GetContactMessage() != nil:
		return "contact", "Contact " + m.GetContactMessage().GetDisplayName()
	}
	return "", ""
}
func withCaption(label, caption string) string {
	if caption != "" {
		return label + ": " + caption
	}
	return label
}

type stored struct {
	Chat, ID, Sender, SenderJID, Text, Kind string
	FromMe                                  bool
	TS                                      int64
	Media                                   []byte
}

func store1(s stored, unreadIncr bool) bool {
	res, err := db.Exec(`INSERT OR IGNORE INTO messages(chat,id,sender,sender_jid,from_me,text,kind,ts) VALUES(?,?,?,?,?,?,?,?)`,
		s.Chat, s.ID, s.Sender, s.SenderJID, boolInt(s.FromMe), s.Text, s.Kind, s.TS)
	if err != nil {
		return false
	}
	if len(s.Media) > 0 {
		db.Exec(`UPDATE messages SET media=? WHERE chat=? AND id=?`, s.Media, s.Chat, s.ID)
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return false
	}
	inc := 0
	if unreadIncr {
		inc = 1
	}
	db.Exec(`INSERT INTO chats(jid,last_ts,unread) VALUES(?,?,?) ON CONFLICT(jid) DO UPDATE SET last_ts=MAX(last_ts,excluded.last_ts), unread=unread+?`,
		s.Chat, s.TS, inc, inc)
	return true
}
func boolInt(b bool) int {
	if b {
		return 1
	}
	return 0
}

func fromEvent(e *events.Message) (stored, bool) {
	if e.Info.Chat.Server == types.BroadcastServer || e.Info.Chat.Server == types.NewsletterServer {
		return stored{}, false
	}
	kind, text := extract(e.Message)
	if text == "" {
		return stored{}, false
	}
	chat := normalize(e.Info.Chat).ToNonAD().String()
	sender := "You"
	if !e.Info.IsFromMe {
		if e.Info.IsGroup {
			sender = contactName(e.Info.Sender)
			if sender == "" || strings.HasPrefix(sender, "+") && e.Info.PushName != "" {
				sender = e.Info.PushName
			}
		} else {
			sender = chatName(chat)
		}
	}
	var media []byte
	if am := e.Message.GetAudioMessage(); am != nil {
		media, _ = proto.Marshal(am)
	}
	return stored{Chat: chat, ID: e.Info.ID, Sender: sender, SenderJID: e.Info.Sender.ToNonAD().String(),
		Text: text, Kind: kind, FromMe: e.Info.IsFromMe, TS: e.Info.Timestamp.Unix(), Media: media}, true
}

func handle(evt any) {
	defer func() {
		if r := recover(); r != nil {
			fmt.Fprintln(os.Stderr, "recovered:", r)
		}
	}()
	switch e := evt.(type) {
	case *events.QR:
		pairing.Lock()
		phone := pendingPhone
		pendingPhone = ""
		pairing.Unlock()
		if phone != "" {
			code, err := cli.PairPhone(ctx, phone, true, whatsmeow.PairClientChrome, "Chrome (Mac OS)")
			if err != nil {
				fail("Could not get a linking code: " + err.Error())
				return
			}
			status("pairing_code", map[string]any{"code": code})
		}
	case *events.PairSuccess:
		status("paired", nil)
	case *events.Connected:
		status("connected", nil)
		go refreshGroups()
		go resyncAppState(false)
	case *events.Contact, *events.PushName, *events.AppStateSyncComplete:
		scheduleChatsChanged()
	case *events.Disconnected:
		status("disconnected", nil)
	case *events.LoggedOut:
		status("unpaired", nil)
	case *events.Message:
		s, ok := fromEvent(e)
		if !ok {
			return
		}
		activeMu.Lock()
		active := activeChat
		activeMu.Unlock()
		if store1(s, !s.FromMe && s.Chat != active) {
			emit(map[string]any{"type": "message", "chat": s.Chat, "name": chatName(s.Chat), "sender": s.Sender,
				"text": s.Text, "kind": s.Kind, "from_me": s.FromMe, "ts": s.TS, "id": s.ID, "active": s.Chat == active})
		}
	case *events.Archive:
		setFlag(normalize(e.JID).ToNonAD().String(), "archived", e.Action.GetArchived())
	case *events.Pin:
		setFlag(normalize(e.JID).ToNonAD().String(), "pinned", e.Action.GetPinned())
	case *events.Mute:
		setFlag(normalize(e.JID).ToNonAD().String(), "muted", e.Action.GetMuted())
	case *events.MarkChatAsRead:
		jid := normalize(e.JID).ToNonAD().String()
		if e.Action.GetRead() {
			db.Exec(`UPDATE chats SET unread=0 WHERE jid=?`, jid)
		} else {
			db.Exec(`UPDATE chats SET unread=MAX(unread,1) WHERE jid=?`, jid)
		}
		emit(map[string]any{"type": "chats_changed"})
	case *events.DeleteChat:
		jid := normalize(e.JID).ToNonAD().String()
		db.Exec(`DELETE FROM messages WHERE chat=?`, jid)
		db.Exec(`DELETE FROM chats WHERE jid=?`, jid)
		emit(map[string]any{"type": "chats_changed"})
	case *events.CallOffer:
		_, video := e.Data.GetOptionalChildByTag("video")
		recordCall(e.CallID, e.From, video, "missed")
		emit(map[string]any{"type": "call", "name": contactName(e.From), "from": e.From.String(), "call_id": e.CallID, "video": video})
	case *events.CallOfferNotice:
		recordCall(e.CallID, e.From, e.Media == "video", "missed")
		emit(map[string]any{"type": "call", "name": contactName(e.From), "from": e.From.String(), "call_id": e.CallID,
			"video": e.Media == "video", "group": e.Type == "group"})
	case *events.CallTerminate:
		emit(map[string]any{"type": "call_ended", "call_id": e.CallID})
	case *events.CallReject:
		emit(map[string]any{"type": "call_ended", "call_id": e.CallID})
	case *events.CallAccept:
		setCallOutcome(e.CallID, "answered")
		emit(map[string]any{"type": "call_ended", "call_id": e.CallID})
	case *events.HistorySync:
		n := 0
		for _, conv := range e.Data.GetConversations() {
			jid, err := types.ParseJID(conv.GetID())
			if err != nil || jid.Server == types.BroadcastServer || jid.Server == types.NewsletterServer {
				continue
			}
			cj := normalize(jid).ToNonAD().String()
			db.Exec(`INSERT INTO chats(jid,last_ts,unread,archived,pinned) VALUES(?,?,0,?,?)
			  ON CONFLICT(jid) DO UPDATE SET last_ts=MAX(last_ts,excluded.last_ts), archived=excluded.archived, pinned=excluded.pinned`,
				cj, int64(conv.GetLastMsgTimestamp()), boolInt(conv.GetArchived()), boolInt(conv.GetPinned() > 0))
			for _, hm := range conv.GetMessages() {
				ev, err := cli.ParseWebMessage(jid, hm.GetMessage())
				if err != nil {
					continue
				}
				if s, ok := fromEvent(ev); ok {
					if store1(s, false) {
						n++
					}
				}
			}
			if u := conv.GetUnreadCount(); u > 0 {
				db.Exec(`INSERT INTO chats(jid,last_ts,unread) VALUES(?,0,?) ON CONFLICT(jid) DO UPDATE SET unread=?`,
					normalize(jid).ToNonAD().String(), u, u)
			}
		}
		emit(map[string]any{"type": "chats_changed", "imported": n})
	}
}

// resyncAppState pulls archive, pin, mute, read and contact state from WhatsApp once per install
// (or whenever forced), so chats archived on the phone show up here.
func resyncAppState(force bool) {
	db.Exec(`CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT)`)
	var v string
	if !force && db.QueryRow(`SELECT v FROM meta WHERE k='appstate_full_v2'`).Scan(&v) == nil {
		return
	}
	ok := true
	for _, name := range appstate.AllPatchNames {
		if err := cli.FetchAppState(ctx, name, true, false); err != nil {
			ok = false
		}
	}
	if ok {
		db.Exec(`INSERT OR REPLACE INTO meta(k,v) VALUES('appstate_full_v2','1')`)
	}
	emit(map[string]any{"type": "chats_changed"})
}

func refreshGroups() {
	gs, err := cli.GetJoinedGroups(ctx)
	if err != nil {
		return
	}
	for _, g := range gs {
		groups.Store(g.JID.String(), g.Name)
	}
	emit(map[string]any{"type": "chats_changed"})
}

// ---------- commands ----------

func parseTarget(s string) (types.JID, error) {
	if strings.Contains(s, "@") {
		return types.ParseJID(s)
	}
	digits := regexp.MustCompile(`\D`).ReplaceAllString(s, "")
	if len(digits) < 6 {
		return types.JID{}, fmt.Errorf("that does not look like a phone number with country code")
	}
	return types.NewJID(digits, types.DefaultUserServer), nil
}

func safely(f func()) {
	defer func() {
		if r := recover(); r != nil {
			fail(fmt.Sprint("internal error: ", r))
		}
	}()
	f()
}

func cmdChats() {
	rows, err := db.Query(`SELECT c.jid, c.last_ts, c.unread, c.archived, c.pinned, c.muted,
	  COALESCE((SELECT text FROM messages m WHERE m.chat=c.jid ORDER BY ts DESC LIMIT 1),''),
	  COALESCE((SELECT sender FROM messages m WHERE m.chat=c.jid ORDER BY ts DESC LIMIT 1),''),
	  COALESCE((SELECT sender_jid FROM messages m WHERE m.chat=c.jid ORDER BY ts DESC LIMIT 1),''),
	  COALESCE((SELECT from_me FROM messages m WHERE m.chat=c.jid ORDER BY ts DESC LIMIT 1),0)
	  FROM chats c ORDER BY c.last_ts DESC LIMIT 1000`)
	if err != nil {
		fail(err.Error())
		return
	}
	defer rows.Close()
	list := []map[string]any{}
	for rows.Next() {
		var jid, last, who, whoJID string
		var ts, unread, archived, pinned, muted, lastMine int64
		rows.Scan(&jid, &ts, &unread, &archived, &pinned, &muted, &last, &who, &whoJID, &lastMine)
		who = senderName(who, whoJID, lastMine == 1)
		list = append(list, map[string]any{"jid": jid, "name": chatName(jid), "ts": ts, "unread": unread,
			"last": last, "last_sender": who, "is_group": strings.HasSuffix(jid, "@g.us"),
			"archived": archived == 1, "pinned": pinned == 1, "muted": muted == 1})
	}
	sort.SliceStable(list, func(i, j int) bool { return list[i]["ts"].(int64) > list[j]["ts"].(int64) })
	emit(map[string]any{"type": "chats", "chats": list})
}

func cmdHistory(chat string, limit int) {
	rows, err := db.Query(`SELECT id, sender, sender_jid, from_me, text, kind, ts FROM messages WHERE chat=? ORDER BY ts DESC LIMIT ?`, chat, limit)
	if err != nil {
		fail(err.Error())
		return
	}
	defer rows.Close()
	msgs := []map[string]any{}
	for rows.Next() {
		var id, sender, senderJID, text, kind string
		var fromMe int
		var ts int64
		rows.Scan(&id, &sender, &senderJID, &fromMe, &text, &kind, &ts)
		sender = senderName(sender, senderJID, fromMe == 1)
		msgs = append(msgs, map[string]any{"id": id, "sender": sender, "from_me": fromMe == 1, "text": text, "kind": kind, "ts": ts})
	}
	for i, j := 0, len(msgs)-1; i < j; i, j = i+1, j-1 {
		msgs[i], msgs[j] = msgs[j], msgs[i]
	}
	emit(map[string]any{"type": "history", "chat": chat, "name": chatName(chat), "messages": msgs})
}

func cmdRead(chat string) {
	activeMu.Lock()
	activeChat = chat
	activeMu.Unlock()
	db.Exec(`UPDATE chats SET unread=0 WHERE jid=?`, chat)
	if cli == nil || !cli.IsLoggedIn() {
		return
	}
	cj, err := types.ParseJID(chat)
	if err != nil {
		return
	}
	rows, err := db.Query(`SELECT id, sender_jid FROM messages WHERE chat=? AND from_me=0 ORDER BY ts DESC LIMIT 20`, chat)
	if err != nil {
		return
	}
	defer rows.Close()
	bySender := map[string][]types.MessageID{}
	for rows.Next() {
		var id, sj string
		rows.Scan(&id, &sj)
		bySender[sj] = append(bySender[sj], id)
	}
	for sj, ids := range bySender {
		sender, err := types.ParseJID(sj)
		if err != nil {
			continue
		}
		cli.MarkRead(ctx, ids, time.Now(), cj, sender)
	}
}

func setFlag(jid, col string, on bool) {
	db.Exec(`INSERT INTO chats(jid) VALUES(?) ON CONFLICT(jid) DO NOTHING`, jid)
	db.Exec(`UPDATE chats SET `+col+`=? WHERE jid=?`, boolInt(on), jid)
	emit(map[string]any{"type": "chats_changed"})
}

func lastKey(chat string) (time.Time, *waCommon.MessageKey) {
	var id, sj string
	var fromMe int
	var ts int64
	err := db.QueryRow(`SELECT id, sender_jid, from_me, ts FROM messages WHERE chat=? ORDER BY ts DESC LIMIT 1`, chat).Scan(&id, &sj, &fromMe, &ts)
	if err != nil {
		return time.Now(), nil
	}
	key := &waCommon.MessageKey{RemoteJID: proto.String(chat), FromMe: proto.Bool(fromMe == 1), ID: proto.String(id)}
	if strings.HasSuffix(chat, "@g.us") && fromMe == 0 {
		key.Participant = proto.String(sj)
	}
	return time.Unix(ts, 0), key
}

func report(action string, err error, chat string) {
	if err != nil {
		emit(map[string]any{"type": "action", "action": action, "ok": false, "error": err.Error(), "chat": chat})
		return
	}
	emit(map[string]any{"type": "action", "action": action, "ok": true, "chat": chat})
	emit(map[string]any{"type": "chats_changed"})
}

func cmdManage(action, chat, id string, on bool) {
	if cli == nil || !cli.IsConnected() {
		report(action, fmt.Errorf("not connected to WhatsApp yet"), chat)
		return
	}
	jid, err := types.ParseJID(chat)
	if err != nil {
		report(action, err, chat)
		return
	}
	ts, key := lastKey(chat)
	switch action {
	case "archive":
		err = cli.SendAppState(ctx, appstate.BuildArchive(jid, on, ts, key))
		if err == nil {
			setFlag(chat, "archived", on)
		}
	case "pin":
		err = cli.SendAppState(ctx, appstate.BuildPin(jid, on))
		if err == nil {
			setFlag(chat, "pinned", on)
		}
	case "mute":
		err = cli.SendAppState(ctx, appstate.BuildMute(jid, on, 8*time.Hour*24*365))
		if err == nil {
			setFlag(chat, "muted", on)
		}
	case "markread":
		err = cli.SendAppState(ctx, appstate.BuildMarkChatAsRead(jid, on, ts, key))
		if err == nil {
			if on {
				db.Exec(`UPDATE chats SET unread=0 WHERE jid=?`, chat)
			} else {
				db.Exec(`UPDATE chats SET unread=MAX(unread,1) WHERE jid=?`, chat)
			}
		}
	case "delete":
		err = cli.SendAppState(ctx, appstate.BuildDeleteChat(jid, ts, key, false))
		if err == nil {
			db.Exec(`DELETE FROM messages WHERE chat=?`, chat)
			db.Exec(`DELETE FROM chats WHERE jid=?`, chat)
		}
	case "leave":
		err = cli.LeaveGroup(ctx, jid)
	case "revoke":
		_, err = cli.RevokeMessage(ctx, jid, id)
		if err == nil {
			db.Exec(`UPDATE messages SET text='This message was deleted', kind='deleted' WHERE chat=? AND id=?`, chat, id)
		}
	}
	report(action, err, chat)
}

func cmdSend(target, text string) {
	if cli == nil || !cli.IsConnected() {
		emit(map[string]any{"type": "sent", "ok": false, "error": "Not connected to WhatsApp yet."})
		return
	}
	jid, err := parseTarget(target)
	if err != nil {
		emit(map[string]any{"type": "sent", "ok": false, "error": err.Error()})
		return
	}
	resp, err := cli.SendMessage(ctx, jid, &waE2E.Message{Conversation: proto.String(text)})
	if err != nil {
		emit(map[string]any{"type": "sent", "ok": false, "error": err.Error()})
		return
	}
	chat := normalize(jid).ToNonAD().String()
	store1(stored{Chat: chat, ID: resp.ID, Sender: "You", Text: text, Kind: "text", FromMe: true, TS: resp.Timestamp.Unix()}, false)
	emit(map[string]any{"type": "sent", "ok": true, "chat": chat})
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: awahelper <data dir>")
		os.Exit(2)
	}
	dir := os.Args[1]
	os.MkdirAll(dir, 0o700)
	if err := initDB(dir); err != nil {
		fail("Could not open message database: " + err.Error())
		os.Exit(1)
	}
	container, err := sqlstore.New(ctx, "sqlite3", "file:"+filepath.Join(dir, "session.db")+"?_foreign_keys=on&_busy_timeout=5000", waLog.Noop)
	if err != nil {
		fail("Could not open session database: " + err.Error())
		os.Exit(1)
	}
	for _, f := range []string{"session.db", "messages.db"} { // readable by this user only
		os.Chmod(filepath.Join(dir, f), 0o600)
	}
	device, err := container.GetFirstDevice(ctx)
	if err != nil {
		fail(err.Error())
		os.Exit(1)
	}
	store.DeviceProps.Os = proto.String("Accessible WhatsApp")
	cli = whatsmeow.NewClient(device, waLog.Noop)
	cli.EmitAppStateEventsOnFullSync = true
	cli.AddEventHandler(handle)

	if cli.Store.ID != nil {
		status("connecting", nil)
		if err := cli.Connect(); err != nil {
			fail("Could not connect: " + err.Error())
		}
	} else {
		status("unpaired", nil)
	}

	sc := bufio.NewScanner(os.Stdin)
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	for sc.Scan() {
		var c struct {
			Cmd, Phone, Chat, Text, ID string
			Limit                      int
			On                         bool
		}
		if json.Unmarshal(sc.Bytes(), &c) != nil {
			continue
		}
		switch c.Cmd {
		case "pair":
			if cli.Store.ID != nil {
				fail("Already linked.")
				continue
			}
			phone := regexp.MustCompile(`\D`).ReplaceAllString(c.Phone, "")
			pairing.Lock()
			pendingPhone = phone
			pairing.Unlock()
			cli.Disconnect()
			status("connecting", nil)
			if err := cli.Connect(); err != nil {
				fail("Could not connect: " + err.Error())
			}
		case "chats":
			safely(cmdChats)
		case "history":
			if c.Limit == 0 {
				c.Limit = 60
			}
			cmdHistory(c.Chat, c.Limit)
		case "open":
			cmdRead(c.Chat)
		case "close":
			activeMu.Lock()
			activeChat = ""
			activeMu.Unlock()
		case "send":
			go cmdSend(c.Chat, c.Text)
		case "archive", "pin", "mute", "markread", "delete", "leave", "revoke":
			go cmdManage(c.Cmd, c.Chat, c.ID, c.On)
		case "reject_call":
			if from, err := types.ParseJID(c.Chat); err == nil {
				if err := cli.RejectCall(ctx, from, c.ID); err != nil {
					fail("Could not decline the call: " + err.Error())
				} else {
					setCallOutcome(c.ID, "declined")
					emit(map[string]any{"type": "call_ended", "call_id": c.ID})
				}
			}
		case "older":
			go cmdOlder(c.Chat)
		case "contacts":
			go emitContacts()
		case "get_audio":
			go cmdGetAudio(c.Chat, c.ID)
		case "send_audio":
			go cmdSendAudio(c.Chat, c.Text, c.ID)
		case "calls":
			go emitCalls()
		case "settings":
			go emitSettings()
		case "set_privacy":
			go func(name, val string) {
				if _, err := cli.SetPrivacySetting(ctx, types.PrivacySettingType(name), types.PrivacySetting(val)); err != nil {
					fail("Could not change that setting: " + err.Error())
				}
				emitSettings()
			}(c.Chat, c.ID)
		case "unblock":
			go func(jid string) {
				if j, err := types.ParseJID(jid); err == nil {
					if _, err := cli.UpdateBlocklist(ctx, j, events.BlocklistChangeActionUnblock, ""); err != nil {
						fail("Could not unblock: " + err.Error())
					}
				}
				emitSettings()
			}(c.Chat)
		case "resync":
			go resyncAppState(true)
		case "logout":
			if cli.Store.ID != nil {
				cli.Logout(ctx)
			}
			status("unpaired", nil)
		case "quit":
			cli.Disconnect()
			return
		}
	}
	cli.Disconnect()
}

var changedTimer *time.Timer
var changedMu sync.Mutex

// scheduleChatsChanged tells the app to reload the chat list soon after contact names arrive.
func scheduleChatsChanged() {
	changedMu.Lock()
	defer changedMu.Unlock()
	if changedTimer != nil {
		changedTimer.Stop()
	}
	changedTimer = time.AfterFunc(2*time.Second, func() {
		emit(map[string]any{"type": "chats_changed"})
	})
}

// senderName looks the sender up in the current address book, so names that synced after a
// message arrived still show. Falls back to the name stored with the message.
func senderName(stored, jid string, fromMe bool) string {
	if fromMe || jid == "" {
		return stored
	}
	j, err := types.ParseJID(jid)
	if err != nil || j.Server == types.GroupServer {
		return stored
	}
	if n := contactName(j); n != "" && !strings.HasPrefix(n, "+") {
		return n
	}
	if stored != "" {
		return stored
	}
	return contactName(j)
}

// ---------- call history ----------

func recordCall(id string, from types.JID, video bool, outcome string) {
	db.Exec(`CREATE TABLE IF NOT EXISTS calls(id TEXT PRIMARY KEY, jid TEXT, ts INTEGER, video INTEGER, outcome TEXT)`)
	v := 0
	if video {
		v = 1
	}
	db.Exec(`INSERT OR IGNORE INTO calls(id,jid,ts,video,outcome) VALUES(?,?,?,?,?)`,
		id, normalize(from).ToNonAD().String(), time.Now().Unix(), v, outcome)
	emitCalls()
}

func setCallOutcome(id, outcome string) {
	db.Exec(`UPDATE calls SET outcome=? WHERE id=?`, outcome, id)
	emitCalls()
}

func emitCalls() {
	db.Exec(`CREATE TABLE IF NOT EXISTS calls(id TEXT PRIMARY KEY, jid TEXT, ts INTEGER, video INTEGER, outcome TEXT)`)
	rows, err := db.Query(`SELECT id, jid, ts, video, outcome FROM calls ORDER BY ts DESC LIMIT 200`)
	if err != nil {
		return
	}
	defer rows.Close()
	list := []map[string]any{}
	for rows.Next() {
		var id, jid, outcome string
		var ts, video int64
		rows.Scan(&id, &jid, &ts, &video, &outcome)
		list = append(list, map[string]any{"id": id, "jid": jid, "name": chatName(jid), "ts": ts, "video": video == 1, "outcome": outcome})
	}
	emit(map[string]any{"type": "calls", "calls": list})
}

// ---------- settings ----------

func emitSettings() {
	defer func() { recover() }()
	p := cli.GetPrivacySettings(ctx)
	out := map[string]any{
		"groupadd": string(p.GroupAdd), "last": string(p.LastSeen), "status": string(p.Status), "profile": string(p.Profile),
		"readreceipts": string(p.ReadReceipts), "online": string(p.Online), "calladd": string(p.CallAdd),
		"messages": string(p.Messages),
	}
	blocked := []map[string]any{}
	if bl, err := cli.GetBlocklist(ctx, ""); err == nil && bl != nil {
		for _, it := range bl.Items {
			j := it.PN
			if j.IsEmpty() {
				j = normalize(it.LID)
			}
			blocked = append(blocked, map[string]any{"jid": j.ToNonAD().String(), "name": contactName(j)})
		}
	}
	name := ""
	if cli.Store != nil {
		name = cli.Store.PushName
	}
	emit(map[string]any{"type": "settings", "privacy": out, "blocked": blocked, "push_name": name})
}

// cmdSendAudio uploads a recorded voice message (AAC in an m4a file) and sends it to the chat.
func cmdSendAudio(target, path, secs string) {
	defer os.Remove(path)
	fail1 := func(msg string) { emit(map[string]any{"type": "sent", "ok": false, "error": msg}) }
	if cli == nil || !cli.IsConnected() {
		fail1("Not connected to WhatsApp yet.")
		return
	}
	jid, err := parseTarget(target)
	if err != nil {
		fail1(err.Error())
		return
	}
	data, err := os.ReadFile(path)
	if err != nil {
		fail1("Could not read the recording.")
		return
	}
	up, err := cli.Upload(ctx, data, whatsmeow.MediaAudio)
	if err != nil {
		fail1("Upload failed: " + err.Error())
		return
	}
	n, _ := strconv.Atoi(secs)
	mime := "audio/mp4"
	if strings.HasSuffix(path, ".ogg") {
		mime = "audio/ogg; codecs=opus"
	}
	am := &waE2E.AudioMessage{
		URL: &up.URL, DirectPath: &up.DirectPath, MediaKey: up.MediaKey, Mimetype: proto.String(mime),
		FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: proto.Uint64(up.FileLength),
		Seconds: proto.Uint32(uint32(n)), PTT: proto.Bool(true),
	}
	resp, err := cli.SendMessage(ctx, jid, &waE2E.Message{AudioMessage: am})
	if err != nil {
		fail1(err.Error())
		return
	}
	chat := normalize(jid).ToNonAD().String()
	store1(stored{Chat: chat, ID: resp.ID, Sender: "You", Text: "Voice message", Kind: "voice", FromMe: true, TS: resp.Timestamp.Unix(), Media: mediaOf(am)}, false)
	emit(map[string]any{"type": "sent", "ok": true, "chat": chat})
}

func mediaOf(am *waE2E.AudioMessage) []byte {
	b, _ := proto.Marshal(am)
	return b
}

// cmdGetAudio downloads a voice message and tells the app where the file is.
func cmdGetAudio(chat, id string) {
	defer func() { recover() }()
	res := map[string]any{"type": "audio", "id": id, "ok": false}
	var blob []byte
	if err := db.QueryRow(`SELECT media FROM messages WHERE chat=? AND id=?`, chat, id).Scan(&blob); err != nil || len(blob) == 0 {
		res["error"] = "This voice message was sent before BetterAPP could keep it, so it can't be played here."
		emit(res)
		return
	}
	var am waE2E.AudioMessage
	if proto.Unmarshal(blob, &am) != nil {
		res["error"] = "Could not read the voice message."
		emit(res)
		return
	}
	data, err := cli.Download(ctx, &am)
	if err != nil {
		res["error"] = "Could not download the voice message: " + err.Error()
		emit(res)
		return
	}
	dir := filepath.Join(os.TempDir(), "betterapp-audio")
	os.MkdirAll(dir, 0o700)
	ext := ".m4a"
	if strings.Contains(am.GetMimetype(), "ogg") || strings.Contains(am.GetMimetype(), "opus") {
		ext = ".ogg"
	}
	safe := regexp.MustCompile(`[^A-Za-z0-9]`).ReplaceAllString(id, "")
	path := filepath.Join(dir, safe+ext)
	if err := os.WriteFile(path, data, 0o600); err != nil {
		res["error"] = "Could not save the voice message."
		emit(res)
		return
	}
	res["ok"], res["path"] = true, path
	emit(res)
}

// emitContacts sends your saved contacts, so New Message can search by name.
func emitContacts() {
	defer func() { recover() }()
	all, err := cli.Store.Contacts.GetAllContacts(ctx)
	if err != nil {
		return
	}
	list := []map[string]any{}
	for j, c := range all {
		if j.Server != types.DefaultUserServer {
			continue
		}
		name := c.FullName
		if name == "" {
			name = c.FirstName
		}
		if name == "" {
			name = c.PushName
		}
		if name == "" {
			continue
		}
		list = append(list, map[string]any{"jid": j.ToNonAD().String(), "name": name, "saved": c.FullName != "" || c.FirstName != ""})
	}
	sort.Slice(list, func(a, b int) bool {
		return strings.ToLower(list[a]["name"].(string)) < strings.ToLower(list[b]["name"].(string))
	})
	emit(map[string]any{"type": "contacts", "contacts": list})
}

var olderTried sync.Map

// cmdOlder asks your phone for older messages in a chat. If the chat has voice messages saved
// before BetterAPP kept their audio, it asks for the stretch of history around the newest of them,
// so they can be played. Otherwise it fetches messages older than the oldest one stored.
func cmdOlder(chat string) {
	defer func() { recover() }()
	if cli == nil || !cli.IsConnected() {
		fail("Not connected to WhatsApp yet.")
		return
	}
	cj, err := types.ParseJID(chat)
	if err != nil {
		return
	}
	var anchorID string
	var fromMe int
	var ts int64
	found := false
	rows, _ := db.Query(`SELECT id, ts FROM messages WHERE chat=? AND kind IN ('voice','audio') AND media IS NULL ORDER BY ts DESC`, chat)
	for rows != nil && rows.Next() {
		var id string
		var vts int64
		rows.Scan(&id, &vts)
		if _, tried := olderTried.Load(id); tried {
			continue
		}
		olderTried.Store(id, true)
		// anchor on the message just after it, so the voice message falls in the older batch
		if db.QueryRow(`SELECT id, from_me, ts FROM messages WHERE chat=? AND ts>=? AND id!=? ORDER BY ts ASC LIMIT 1`, chat, vts, id).Scan(&anchorID, &fromMe, &ts) != nil {
			db.QueryRow(`SELECT id, from_me, ts FROM messages WHERE id=? AND chat=?`, id, chat).Scan(&anchorID, &fromMe, &ts)
		}
		found = anchorID != ""
		break
	}
	if rows != nil {
		rows.Close()
	}
	if !found {
		if db.QueryRow(`SELECT id, from_me, ts FROM messages WHERE chat=? ORDER BY ts ASC LIMIT 1`, chat).Scan(&anchorID, &fromMe, &ts) != nil {
			fail("There are no messages in this chat to go back from.")
			return
		}
	}
	info := &types.MessageInfo{MessageSource: types.MessageSource{Chat: cj, IsFromMe: fromMe == 1}, ID: anchorID, Timestamp: time.Unix(ts, 0)}
	if _, err := cli.SendPeerMessage(ctx, cli.BuildHistorySyncRequest(info, 50)); err != nil {
		fail("Could not ask your phone for older messages: " + err.Error())
	}
}
