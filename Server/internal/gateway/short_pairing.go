package gateway

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"strings"
	"time"
)

type pairingBudget struct {
	since time.Time
	count int
}

// Short-code resolution is initial enrollment through the trusted HTTPS
// gateway. Already paired channels continue to verify pinned device keys.
func (s *Store) ShortInvite(host, token string, payload []byte) (string, error) {
	if len(payload) == 0 || len(payload) > 4096 {
		return "", ErrUnauthorized
	}
	text := string(payload)
	prefix := "forconnection://v2/"
	if strings.HasPrefix(text, "forconnect://v2/") {
		prefix = "forconnect://v2/"
	}
	if !strings.HasPrefix(text, prefix) {
		return "", ErrUnauthorized
	}
	raw, e := base64.RawURLEncoding.DecodeString(strings.TrimPrefix(text, prefix))
	if e != nil {
		return "", ErrUnauthorized
	}
	var offer struct {
		Version   int     `json:"version"`
		Host      Device  `json:"host"`
		Token     string  `json:"token"`
		ExpiresAt float64 `json:"expiresAt"`
	}
	if json.Unmarshal(raw, &offer) != nil || offer.Version != 2 || offer.Host.ID != host || offer.Host.Role != "host" || offer.Host.HostID != host || len(offer.Token) < 32 || len(offer.Token) > 128 {
		return "", ErrUnauthorized
	}
	d, e := s.Device(host)
	if e != nil || !bytes.Equal(d.PublicKey, offer.Host.PublicKey) {
		return "", ErrUnauthorized
	}
	// Swift Date JSON uses seconds since 2001-01-01.
	expires := int64(offer.ExpiresAt) + 978307200
	now := time.Now().Unix()
	if expires <= now || expires > now+610 {
		return "", ErrUnauthorized
	}
	if token != enrollmentCapability(offer.Token) {
		return "", ErrUnauthorized
	}
	tx, e := s.db.Begin()
	if e != nil {
		return "", e
	}
	defer tx.Rollback()
	if _, e = tx.Exec("DELETE FROM short_invites WHERE host=? OR expires<=?", host, now); e != nil {
		return "", e
	}
	if _, e = tx.Exec("DELETE FROM invites WHERE host=? OR expires<=?", host, now); e != nil {
		return "", e
	}
	if _, e = tx.Exec("INSERT INTO invites(hash,host,expires) VALUES(?,?,?)", digest(token), host, expires); e != nil {
		return "", e
	}
	for attempt := 0; attempt < 8; attempt++ {
		n, e := rand.Int(rand.Reader, big.NewInt(100000000))
		if e != nil {
			return "", e
		}
		code := fmt.Sprintf("%08d", n.Int64())
		result, e := tx.Exec("INSERT OR IGNORE INTO short_invites(hash,host,payload,expires) VALUES(?,?,?,?)", digest(code), host, payload, expires)
		if e != nil {
			return "", e
		}
		count, _ := result.RowsAffected()
		if count == 1 {
			return code, tx.Commit()
		}
	}
	return "", errors.New("pairing code allocation exhausted")
}
func enrollmentCapability(secret string) string {
	h := sha256.Sum256([]byte("ForConnection/enrollment/v2/" + secret))
	return base64.RawURLEncoding.EncodeToString(h[:])
}
func (s *Store) ResolveShortInvite(code string) ([]byte, error) {
	if len(code) != 8 || strings.IndexFunc(code, func(r rune) bool { return r < '0' || r > '9' }) >= 0 {
		return nil, ErrUnauthorized
	}
	tx, e := s.db.Begin()
	if e != nil {
		return nil, e
	}
	defer tx.Rollback()
	var payload []byte
	if e = tx.QueryRow("SELECT payload FROM short_invites WHERE hash=? AND expires>?", digest(code), time.Now().Unix()).Scan(&payload); e != nil {
		return nil, ErrUnauthorized
	}
	if _, e = tx.Exec("DELETE FROM short_invites WHERE hash=?", digest(code)); e != nil {
		return nil, e
	}
	return payload, tx.Commit()
}
func (s *Server) resolvePairing(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	host, _, _ := net.SplitHostPort(r.RemoteAddr)
	now := time.Now()
	s.mu.Lock()
	if s.pairingBudgets == nil {
		s.pairingBudgets = map[string]pairingBudget{}
	}
	for k, b := range s.pairingBudgets {
		if now.Sub(b.since) >= time.Minute {
			delete(s.pairingBudgets, k)
		}
	}
	if _, exists := s.pairingBudgets[host]; !exists && len(s.pairingBudgets) >= 1024 {
		s.mu.Unlock()
		http.Error(w, "pairing_rate_limited", http.StatusTooManyRequests)
		return
	}
	b := s.pairingBudgets[host]
	if b.count == 0 {
		b.since = now
	}
	b.count++
	allowed := b.count <= 10
	s.pairingBudgets[host] = b
	s.mu.Unlock()
	if !allowed {
		w.Header().Set("Retry-After", "60")
		http.Error(w, "pairing_rate_limited", http.StatusTooManyRequests)
		return
	}
	var request struct {
		Code string `json:"code"`
	}
	data, e := io.ReadAll(http.MaxBytesReader(w, r.Body, 256))
	if e != nil || json.Unmarshal(data, &request) != nil {
		http.Error(w, "invalid_pairing", 400)
		return
	}
	payload, e := s.Store.ResolveShortInvite(request.Code)
	if e != nil {
		http.Error(w, "invalid_or_expired_pairing", 404)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"pairing": string(payload)})
}
