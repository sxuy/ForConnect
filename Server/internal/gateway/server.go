package gateway

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
)

const maxFrame = 256 * 1024

type Message struct {
	EventID        string           `json:"eventID,omitempty"`
	LogicalSession string           `json:"logicalSession,omitempty"`
	EngineInstance string           `json:"engineInstance,omitempty"`
	Type           string           `json:"type"`
	PairingCode    string           `json:"pairingCode,omitempty"`
	Nonce          string           `json:"nonce,omitempty"`
	Device         *Device          `json:"device,omitempty"`
	Signature      []byte           `json:"signature,omitempty"`
	Token          string           `json:"token,omitempty"`
	Endpoint       string           `json:"endpoint,omitempty"`
	To             string           `json:"to,omitempty"`
	ToEndpoint     string           `json:"toEndpoint,omitempty"`
	From           string           `json:"from,omitempty"`
	FromEndpoint   string           `json:"fromEndpoint,omitempty"`
	Payload        []byte           `json:"payload,omitempty"`
	Devices        []Device         `json:"devices,omitempty"`
	ICE            []ICEServer      `json:"ice,omitempty"`
	Error          string           `json:"error,omitempty"`
	RunID          string           `json:"runID,omitempty"`
	Stage          string           `json:"stage,omitempty"`
	Detail         string           `json:"detail,omitempty"`
	Network        string           `json:"network,omitempty"`
	Path           string           `json:"path,omitempty"`
	Build          string           `json:"build,omitempty"`
	ErrorClass     string           `json:"errorClass,omitempty"`
	Counts         map[string]int64 `json:"counts,omitempty"`
}
type ICEServer struct {
	URLs       []string `json:"urls"`
	Username   string   `json:"username,omitempty"`
	Credential string   `json:"credential,omitempty"`
}
type peer struct {
	ctx      context.Context
	imOnline atomic.Int64
	device   Device
	endpoint string
	conn     *websocket.Conn
	out      chan Message
}
type Server struct {
	voipHTTP                  *http.Client
	voipTopic                 string
	IM                        *imGateway
	imContext                 context.Context
	AllowHostRequests         bool
	AllowSelfHostRegistration bool
	Store                     *Store
	Bootstrap                 string
	// Set before serving; never mutated while clients are connected.
	PublicSTUNURLs []string
	mu             sync.Mutex
	peers          map[string]*peer
	connections    chan struct{}
	pairingBudgets map[string]pairingBudget
}

func New(store *Store, bootstrap string) *Server {
	return &Server{Store: store, Bootstrap: bootstrap, peers: map[string]*peer{}, connections: make(chan struct{}, 16)}
}
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if s.IM != nil {
			w.Write([]byte(`{"status":"ok","protocol":2,"imVersion":1}`))
		} else {
			w.Write([]byte(`{"status":"ok","protocol":2}`))
		}
	})
	mux.HandleFunc("POST /v2/pairing/resolve", s.resolvePairing)
	mux.HandleFunc("GET /v2/ws", s.socket)
	return mux
}
func key(id, endpoint string) string { return id + ":" + endpoint }
func Transcript(nonce, id, endpoint string) []byte {
	return []byte("ForConnection/gateway/v2/" + nonce + "/" + id + "/" + endpoint)
}
func Verify(d Device, nonce, endpoint string, signature []byte) bool {
	if len(d.Name) == 0 || len(d.Name) > 128 || (endpoint != "desktop" && endpoint != "chat" && endpoint != "files") {
		return false
	}
	x, y := elliptic.Unmarshal(elliptic.P256(), d.PublicKey)
	if x == nil {
		return false
	}
	h := sha256.Sum256(d.PublicKey)
	if d.ID != hex.EncodeToString(h[:]) {
		return false
	}
	m := sha256.Sum256(Transcript(nonce, d.ID, endpoint))
	return ecdsa.VerifyASN1(&ecdsa.PublicKey{Curve: elliptic.P256(), X: x, Y: y}, m[:], signature)
}
func (s *Server) authenticate(m Message, nonce string) (Device, error) {
	if m.Type != "authenticate" || m.Device == nil || !Verify(*m.Device, nonce, m.Endpoint, m.Signature) {
		return Device{}, ErrUnauthorized
	}
	d, err := s.Store.Device(m.Device.ID)
	if err == nil {
		if !hmac.Equal(d.PublicKey, m.Device.PublicKey) {
			return Device{}, ErrUnauthorized
		}
		if err := s.Store.UpdateModel(d.ID, m.Device.HardwareModel); err != nil {
			return Device{}, err
		}
		if m.Device.HardwareModel != "" {
			d.HardwareModel = m.Device.HardwareModel
		}
		return d, nil
	}
	if s.AllowSelfHostRegistration && m.Endpoint == "desktop" && m.Token == "" && m.Device.Role == "host" && m.Device.HostID == m.Device.ID {
		if err = s.Store.RegisterHost(*m.Device); err != nil {
			return Device{}, err
		}
		return *m.Device, nil
	}
	if s.AllowHostRequests && m.Endpoint == "desktop" && m.Token == "" && m.Device.Role == "host" && m.Device.HostID == m.Device.ID {
		if err = s.Store.RequestHost(*m.Device); err != nil {
			return Device{}, err
		}
		return Device{}, ErrHostPending
	}
	bootstrap := len(s.Bootstrap) >= 32 && subtle.ConstantTimeCompare([]byte(digest(m.Token)), []byte(digest(s.Bootstrap))) == 1
	if err = s.Store.Claim(*m.Device, m.Token, bootstrap); err != nil {
		return Device{}, ErrUnauthorized
	}
	if err := s.Store.UpdateModel(m.Device.ID, m.Device.HardwareModel); err != nil {
		return Device{}, err
	}
	return *m.Device, nil
}
func write(ctx context.Context, c *websocket.Conn, m Message) error {
	b, err := json.Marshal(m)
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	return c.Write(ctx, websocket.MessageText, b)
}
func (s *Server) socket(w http.ResponseWriter, r *http.Request) {
	select {
	case s.connections <- struct{}{}:
		defer func() { <-s.connections }()
	default:
		http.Error(w, "connection limit", http.StatusServiceUnavailable)
		return
	}
	// Native clients do not send Origin; browser access is deliberately closed.
	if r.Header.Get("Origin") != "" {
		http.Error(w, "native clients only", http.StatusForbidden)
		return
	}
	c, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	defer c.CloseNow()
	c.SetReadLimit(maxFrame)
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	buf := make([]byte, 32)
	if _, err = rand.Read(buf); err != nil {
		return
	}
	nonce := base64.RawURLEncoding.EncodeToString(buf)
	if err = write(ctx, c, Message{Type: "challenge", Nonce: nonce}); err != nil {
		return
	}
	actx, acancel := context.WithTimeout(ctx, 10*time.Second)
	_, data, err := c.Read(actx)
	acancel()
	if err != nil {
		return
	}
	var m Message
	if json.Unmarshal(data, &m) != nil {
		return
	}
	d, err := s.authenticate(m, nonce)
	if err != nil {
		reason := "authentication_failed"
		if errors.Is(err, ErrHostPending) {
			reason = "host_pending_approval"
		}
		write(ctx, c, Message{Type: "error", Error: reason})
		return
	}
	p := &peer{ctx: ctx, device: d, endpoint: m.Endpoint, conn: c, out: make(chan Message, 32)}
	k := key(d.ID, p.endpoint)
	s.mu.Lock()
	old := s.peers[k]
	s.peers[k] = p
	s.mu.Unlock()
	if old != nil {
		log.Printf("session_replaced device=%.8s endpoint=%s", d.ID, p.endpoint)
		old.conn.CloseNow()
	}
	defer func() {
		type offlineNotice struct {
			target *peer
			kind   string
		}
		var notify []offlineNotice
		s.mu.Lock()
		if s.peers[k] == p {
			delete(s.peers, k)
			if p.endpoint == "chat" {
				if h := s.peers[key(d.HostID, "desktop")]; h != nil {
					notify = append(notify, offlineNotice{target: h, kind: "chatPeerOffline"})
				}
			} else if p.endpoint == "files" {
				if h := s.peers[key(d.HostID, "desktop")]; h != nil {
					notify = append(notify, offlineNotice{target: h, kind: "filePeerOffline"})
				}
			} else if d.Role == "host" && p.endpoint == "desktop" {
				for _, client := range s.peers {
					if client.device.HostID != d.ID {
						continue
					}
					if client.endpoint == "chat" {
						notify = append(notify, offlineNotice{target: client, kind: "chatPeerOffline"})
					} else if client.endpoint == "files" {
						notify = append(notify, offlineNotice{target: client, kind: "filePeerOffline"})
					}
				}
			}
		}
		s.mu.Unlock()
		for _, q := range notify {
			enqueue(q.target, Message{Type: q.kind, From: d.ID})
		}
	}()
	readyICE := s.ice(d.ID, p.endpoint)
	ready := Message{Type: "ready", Device: &d, ICE: readyICE}
	if s.IM != nil && d.Role == "host" && p.endpoint == "desktop" {
		ready.Counts = map[string]int64{"imVersion": 1}
	}
	if err = write(ctx, c, ready); err != nil {
		return
	}
	logICEDelivery(d.Role, p.endpoint, "ready", readyICE)
	go func() {
		defer cancel()
		for {
			select {
			case <-ctx.Done():
				return

			case m := <-p.out:
				if write(ctx, c, m) != nil {
					return
				}
				if m.Type == "ice" {
					logICEDelivery(d.Role, p.endpoint, "refresh", m.ICE)
				}
			}
		}
	}()
	go func() {
		ticker := time.NewTicker(20 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				pc, done := context.WithTimeout(ctx, 10*time.Second)
				err := c.Ping(pc)
				done()
				if err != nil {
					cancel()
					return
				}
			}
		}
	}()
	for {
		_, b, err := c.Read(ctx)
		if err != nil {
			// Close code only; an untrusted close reason could contain user data.
			return
		}

		var m Message
		if json.Unmarshal(b, &m) != nil {
			return
		}
		if !s.handle(p, m) {
			return
		}
	}
}
func enqueue(p *peer, m Message) bool {
	select {
	case p.out <- m:
		return true
	default:
		log.Printf("control_backpressure device=%.8s endpoint=%s", p.device.ID, p.endpoint)
		p.conn.CloseNow()
		return false
	}
}
func (s *Server) handle(p *peer, m Message) bool {
	// Re-read authorization for every control operation; no stale cached grants.
	d, err := s.Store.Device(p.device.ID)
	if err != nil {
		return false
	}
	switch m.Type {
	case "voipRegister", "voipCall":
		return s.voip(p, d, m)
	case "imSetup", "imRevoke", "imReady", "imProgress", "imReply", "imPin":
		if s.IM == nil {
			return enqueue(p, Message{Type: "imStatus", Detail: "网关尚未启用消息调度"})
		}
		return s.IM.handle(p, m)
	case "invite":
		if len(m.Payload) > 0 {
			if d.Role != "host" {
				return enqueue(p, Message{Type: "error", Error: "invite_denied"})
			}
			code, err := s.Store.ShortInvite(d.ID, m.Token, m.Payload)
			if err != nil {
				return enqueue(p, Message{Type: "error", Error: "invite_denied"})
			}
			return enqueue(p, Message{Type: "invited", PairingCode: code})
		}
		if d.Role != "host" || s.Store.Invite(d.ID, m.Token) != nil {
			return enqueue(p, Message{Type: "error", Error: "invite_denied"})
		}
		return enqueue(p, Message{Type: "invited"})
	case "devices":
		ds, err := s.Store.Devices(d.HostID)
		if err != nil {
			return false
		}
		return enqueue(p, Message{Type: "devices", Devices: ds})
	case "ice":
		return enqueue(p, Message{Type: "ice", ICE: s.ice(d.ID, p.endpoint)})
	case "revoke":
		var revokeErr error
		if d.Role != "host" {
			revokeErr = ErrUnauthorized
		} else {
			revokeErr = s.Store.Revoke(d.ID, m.To)
		}
		if revokeErr != nil {
			return enqueue(p, Message{Type: "error", Error: "revoke_denied"})
		}
		s.mu.Lock()
		for _, q := range s.peers {
			if q.device.ID == m.To {
				q.conn.CloseNow()
			}
		}
		s.mu.Unlock()
		return enqueue(p, Message{Type: "revoked", To: m.To})
	case "route":
		target, err := s.Store.Device(m.To)
		clientAux := p.endpoint == "chat" || p.endpoint == "files"
		targetAux := m.ToEndpoint == "chat" || m.ToEndpoint == "files"
		if err != nil || !s.Store.Allowed(d, target) || len(m.Payload) == 0 || len(m.Payload) > 128*1024 || (m.ToEndpoint != "desktop" && !targetAux) || (clientAux && (d.Role != "client" || m.ToEndpoint != "desktop")) || (targetAux && (d.Role != "host" || p.endpoint != "desktop")) {
			return enqueue(p, Message{Type: "error", Error: "route_denied"})
		}
		s.mu.Lock()
		q := s.peers[key(m.To, m.ToEndpoint)]
		s.mu.Unlock()
		if q == nil {
			return enqueue(p, Message{Type: "offline", To: m.To, ToEndpoint: m.ToEndpoint})
		}
		return enqueue(q, Message{Type: "route", From: d.ID, FromEndpoint: p.endpoint, Payload: m.Payload})
	default:
		return false
	}
}
func (s *Server) ice(id, endpoint string) []ICEServer {
	ice := make([]ICEServer, 0, 2+len(s.PublicSTUNURLs))
	for _, url := range s.PublicSTUNURLs {
		ice = append(ice, ICEServer{URLs: []string{url}})
	}
	return ice
}
