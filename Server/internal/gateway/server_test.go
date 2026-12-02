package gateway

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"github.com/coder/websocket"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func identity(t *testing.T, host string) (Device, *ecdsa.PrivateKey) {
	t.Helper()
	k, e := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if e != nil {
		t.Fatal(e)
	}
	pub := elliptic.Marshal(k.Curve, k.X, k.Y)
	h := sha256.Sum256(pub)
	d := Device{ID: hex.EncodeToString(h[:]), Name: "test", PublicKey: pub, HostID: host, Role: "client"}
	if host == "" {
		d.HostID = d.ID
		d.Role = "host"
	}
	return d, k
}
func auth(t *testing.T, d Device, k *ecdsa.PrivateKey, nonce, endpoint, token string) Message {
	t.Helper()
	h := sha256.Sum256(Transcript(nonce, d.ID, endpoint))
	sig, e := ecdsa.SignASN1(rand.Reader, k, h[:])
	if e != nil {
		t.Fatal(e)
	}
	return Message{Type: "authenticate", Device: &d, Signature: sig, Endpoint: endpoint, Token: token}
}
func fixture(t *testing.T) *Server {
	t.Helper()
	s, e := OpenStore(filepath.Join(t.TempDir(), "test.sqlite"))
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { s.Close() })
	return New(s, strings.Repeat("B", 43))
}
func must(t *testing.T, e error) {
	t.Helper()
	if e != nil {
		t.Fatal(e)
	}
}
func TestAuthenticationAndReplay(t *testing.T) {
	s := fixture(t)
	d, k := identity(t, "")
	m := auth(t, d, k, "nonce-one", "desktop", s.Bootstrap)
	_, e := s.authenticate(m, "nonce-one")
	must(t, e)
	if _, e = s.authenticate(m, "nonce-two"); e == nil {
		t.Fatal("authentication replay accepted")
	}
	m.Endpoint = "chat"
	if _, e = s.authenticate(m, "nonce-one"); e == nil {
		t.Fatal("endpoint substitution accepted")
	}
	stranger, key := identity(t, "")
	if _, e = s.authenticate(auth(t, stranger, key, "n", "desktop", s.Bootstrap), "n"); e == nil {
		t.Fatal("bootstrap reused")
	}
	m = auth(t, d, k, "new", "desktop", "")
	_, e = s.authenticate(m, "new")
	must(t, e)
	m.Device.PublicKey = []byte{1}
	if _, e = s.authenticate(m, "new"); e == nil {
		t.Fatal("invalid key accepted")
	}
}
func TestInviteExpirationRevocationAndRoles(t *testing.T) {
	s := fixture(t)
	host, _ := identity(t, "")
	must(t, s.Store.Claim(host, "", true))
	token := strings.Repeat("I", 43)
	must(t, s.Store.Invite(host.ID, token))
	a, ak := identity(t, host.ID)
	must(t, s.Store.Claim(a, token, false))
	b, _ := identity(t, host.ID)
	if s.Store.Claim(b, token, false) == nil {
		t.Fatal("invite reused")
	}
	must(t, s.Store.Invite(host.ID, token))
	_, e := s.Store.db.Exec("UPDATE invites SET expires=0")
	must(t, e)
	if s.Store.Claim(b, token, false) == nil {
		t.Fatal("expired invite accepted")
	}
	if s.Store.Allowed(a, b) || !s.Store.Allowed(host, a) || !s.Store.Allowed(a, host) {
		t.Fatal("bad role ACL")
	}
	other, _ := identity(t, "")
	if s.Store.Allowed(other, a) {
		t.Fatal("cross-host access")
	}
	if s.Store.Revoke(a.ID, host.ID) == nil {
		t.Fatal("client revoked host")
	}
	must(t, s.Store.Revoke(host.ID, a.ID))
	if _, e = s.authenticate(auth(t, a, ak, "again", "desktop", ""), "again"); e == nil {
		t.Fatal("revoked identity authenticated")
	}
}
func TestOnlineBackupRetainsIdentityAndSingleUseBootstrap(t *testing.T) {
	s := fixture(t)
	h, _ := identity(t, "")
	must(t, s.Store.Claim(h, "", true))
	path := filepath.Join(t.TempDir(), "backup.sqlite")
	must(t, s.Store.Backup(path))
	restored, err := OpenStore(path)
	must(t, err)
	defer restored.Close()
	d, err := restored.Device(h.ID)
	must(t, err)
	if d.ID != h.ID || !hmac.Equal(d.PublicKey, h.PublicKey) {
		t.Fatal("backup lost identity")
	}
	other, _ := identity(t, "")
	if restored.Claim(other, "", true) == nil {
		t.Fatal("restored backup reopened bootstrap")
	}
}
func readMessage(t *testing.T, c *websocket.Conn) Message {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_, b, e := c.Read(ctx)
	must(t, e)
	var m Message
	must(t, json.Unmarshal(b, &m))
	return m
}
func dial(t *testing.T, url string, d Device, k *ecdsa.PrivateKey, endpoint string) *websocket.Conn {
	t.Helper()
	c, _, e := websocket.Dial(context.Background(), url, nil)
	must(t, e)
	t.Cleanup(func() { c.CloseNow() })
	challenge := readMessage(t, c)
	must(t, write(context.Background(), c, auth(t, d, k, challenge.Nonce, endpoint, "")))
	if m := readMessage(t, c); m.Type != "ready" {
		t.Fatalf("not ready: %s", m.Type)
	}
	return c
}
func TestWebSocketRoutingConcurrentRolesAndRevocation(t *testing.T) {
	s := fixture(t)
	h, hk := identity(t, "")
	must(t, s.Store.Claim(h, "", true))
	p, pk := identity(t, h.ID)
	token := strings.Repeat("P", 43)
	must(t, s.Store.Invite(h.ID, token))
	must(t, s.Store.Claim(p, token, false))
	ts := httptest.NewServer(s.Handler())
	defer ts.Close()
	url := "ws" + strings.TrimPrefix(ts.URL, "http") + "/v2/ws"
	hd := dial(t, url, h, hk, "desktop")
	pg := dial(t, url, p, pk, "chat")
	must(t, write(context.Background(), pg, Message{Type: "route", To: h.ID, ToEndpoint: "desktop", From: "spoofed", Payload: []byte("opaque cipher")}))
	received := readMessage(t, hd)
	if received.From != p.ID || received.FromEndpoint != "chat" || string(received.Payload) != "opaque cipher" {
		t.Fatal("untrusted route metadata")
	}
	must(t, write(context.Background(), hd, Message{Type: "ice"}))
	if readMessage(t, hd).Type != "ice" {
		t.Fatal("desktop disconnected")
	}
	must(t, write(context.Background(), pg, Message{Type: "route", To: p.ID, ToEndpoint: "desktop", Payload: []byte{1}}))
	if readMessage(t, pg).Error != "route_denied" {
		t.Fatal("client-to-client allowed")
	}
	must(t, write(context.Background(), hd, Message{Type: "revoke", To: p.ID}))
	if readMessage(t, hd).Type != "revoked" {
		t.Fatal("revoke failed")
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if _, _, e := pg.Read(ctx); e == nil {
		t.Fatal("revoked socket stayed open")
	}
}

func TestFilesEndpointRoutesBetweenClientAndHostDesktop(t *testing.T) {
	s := fixture(t)
	host, hk := identity(t, "")
	must(t, s.Store.Claim(host, "", true))
	token := strings.Repeat("F", 43)
	must(t, s.Store.Invite(host.ID, token))
	client, ck := identity(t, host.ID)
	must(t, s.Store.Claim(client, token, false))
	ts := httptest.NewServer(s.Handler())
	defer ts.Close()
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/v2/ws"
	hc := dial(t, wsURL, host, hk, "desktop")
	defer hc.CloseNow()
	fc := dial(t, wsURL, client, ck, "files")
	must(t, write(context.Background(), fc, Message{Type: "route", To: host.ID, ToEndpoint: "desktop", Payload: []byte("hello-files")}))
	got := readMessage(t, hc)
	if got.Type != "route" || got.From != client.ID || got.FromEndpoint != "files" || string(got.Payload) != "hello-files" {
		t.Fatalf("unexpected routed files message: %+v", got)
	}
	must(t, write(context.Background(), hc, Message{Type: "route", To: client.ID, ToEndpoint: "files", Payload: []byte("ack-files")}))
	reply := readMessage(t, fc)
	if reply.Type != "route" || reply.From != host.ID || reply.FromEndpoint != "desktop" || string(reply.Payload) != "ack-files" {
		t.Fatalf("unexpected routed files reply: %+v", reply)
	}
	fc.CloseNow()
	offline := readMessage(t, hc)
	if offline.Type != "filePeerOffline" || offline.From != client.ID {
		t.Fatalf("expected filePeerOffline, got %+v", offline)
	}
}
