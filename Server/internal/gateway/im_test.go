package gateway

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestIMOwnerDedupOfflineAndReply(t *testing.T) {
	s := fixture(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	must(t, s.StartIM(ctx, filepath.Join(t.TempDir(), "channel.key")))
	host, k := identity(t, "")
	must(t, s.Store.Claim(host, "", true))
	ts := httptest.NewServer(s.Handler())
	defer ts.Close()
	c := dial(t, "ws"+strings.TrimPrefix(ts.URL, "http")+"/v2/ws", host, k, "desktop")
	defer c.CloseNow()
	must(t, write(ctx, c, Message{Type: "imReady"}))
	readMessage(t, c)
	readMessage(t, c)
	w := s.IM.worker(ctx, host.ID, "weixin", "test-generation")
	defer w.cancel()
	w.account = imAccount{Owner: "101", Token: "private-test-token"}
	blob, e := s.IM.encrypt(w.host+w.channel+w.gen, w.account)
	must(t, e)
	_, e = s.Store.db.Exec("INSERT INTO im_channels VALUES(?,?,?,?)", w.host, w.channel, w.gen, blob)
	must(t, e)
	if strings.Contains(string(blob), w.account.Token) {
		t.Fatal("plaintext credential")
	}
	if s.IM.decrypt("different owner", blob, &imAccount{}) == nil {
		t.Fatal("channel substitution accepted")
	}
	input := imIncoming{Sender: "unbound", ID: "1", Text: "/sh pwd", Sent: time.Now().Unix()}
	must(t, w.receive(input))
	input.Sender = w.account.Owner
	must(t, w.receive(input))
	must(t, w.receive(input))
	task := readMessage(t, c)
	if task.Type != "imTask" || task.Detail != input.Text {
		t.Fatal("missing authenticated dispatch")
	}
	count := func() int {
		var n int
		must(t, s.Store.db.QueryRow("SELECT COUNT(*) FROM im_tasks").Scan(&n))
		return n
	}
	if count() != 1 {
		t.Fatal("duplicate task")
	}
	s.mu.Lock()
	s.peers[key(host.ID, "desktop")].imOnline.Store(0)
	s.mu.Unlock()
	must(t, write(ctx, c, Message{Type: "imReady"}))
	readMessage(t, c)
	readMessage(t, c)
	var notice []byte
	noticeID := digest(task.EventID + "start")
	must(t, s.Store.db.QueryRow("SELECT reply FROM im_tasks WHERE id=?", noticeID).Scan(&notice))
	var decoded imReply
	must(t, s.IM.decrypt(noticeID+"reply", notice, &decoded))
	if !strings.Contains(decoded.Text, "/status") || count() != 2 {
		t.Fatal("unconfirmed delivery was not reconciled")
	}
	body, _ := json.Marshal(imReply{Text: "test completed"})
	must(t, write(ctx, c, Message{Type: "imReply", EventID: task.EventID, Payload: body}))
	if ack := readMessage(t, c); ack.Type != "imAck" || ack.EventID != task.EventID {
		t.Fatal("missing durable ack")
	}
	s.mu.Lock()
	s.peers[key(host.ID, "desktop")].imOnline.Store(0)
	s.mu.Unlock()
	input.ID = "2"
	must(t, w.receive(input))
	var raw []byte
	id := digest(w.gen + "|2")
	must(t, s.Store.db.QueryRow("SELECT reply FROM im_tasks WHERE id=?", id).Scan(&raw))
	var offline imReply
	must(t, s.IM.decrypt(id+"reply", raw, &offline))
	if !strings.Contains(offline.Text, "未执行") {
		t.Fatal("offline task accepted")
	}
	if s.IM.handle(&peer{device: Device{Role: "client"}, endpoint: "desktop"}, Message{Type: "imSetup", Stage: "weixin"}) {
		t.Fatal("client granted IM administration")
	}
}

func TestWeixinIncomingAndContextReply(t *testing.T) {
	type outgoing struct {
		Msg struct {
			Recipient string `json:"to_user_id"`
			Context   string `json:"context_token"`
			ClientID  string `json:"client_id"`
		}
	}
	response := make(chan outgoing, 1)
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/ilink/bot/getupdates":
			w.Write([]byte(`{"ret":0,"get_updates_buf":"next","msgs":[
				{"message_id":42,"message_type":1,"from_user_id":"owner","create_time_ms":1700000001000,"context_token":"original-chat","item_list":[{"type":1,"text_item":{"text":"/status"}}]},
				{"message_id":43,"message_type":1,"from_user_id":"owner","group_id":"group","item_list":[{"type":1,"text_item":{"text":"ignore"}}]},
				{"message_id":44,"message_type":2,"from_user_id":"owner","item_list":[{"type":1,"text_item":{"text":"ignore"}}]}]}`))
		case "/ilink/bot/sendmessage":
			var sent outgoing
			if err := json.NewDecoder(r.Body).Decode(&sent); err != nil {
				t.Error(err)
			}
			response <- sent
			w.Write([]byte(`{"ret":0}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer ts.Close()
	ctx := context.Background()
	a := imAccount{Origin: ts.URL, Owner: "owner"}
	items, cursor, err := a.poll(ctx, "weixin")
	must(t, err)
	want := imIncoming{ID: "42", Sender: "owner", Text: "/status", Sent: 1700000001, ReplyToken: "original-chat"}
	if cursor != "next" || len(items) != 1 || items[0] != want {
		t.Fatal("unexpected Weixin direct message")
	}
	must(t, a.reply(ctx, "weixin", items[0].Sender, items[0].ReplyToken, "receipt-id", imReply{Text: "空闲"}))
	sent := <-response
	if sent.Msg.Recipient != want.Sender || sent.Msg.Context != want.ReplyToken || sent.Msg.ClientID != "receipt-id" {
		t.Fatal("reply lost its original conversation context")
	}
}
func TestIMChannelOrigins(t *testing.T) {
	for _, s := range []string{"https://localhost", "http://ilinkai.weixin.qq.com", "https://ilinkai.weixin.qq.com.attacker.invalid", "https://user@ilinkai.weixin.qq.com", "https://ilinkai.weixin.qq.com:9000"} {
		if _, e := weixinURL(s); e == nil {
			t.Fatalf("untrusted origin %s", s)
		}
	}
	if _, e := weixinURL(weixinOrigin); e != nil {
		t.Fatal(e)
	}
}
