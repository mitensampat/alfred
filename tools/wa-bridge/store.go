// store.go — the bridge's own message + contact cache (SQLite via pure-Go modernc driver).
// This is what Alfred's WhatsAppBridgeReader reads instead of the WhatsApp Desktop DB.
package main

import (
	"database/sql"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

type Store struct {
	db *sql.DB
	mu sync.Mutex
}

// Msg mirrors the fields Alfred's Message model needs (text-only, same shape as the
// WhatsApp Desktop reader produced).
type Msg struct {
	ID         string `json:"id"`
	ChatJID    string `json:"chat_jid"`
	SenderJID  string `json:"sender_jid"`
	SenderName string `json:"sender_name"`
	ChatName   string `json:"chat_name"`
	Content    string `json:"content"`
	Timestamp  int64  `json:"timestamp"` // unix seconds
	IsFromMe   bool   `json:"is_from_me"`
	IsGroup    bool   `json:"is_group"`

	// Who a message is addressed to. Stored as WhatsApp sent them: the JIDs it @-mentions, and
	// the message it replies to. Rows captured before these columns existed have none.
	Mentions     []string `json:"mentions,omitempty"`
	QuotedID     string   `json:"quoted_id,omitempty"`
	QuotedSender string   `json:"quoted_sender,omitempty"`

	// Worked out when a message is read, never stored: whether it is addressed to the paired
	// account, and a name for each "@<number>" in the text (WhatsApp sends the number, not the name).
	MentionsMe   bool              `json:"mentions_me"`
	ReplyToMe    bool              `json:"reply_to_me"`
	MentionNames map[string]string `json:"mention_names,omitempty"`
}

type Contact struct {
	JID       string `json:"jid"`
	FullName  string `json:"full_name"`
	FirstName string `json:"first_name"`
	PushName  string `json:"push_name"`
}

func openStore(dir string) (*Store, error) {
	path := filepath.Join(dir, "wa-messages.db")
	db, err := sql.Open("sqlite",
		fmt.Sprintf("file:%s?_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)&_pragma=foreign_keys(1)", path))
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1) // modernc + WAL: single writer is simplest & safe
	schema := `
	CREATE TABLE IF NOT EXISTS messages (
		id          TEXT PRIMARY KEY,
		chat_jid    TEXT NOT NULL,
		sender_jid  TEXT NOT NULL,
		sender_name TEXT NOT NULL DEFAULT '',
		chat_name   TEXT NOT NULL DEFAULT '',
		content     TEXT NOT NULL,
		timestamp   INTEGER NOT NULL,
		is_from_me  INTEGER NOT NULL DEFAULT 0,
		is_group    INTEGER NOT NULL DEFAULT 0
	);
	CREATE INDEX IF NOT EXISTS idx_messages_chat ON messages(chat_jid);
	CREATE INDEX IF NOT EXISTS idx_messages_ts   ON messages(timestamp);
	CREATE TABLE IF NOT EXISTS contact_names (
		jid        TEXT PRIMARY KEY,
		full_name  TEXT NOT NULL DEFAULT '',
		first_name TEXT NOT NULL DEFAULT '',
		push_name  TEXT NOT NULL DEFAULT '',
		synced_at  INTEGER
	);`
	if _, err := db.Exec(schema); err != nil {
		return nil, err
	}
	// Added later; a database that already has a column answers "duplicate column", which is fine.
	for _, col := range []string{"mentions", "quoted_id", "quoted_sender"} {
		_, _ = db.Exec("ALTER TABLE messages ADD COLUMN " + col + " TEXT NOT NULL DEFAULT ''")
	}
	return &Store{db: db}, nil
}

// SaveMessage upserts by WhatsApp message ID — history sync + live capture dedupe naturally.
func (s *Store) SaveMessage(m Msg) {
	if m.ID == "" || m.Content == "" || m.Timestamp == 0 {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	_, _ = s.db.Exec(`
		INSERT INTO messages (id,chat_jid,sender_jid,sender_name,chat_name,content,timestamp,is_from_me,is_group,mentions,quoted_id,quoted_sender)
		VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
		ON CONFLICT(id) DO UPDATE SET
			chat_name=CASE WHEN excluded.chat_name<>'' THEN excluded.chat_name ELSE chat_name END,
			sender_name=CASE WHEN excluded.sender_name<>'' THEN excluded.sender_name ELSE sender_name END,
			mentions=CASE WHEN excluded.mentions<>'' THEN excluded.mentions ELSE mentions END,
			quoted_id=CASE WHEN excluded.quoted_id<>'' THEN excluded.quoted_id ELSE quoted_id END,
			quoted_sender=CASE WHEN excluded.quoted_sender<>'' THEN excluded.quoted_sender ELSE quoted_sender END`,
		m.ID, m.ChatJID, m.SenderJID, m.SenderName, m.ChatName, m.Content, m.Timestamp, b2i(m.IsFromMe), b2i(m.IsGroup),
		strings.Join(m.Mentions, ","), m.QuotedID, m.QuotedSender)
}

// GetMessage returns one stored message by its WhatsApp id.
func (s *Store) GetMessage(id string) (Msg, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var m Msg
	var fromMe, grp int
	err := s.db.QueryRow(`SELECT id,chat_jid,sender_jid,content,timestamp,is_from_me,is_group FROM messages WHERE id = ?`, id).
		Scan(&m.ID, &m.ChatJID, &m.SenderJID, &m.Content, &m.Timestamp, &fromMe, &grp)
	if err != nil {
		return Msg{}, false
	}
	m.IsFromMe, m.IsGroup = fromMe == 1, grp == 1
	return m, true
}

// ContactName is the best name on file for one JID, or "".
func (s *Store) ContactName(jid string) string {
	s.mu.Lock()
	defer s.mu.Unlock()
	var full, first, push string
	if err := s.db.QueryRow(`SELECT full_name,first_name,push_name FROM contact_names WHERE jid = ?`, jid).Scan(&full, &first, &push); err != nil {
		return ""
	}
	for _, n := range []string{full, push, first} {
		if n != "" {
			return n
		}
	}
	return ""
}

func (s *Store) GetMessages(since int64, chat string, limit int) []Msg {
	s.mu.Lock()
	defer s.mu.Unlock()
	q := `SELECT id,chat_jid,sender_jid,sender_name,chat_name,content,timestamp,is_from_me,is_group,
	             mentions,quoted_id,quoted_sender
	      FROM messages WHERE timestamp >= ?`
	args := []any{since}
	if chat != "" {
		q += " AND chat_jid = ?"
		args = append(args, chat)
	}
	q += " ORDER BY timestamp DESC"
	if limit > 0 {
		q += fmt.Sprintf(" LIMIT %d", limit)
	}
	rows, err := s.db.Query(q, args...)
	if err != nil {
		return nil
	}
	defer rows.Close()
	out := []Msg{}
	for rows.Next() {
		var m Msg
		var fromMe, grp int
		var mentions string
		if err := rows.Scan(&m.ID, &m.ChatJID, &m.SenderJID, &m.SenderName, &m.ChatName,
			&m.Content, &m.Timestamp, &fromMe, &grp, &mentions, &m.QuotedID, &m.QuotedSender); err != nil {
			continue
		}
		m.IsFromMe = fromMe == 1
		m.IsGroup = grp == 1
		if mentions != "" {
			m.Mentions = strings.Split(mentions, ",")
		}
		out = append(out, m)
	}
	return out
}

func (s *Store) MessageCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	var n int
	_ = s.db.QueryRow(`SELECT COUNT(*) FROM messages`).Scan(&n)
	return n
}

// NewestMessageTimestamp is the unix time of the most recent message ingested, or 0 when the
// store is empty. This is the one number that exposes a stalled bridge: the message count
// stays high and `paired` stays true while nothing new arrives, so age is the only honest
// health signal a caller can check.
func (s *Store) NewestMessageTimestamp() int64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	var ts sql.NullInt64
	_ = s.db.QueryRow(`SELECT MAX(timestamp) FROM messages`).Scan(&ts)
	if !ts.Valid {
		return 0
	}
	return ts.Int64
}

func (s *Store) SaveContact(c Contact) {
	if c.JID == "" {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	_, _ = s.db.Exec(`
		INSERT INTO contact_names (jid,full_name,first_name,push_name,synced_at)
		VALUES (?,?,?,?,?)
		ON CONFLICT(jid) DO UPDATE SET
			full_name=excluded.full_name, first_name=excluded.first_name,
			push_name=excluded.push_name, synced_at=excluded.synced_at`,
		c.JID, c.FullName, c.FirstName, c.PushName, time.Now().Unix())
}

func (s *Store) GetContacts() []Contact {
	s.mu.Lock()
	defer s.mu.Unlock()
	rows, err := s.db.Query(`SELECT jid,full_name,first_name,push_name FROM contact_names`)
	if err != nil {
		return nil
	}
	defer rows.Close()
	out := []Contact{}
	for rows.Next() {
		var c Contact
		if err := rows.Scan(&c.JID, &c.FullName, &c.FirstName, &c.PushName); err != nil {
			continue
		}
		out = append(out, c)
	}
	return out
}

func b2i(b bool) int {
	if b {
		return 1
	}
	return 0
}
