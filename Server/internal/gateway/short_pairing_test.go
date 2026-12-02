package gateway

import (
	"context"
	"crypto/ecdsa"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"github.com/coder/websocket"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

func shortOffer(t *testing.T, h Device, secret string, expires time.Time) []byte {
	t.Helper()
	b, e := json.Marshal(map[string]any{"version": 2, "service": "https://connect.example.org", "host": h, "token": secret, "expiresAt": float64(expires.Unix() - 978307200)})
	if e != nil {
		t.Fatal(e)
	}
	return []byte("forconnection://v2/" + base64.RawURLEncoding.EncodeToString(b))
}
func TestShortPairingSingleUseRotationAndIdentity(t *testing.T) {
	s := fixture(t)
	h, _ := identity(t, "")
	if e := s.Store.RegisterHost(h); e != nil {
		t.Fatal(e)
	}
	secret := "short-pairing-high-entropy-secret-for-testing"
	payload := shortOffer(t, h, secret, time.Now().Add(10*time.Minute))
	code, e := s.Store.ShortInvite(h.ID, enrollmentCapability(secret), payload)
	if e != nil || len(code) != 8 {
		t.Fatal(e)
	}
	next, e := s.Store.ShortInvite(h.ID, enrollmentCapability(secret), payload)
	if e != nil {
		t.Fatal(e)
	}
	if _, e = s.Store.ResolveShortInvite(code); e == nil {
		t.Fatal("rotated code remains valid")
	}
	var wg sync.WaitGroup
	results := make(chan bool, 4)
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			v, e := s.Store.ResolveShortInvite(next)
			results <- e == nil && string(v) == string(payload)
		}()
	}
	wg.Wait()
	close(results)
	count := 0
	for ok := range results {
		if ok {
			count++
		}
	}
	if count != 1 {
		t.Fatalf("one-time resolution count=%d", count)
	}
	if _, e = s.Store.ShortInvite(h.ID, enrollmentCapability(secret), shortOffer(t, h, secret, time.Now().Add(-time.Minute))); e == nil {
		t.Fatal("expired offer accepted")
	}
	other, _ := identity(t, "")
	if _, e = s.Store.ShortInvite(h.ID, enrollmentCapability(secret), shortOffer(t, other, secret, time.Now().Add(time.Minute))); e == nil {
		t.Fatal("foreign host offer accepted")
	}
	if _, e = s.Store.ShortInvite(h.ID, "wrong-token", payload); e == nil {
		t.Fatal("mismatched enrollment accepted")
	}
}
func TestShortPairingExpiresAfterIssue(t *testing.T) {
	s := fixture(t)
	h, _ := identity(t, "")
	if e := s.Store.RegisterHost(h); e != nil {
		t.Fatal(e)
	}
	secret := "short-pairing-expiry-secret-at-least-32-bytes"
	code, e := s.Store.ShortInvite(h.ID, enrollmentCapability(secret), shortOffer(t, h, secret, time.Now().Add(time.Minute)))
	if e != nil {
		t.Fatal(e)
	}
	// Exercise the persisted expiry boundary without waiting or changing the clock.
	if _, e = s.Store.db.Exec("UPDATE short_invites SET expires=? WHERE hash=?", time.Now().Unix()-1, digest(code)); e != nil {
		t.Fatal(e)
	}
	if _, e = s.Store.ResolveShortInvite(code); e == nil {
		t.Fatal("expired stored code resolved")
	}
}

func TestPairingResolverNoCacheAndAttemptLimit(t *testing.T) {
	s := fixture(t)
	for i := 0; i < 11; i++ {
		req := httptest.NewRequest("POST", "/v2/pairing/resolve", strings.NewReader(fmt.Sprintf(`{"code":"%08d"}`, i)))
		req.RemoteAddr = "127.0.0.1:1234"
		w := httptest.NewRecorder()
		s.Handler().ServeHTTP(w, req)
		expected := 404
		if i == 10 {
			expected = 429
		}
		if w.Code != expected || w.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("attempt %d status %d", i, w.Code)
		}
	}
}

func TestShortPairingAcrossWebSocket(t *testing.T) {
	s := fixture(t)
	s.AllowSelfHostRegistration = true
	server := httptest.NewServer(s.Handler())
	defer server.Close()
	base := server.URL
	if external := os.Getenv("FC_GATEWAY_TEST_URL"); external != "" {
		base = external
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	readMessage := func(c *websocket.Conn) Message {
		_, b, e := c.Read(ctx)
		if e != nil {
			t.Fatal(e)
		}
		var m Message
		if json.Unmarshal(b, &m) != nil {
			t.Fatal("invalid response")
		}
		return m
	}
	connect := func(d Device, k *ecdsa.PrivateKey, token string) *websocket.Conn {
		c, _, e := websocket.Dial(ctx, "ws"+strings.TrimPrefix(base, "http")+"/v2/ws", nil)
		if e != nil {
			t.Fatal(e)
		}
		t.Cleanup(func() { c.CloseNow() })
		challenge := readMessage(c)
		must(t, write(ctx, c, auth(t, d, k, challenge.Nonce, "desktop", token)))
		if readMessage(c).Type != "ready" {
			t.Fatal("registration failed")
		}
		return c
	}
	h, hk := identity(t, "")
	host := connect(h, hk, "")
	secret := "end-to-end-test-only-pairing-secret-unique"
	payload := shortOffer(t, h, secret, time.Now().Add(10*time.Minute))
	must(t, write(ctx, host, Message{Type: "invite", Token: enrollmentCapability(secret), Payload: payload}))
	invitation := readMessage(host)
	if len(invitation.PairingCode) != 8 {
		t.Fatal("missing compact code")
	}
	res, e := http.Post(base+"/v2/pairing/resolve", "application/json", strings.NewReader(`{"code":"`+invitation.PairingCode+`"}`))
	if e != nil {
		t.Fatal(e)
	}
	defer res.Body.Close()
	var resolved map[string]string
	if res.StatusCode != 200 || json.NewDecoder(res.Body).Decode(&resolved) != nil || resolved["pairing"] != string(payload) {
		t.Fatal("short-code resolution failed")
	}
	client, ck := identity(t, h.ID)
	phone := connect(client, ck, enrollmentCapability(secret))
	must(t, write(ctx, phone, Message{Type: "route", To: h.ID, ToEndpoint: "desktop", Payload: []byte("test opaque signal")}))
	routed := readMessage(host)
	if routed.Type != "route" || routed.From != client.ID {
		t.Fatal("paired signal not routed")
	}
}
