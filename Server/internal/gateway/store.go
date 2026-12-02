package gateway

import (
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"time"

	_ "modernc.org/sqlite"
)

type Device struct {
	ID            string `json:"id"`
	Name          string `json:"name"`
	HardwareModel string `json:"hardwareModel,omitempty"`
	PublicKey     []byte `json:"publicKey"`
	HostID        string `json:"hostID"`
	Role          string `json:"role"`
}

type Store struct{ db *sql.DB }

func OpenStore(path string) (*Store, error) {
	db, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	_, err = db.Exec(`PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON; PRAGMA busy_timeout=5000;
CREATE TABLE IF NOT EXISTS devices(id TEXT PRIMARY KEY, name TEXT NOT NULL, key BLOB NOT NULL, host TEXT NOT NULL, role TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS voip_devices(device TEXT PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE,token TEXT NOT NULL,environment TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS device_models(id TEXT PRIMARY KEY, model TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS invites(hash TEXT PRIMARY KEY, host TEXT NOT NULL, expires INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS short_invites(hash TEXT PRIMARY KEY,host TEXT NOT NULL,payload BLOB NOT NULL,expires INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS pending_hosts(id TEXT PRIMARY KEY,name TEXT NOT NULL,key BLOB NOT NULL,requested_at INTEGER NOT NULL,last_seen INTEGER NOT NULL);`)
	if err != nil {
		db.Close()
		return nil, err
	}
	return &Store{db}, nil
}
func (s *Store) Close() error { return s.db.Close() }
func (s *Store) Backup(path string) error {
	_, err := s.db.Exec("VACUUM INTO ?", path)
	return err
}
func (s *Store) Device(id string) (d Device, err error) {
	err = s.db.QueryRow("SELECT id,name,key,host,role,COALESCE((SELECT model FROM device_models WHERE device_models.id=devices.id),'') FROM devices WHERE id=?", id).Scan(&d.ID, &d.Name, &d.PublicKey, &d.HostID, &d.Role, &d.HardwareModel)
	return
}
func digest(token string) string { h := sha256.Sum256([]byte(token)); return hex.EncodeToString(h[:]) }

var ErrUnauthorized = errors.New("not authorized")

// Claim is transactional: a capability can register exactly one identity.
func (s *Store) Claim(d Device, token string, bootstrap bool) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if bootstrap {
		if d.Role != "host" || d.HostID != d.ID {
			return ErrUnauthorized
		}
		if _, err = tx.Exec("INSERT INTO settings(key,value) VALUES('bootstrapped',?)", d.ID); err != nil {
			return ErrUnauthorized
		}
	} else {
		var host string
		var expiry int64
		if err = tx.QueryRow("SELECT host,expires FROM invites WHERE hash=?", digest(token)).Scan(&host, &expiry); err != nil || expiry <= time.Now().Unix() || host != d.HostID || d.Role != "client" {
			return ErrUnauthorized
		}
		if _, err = tx.Exec("DELETE FROM invites WHERE hash=?", digest(token)); err != nil {
			return err
		}
	}
	_, err = tx.Exec("INSERT INTO devices(id,name,key,host,role) VALUES(?,?,?,?,?)", d.ID, d.Name, d.PublicKey, d.HostID, d.Role)
	if err != nil {
		return err
	}
	return tx.Commit()
}
func (s *Store) Invite(host, token string) error {
	d, err := s.Device(host)
	if err != nil || d.Role != "host" || len(token) < 32 || len(token) > 128 {
		return ErrUnauthorized
	}
	_, err = s.db.Exec("DELETE FROM invites WHERE host=? OR expires<=?", host, time.Now().Unix())
	if err != nil {
		return err
	}
	_, err = s.db.Exec("INSERT INTO invites(hash,host,expires) VALUES(?,?,?)", digest(token), host, time.Now().Add(10*time.Minute).Unix())
	return err
}
func (s *Store) Revoke(host, id string) error {
	if host == id {
		return ErrUnauthorized
	}
	r, err := s.db.Exec("DELETE FROM devices WHERE id=? AND host=? AND role='client'", id, host)
	if err != nil {
		return err
	}
	n, _ := r.RowsAffected()
	if n != 1 {
		return ErrUnauthorized
	}
	return nil
}
func (s *Store) Allowed(a, b Device) bool {
	return (a.Role == "host" && b.HostID == a.ID && b.Role == "client") || (b.Role == "host" && a.HostID == b.ID && a.Role == "client")
}
func (s *Store) Devices(host string) ([]Device, error) {
	rows, err := s.db.Query("SELECT id,name,key,host,role,COALESCE((SELECT model FROM device_models WHERE device_models.id=devices.id),'') FROM devices WHERE host=?", host)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	ds := []Device{}
	for rows.Next() {
		var d Device
		if err = rows.Scan(&d.ID, &d.Name, &d.PublicKey, &d.HostID, &d.Role, &d.HardwareModel); err != nil {
			return nil, err
		}
		ds = append(ds, d)
	}
	return ds, rows.Err()
}

func (s *Store) UpdateModel(id, model string) error {
	if model == "" {
		return nil
	}
	if len(model) > 128 {
		return ErrUnauthorized
	}
	_, err := s.db.Exec("INSERT INTO device_models(id,model) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET model=excluded.model", id, model)
	return err
}
