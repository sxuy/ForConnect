package gateway

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

type voipRoundTrip func(*http.Request) (*http.Response, error)

func (f voipRoundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestPairedChatAndVoIP(t *testing.T) {
	server := fixture(t)
	host, hk := identity(t, "")
	phone, pk := identity(t, host.ID)
	must(t, server.Store.Claim(host, "", true))
	invite := strings.Repeat("i", 43)
	must(t, server.Store.Invite(host.ID, invite))
	must(t, server.Store.Claim(phone, invite, false))
	gateway := httptest.NewServer(server.Handler())
	defer gateway.Close()
	url := "ws" + strings.TrimPrefix(gateway.URL, "http") + "/v2/ws"
	server.voipTopic = "org.forconnect.app.client.voip"
	pushed := make(chan bool, 1)
	token := strings.Repeat("bc", 32)
	server.voipHTTP = &http.Client{Transport: voipRoundTrip(func(r *http.Request) (*http.Response, error) {
		pushed <- r.URL.Host == "api.sandbox.push.apple.com" && r.URL.Path == "/3/device/"+token && r.Header.Get("apns-topic") == server.voipTopic && r.Header.Get("apns-push-type") == "voip"
		return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader(""))}, nil
	})}
	hd := dial(t, url, host, hk, "desktop")
	desktop := dial(t, url, phone, pk, "desktop")
	chat := dial(t, url, phone, pk, "chat")
	ctx := context.Background()
	must(t, write(ctx, chat, Message{Type: "voipRegister", Token: token, Stage: "development"}))
	must(t, write(ctx, chat, Message{Type: "route", To: host.ID, ToEndpoint: "desktop", Payload: []byte("hello")}))
	if received := readMessage(t, hd); received.From != phone.ID || received.FromEndpoint != "chat" {
		t.Fatal("unexpected chat source")
	}
	must(t, write(ctx, hd, Message{Type: "route", To: phone.ID, ToEndpoint: "chat", Payload: []byte("reply")}))
	if received := readMessage(t, chat); received.From != host.ID || string(received.Payload) != "reply" {
		t.Fatal("chat reply misrouted")
	}
	must(t, write(ctx, desktop, Message{Type: "ice"}))
	if readMessage(t, desktop).Type != "ice" {
		t.Fatal("chat replaced desktop session")
	}
	must(t, write(ctx, hd, Message{Type: "voipCall", To: phone.ID, EventID: "01020304-0000-4000-8000-000000000001"}))
	must(t, write(ctx, hd, Message{Type: "ice"}))
	if readMessage(t, hd).Type != "ice" {
		t.Fatal("call delivery failed")
	}
	if !<-pushed {
		t.Fatal("incorrect APNs request")
	}
	must(t, write(ctx, hd, Message{Type: "revoke", To: phone.ID}))
	if readMessage(t, hd).Type != "revoked" {
		t.Fatal("revocation failed")
	}
	var count int
	must(t, server.Store.db.QueryRow("SELECT COUNT(*) FROM voip_devices").Scan(&count))
	if count != 0 {
		t.Fatal("revoked token survived")
	}
}
