package gateway

import (
	"context"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"

	"github.com/coder/websocket"
)

func TestParseSTUNURLs(t *testing.T) {
	urls, err := ParseSTUNURLs(" STUN:stun.l.google.com:19302,stun:stun.cloudflare.com:3478\nSTUN:stun.l.google.com:19302 ")
	must(t, err)
	if !reflect.DeepEqual(urls, []string{"stun:stun.l.google.com:19302", "stun:stun.cloudflare.com:3478"}) {
		t.Fatal("unexpected endpoints or duplicate not removed")
	}
	for _, invalid := range []string{"turn:example.com:3478", "stun://example.com:3478", "stun:user:secret@example.com:3478", "stun:example.com:3478?transport=tcp", "stun:example.com:0", "stun:example.com:65536", "stun:example.com", "stun:-invalid:3478", "stun:a..b:3478", strings.Repeat("stun:a:1,", 9), strings.Repeat("a", 2049)} {
		if _, err := ParseSTUNURLs(invalid); err == nil {
			t.Fatal("invalid configuration accepted")
		}
	}
	if _, err := ParseSTUNURLs("stun:[2001:db8::1]:3478"); err != nil {
		t.Fatal(err)
	}
}

func assertRedundantICE(t *testing.T, s *Server, ice []ICEServer, endpoint string) {
	t.Helper()
	if len(ice) != len(s.PublicSTUNURLs) {
		t.Fatal("unexpected ICE servers")
	}
	for index, server := range ice {
		if len(server.URLs) != 1 || server.URLs[0] != s.PublicSTUNURLs[index] || server.Username != "" || server.Credential != "" {
			t.Fatal("expected only configured STUN")
		}
	}
}

func TestEndpointICEReadyAndRefreshOverTLS(t *testing.T) {
	for _, endpoint := range []string{"desktop", "chat"} {
		for _, role := range []string{"host", "client"} {
			t.Run(endpoint+"/"+role, func(t *testing.T) {
				s := fixture(t)
				var err error
				// Exercise both ready and refresh on the encrypted signaling route.
				s.PublicSTUNURLs, err = ParseSTUNURLs("stun:stun.l.google.com:19302,stun:stun.cloudflare.com:3478")
				must(t, err)
				d, key := identity(t, "")
				must(t, s.Store.Claim(d, "", true))
				if role == "client" {
					hostID := d.ID
					token := strings.Repeat("I", 43)
					must(t, s.Store.Invite(hostID, token))
					d, key = identity(t, hostID)
					must(t, s.Store.Claim(d, token, false))
				}
				ts := httptest.NewTLSServer(s.Handler())
				defer ts.Close()
				path := "/v2/ws"
				c, _, err := websocket.Dial(context.Background(), "wss"+strings.TrimPrefix(ts.URL, "https")+path, &websocket.DialOptions{HTTPClient: ts.Client()})
				must(t, err)
				defer c.CloseNow()
				challenge := readMessage(t, c)
				must(t, write(context.Background(), c, auth(t, d, key, challenge.Nonce, endpoint, "")))
				ready := readMessage(t, c)
				if ready.Type != "ready" {
					t.Fatal("authentication failed")
				}
				assertRedundantICE(t, s, ready.ICE, endpoint)
				// This route carries binary payloads, not ICE control messages.
				must(t, write(context.Background(), c, Message{Type: "ice"}))
				refresh := readMessage(t, c)
				if refresh.Type != "ice" {
					t.Fatal("ICE refresh failed")
				}
				assertRedundantICE(t, s, refresh.ICE, endpoint)
			})
		}
	}
}

func TestPublicSTUNWithoutTURNAndEmptyConfiguration(t *testing.T) {
	s := fixture(t)
	urls, err := ParseSTUNURLs("")
	must(t, err)
	s.PublicSTUNURLs = urls
	if len(s.ice("test", "desktop")) != len(urls) {
		t.Fatal("empty setting changed existing behavior")
	}
	s.PublicSTUNURLs = []string{"stun:stun.cloudflare.com:3478"}
	ice := s.ice("test", "desktop")
	if len(ice) != 1 || ice[0].Username != "" || ice[0].Credential != "" {
		t.Fatal("public STUN should remain available without TURN credentials")
	}
}
