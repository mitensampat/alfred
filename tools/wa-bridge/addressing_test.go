package main

import (
	"testing"

	waProto "go.mau.fi/whatsmeow/proto/waE2E"
	"google.golang.org/protobuf/proto"
)

func TestAddressingReadsMentionsAndReply(t *testing.T) {
	m := &waProto.Message{ExtendedTextMessage: &waProto.ExtendedTextMessage{
		Text: proto.String("@111222333 can you send the note"),
		ContextInfo: &waProto.ContextInfo{
			MentionedJID: []string{"111222333@lid"},
			StanzaID:     proto.String("ABC"),
			Participant:  proto.String("999888777@lid"),
		},
	}}
	mentions, qid, qsender := addressing(m)
	if len(mentions) != 1 || mentions[0] != "111222333@lid" || qid != "ABC" || qsender != "999888777@lid" {
		t.Fatalf("got %v %q %q", mentions, qid, qsender)
	}
	if mn, q, s := addressing(&waProto.Message{Conversation: proto.String("plain")}); mn != nil || q != "" || s != "" {
		t.Fatalf("a plain message addresses nobody, got %v %q %q", mn, q, s)
	}
}

func TestStoreKeepsAddressingAndAnnotateNamesMentions(t *testing.T) {
	s, err := openStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	s.SaveContact(Contact{JID: "111222333@lid", FullName: "Asha Rao"})
	s.SaveMessage(Msg{ID: "MINE", ChatJID: "g@g.us", SenderJID: "555@lid", Content: "I will send it", Timestamp: 10, IsFromMe: true, IsGroup: true})
	s.SaveMessage(Msg{ID: "R1", ChatJID: "g@g.us", SenderJID: "111222333:4@lid", Content: "@111222333 and @444555666 please check", Timestamp: 20, IsGroup: true,
		Mentions: []string{"111222333@lid", "444555666@lid"}, QuotedID: "MINE", QuotedSender: "555@lid"})
	// A second capture of the same message without addressing must not erase it.
	s.SaveMessage(Msg{ID: "R1", ChatJID: "g@g.us", SenderJID: "111222333:4@lid", Content: "@111222333 and @444555666 please check", Timestamp: 20, IsGroup: true})

	a := &app{store: s}
	got := a.annotate(s.GetMessages(0, "g@g.us", 10))
	var r1 Msg
	for _, m := range got {
		if m.ID == "R1" {
			r1 = m
		}
	}
	if len(r1.Mentions) != 2 || r1.QuotedID != "MINE" {
		t.Fatalf("addressing lost: %+v", r1)
	}
	if !r1.ReplyToMe {
		t.Fatalf("a reply to a message I sent is a reply to me")
	}
	if r1.MentionNames["111222333"] != "Asha Rao" {
		t.Fatalf("mention not named: %v", r1.MentionNames)
	}
	if _, ok := r1.MentionNames["444555666"]; ok {
		t.Fatalf("an unknown number must stay unnamed")
	}
	if jidUser("123:4@lid") != "123" || jidUser("123@s.whatsapp.net") != "123" {
		t.Fatalf("jidUser")
	}
}
