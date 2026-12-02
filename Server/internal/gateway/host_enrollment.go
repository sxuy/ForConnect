package gateway

import (
	"crypto/hmac"
	"database/sql"
	"encoding/json"
	"errors"
	"io"
	"time"
)

var ErrHostPending = errors.New("host pending approval")

// SelfRegistrationAllowed is the install-time default: a Mac proves its device key and becomes its own host.
// An explicit FC_ALLOW_SELF_HOST_REGISTRATION=0 keeps the manual-approval gateway.
func SelfRegistrationAllowed(value string, set bool) bool {
	if !set {
		return true
	}
	return value == "1"
}

type PendingHost struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	RequestedAt int64  `json:"requestedAt"`
	LastSeen    int64  `json:"lastSeen"`
}

// Called only after validating the gateway's fresh challenge and device key.
// A request grants no signaling, pairing or media privileges.
func (s *Store) RequestHost(d Device) error {
	if d.Role != "host" || d.HostID != d.ID {
		return ErrUnauthorized
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	now := time.Now().Unix()
	if _, err = tx.Exec("DELETE FROM pending_hosts WHERE last_seen<?", now-7*86400); err != nil {
		return err
	}
	var count int
	if err = tx.QueryRow("SELECT count(*) FROM pending_hosts").Scan(&count); err != nil {
		return err
	}
	var key []byte
	err = tx.QueryRow("SELECT key FROM pending_hosts WHERE id=?", d.ID).Scan(&key)
	if err == nil {
		if !hmac.Equal(key, d.PublicKey) {
			return ErrUnauthorized
		}
		_, err = tx.Exec("UPDATE pending_hosts SET last_seen=? WHERE id=?", now, d.ID)
	} else if err == sql.ErrNoRows && count < 256 {
		_, err = tx.Exec("INSERT INTO pending_hosts(id,name,key,requested_at,last_seen) VALUES(?,?,?,?,?)", d.ID, d.Name, d.PublicKey, now, now)
	} else {
		return ErrUnauthorized
	}
	if err != nil {
		return err
	}
	return tx.Commit()
}
func (s *Store) PendingHosts() ([]PendingHost, error) {
	rows, err := s.db.Query("SELECT id,name,requested_at,last_seen FROM pending_hosts ORDER BY requested_at")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	hosts := []PendingHost{}
	for rows.Next() {
		var h PendingHost
		if err = rows.Scan(&h.ID, &h.Name, &h.RequestedAt, &h.LastSeen); err != nil {
			return nil, err
		}
		hosts = append(hosts, h)
	}
	return hosts, rows.Err()
}

// This operation is local administration against the gateway database, never a
// public HTTP route. Approval pins the exact public key the Host proved it owns.
func (s *Store) ApproveHost(id string) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var d Device
	d.ID = id
	d.HostID = id
	d.Role = "host"
	if err = tx.QueryRow("SELECT name,key FROM pending_hosts WHERE id=? AND last_seen>?", id, time.Now().Add(-7*24*time.Hour).Unix()).Scan(&d.Name, &d.PublicKey); err != nil {
		return ErrUnauthorized
	}
	if _, err = tx.Exec("INSERT INTO devices(id,name,key,host,role) VALUES(?,?,?,?,?)", d.ID, d.Name, d.PublicKey, d.HostID, d.Role); err != nil {
		return err
	}
	if _, err = tx.Exec("DELETE FROM pending_hosts WHERE id=?", id); err != nil {
		return err
	}
	return tx.Commit()
}
func (s *Store) PrintPendingHosts(w io.Writer) error {
	hosts, err := s.PendingHosts()
	if err != nil {
		return err
	}
	return json.NewEncoder(w).Encode(hosts)
}

// Self-registration gives a Host only its own identity. Remote access still
// requires a single-use invitation and proof of the paired device key.
func (s *Store) RegisterHost(d Device) error {
	if d.Role != "host" || d.HostID != d.ID {
		return ErrUnauthorized
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err = tx.Exec("INSERT INTO devices(id,name,key,host,role) VALUES(?,?,?,?,?)", d.ID, d.Name, d.PublicKey, d.ID, d.Role); err != nil {
		return err
	}
	if _, err = tx.Exec("DELETE FROM pending_hosts WHERE id=?", d.ID); err != nil {
		return err
	}
	return tx.Commit()
}
