package gateway

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"regexp"
	"time"
)

var callUUID = regexp.MustCompile("^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$")

// Use a VoIP provider certificate for the installed client bundle identifier.
func (s *Server) ConfigureVoIP(certPath, keyPath, topic string) error {
	if certPath == "" && keyPath == "" {
		return nil
	}
	cert, err := tls.LoadX509KeyPair(certPath, keyPath)
	if err != nil || topic == "" {
		return errors.New("invalid VoIP provider configuration")
	}
	s.voipTopic = topic + ".voip"
	s.voipHTTP = &http.Client{Timeout: 8 * time.Second, Transport: &http.Transport{
		ForceAttemptHTTP2: true, TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12, Certificates: []tls.Certificate{cert}},
	}}
	return nil
}

func (s *Server) voip(p *peer, d Device, m Message) bool {
	if m.Type == "voipRegister" {
		if d.Role != "client" || p.endpoint != "chat" {
			return false
		}
		if m.Token == "" {
			_, err := s.Store.db.Exec("DELETE FROM voip_devices WHERE device=?", d.ID)
			return err == nil
		}
		token, err := hex.DecodeString(m.Token)
		if err != nil || len(token) < 16 || len(token) > 128 || (m.Stage != "development" && m.Stage != "production") {
			return false
		}
		_, err = s.Store.db.Exec("INSERT INTO voip_devices(device,token,environment) VALUES(?,?,?) ON CONFLICT(device) DO UPDATE SET token=excluded.token,environment=excluded.environment", d.ID, m.Token, m.Stage)
		return err == nil
	}
	target, err := s.Store.Device(m.To)
	if err != nil || d.Role != "host" || p.endpoint != "desktop" || !s.Store.Allowed(d, target) || !callUUID.MatchString(m.EventID) {
		return false
	}
	var token, env string
	if s.voipHTTP == nil || s.Store.db.QueryRow("SELECT token,environment FROM voip_devices WHERE device=?", m.To).Scan(&token, &env) != nil {
		return enqueue(p, Message{Type: "voipFailed", EventID: m.EventID})
	}
	origin := "https://api.push.apple.com"
	if env == "development" {
		origin = "https://api.sandbox.push.apple.com"
	}
	// The push carries an opaque identifier. Retrieve the project on the paired channel.
	body, _ := json.Marshal(map[string]any{"aps": map[string]any{}, "call": m.EventID, "host": d.ID})
	ctx, cancel := context.WithTimeout(p.ctx, 8*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, origin+"/3/device/"+token, bytes.NewReader(body))
	if err != nil {
		return false
	}
	req.Header.Set("apns-push-type", "voip")
	req.Header.Set("apns-topic", s.voipTopic)
	req.Header.Set("apns-expiration", "0")
	req.Header.Set("apns-priority", "10")
	resp, err := s.voipHTTP.Do(req)
	if err == nil {
		defer resp.Body.Close()
		io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		if resp.StatusCode == http.StatusOK {
			return true
		}
		if resp.StatusCode == http.StatusGone {
			s.Store.db.Exec("DELETE FROM voip_devices WHERE device=? AND token=? AND environment=?", m.To, token, env)
		}
	}
	return enqueue(p, Message{Type: "voipFailed", EventID: m.EventID})
}
