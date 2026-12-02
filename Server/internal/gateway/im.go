package gateway

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"os"
	"sync"
	"time"
)

// Each worker owns one bot login. Its generation also binds pending replies:
// replacing a channel cannot forward a previous owner's output to a new owner.
type imGateway struct {
	server  *Server
	db      *sql.DB
	seal    cipher.AEAD
	mu      sync.Mutex
	workers map[string]*imWorker
}
type imWorker struct {
	gateway            *imGateway
	host, channel, gen string
	account            imAccount
	ctx                context.Context
	cancel             context.CancelFunc
	pin                chan string
	stateMu            sync.Mutex
	state              Message
}
type imDestination struct{ Sender, Context string }

func randomIMID() string {
	b := make([]byte, 24)
	if _, e := rand.Read(b); e != nil {
		panic(e)
	}
	return base64.RawURLEncoding.EncodeToString(b)
}
func (g *imGateway) encrypt(aad string, value any) ([]byte, error) {
	raw, e := json.Marshal(value)
	if e != nil {
		return nil, e
	}
	n := make([]byte, g.seal.NonceSize())
	if _, e = rand.Read(n); e != nil {
		return nil, e
	}
	return g.seal.Seal(n, n, raw, []byte(aad)), nil
}
func (g *imGateway) decrypt(aad string, raw []byte, value any) error {
	n := g.seal.NonceSize()
	if len(raw) < n {
		return ErrUnauthorized
	}
	b, e := g.seal.Open(nil, raw[:n], raw[n:], []byte(aad))
	if e != nil {
		return e
	}
	return json.Unmarshal(b, value)
}
func (s *Server) StartIM(ctx context.Context, keyPath string) error {
	keyBytes, e := os.ReadFile(keyPath)
	if os.IsNotExist(e) {
		keyBytes = make([]byte, 32)
		if _, e = rand.Read(keyBytes); e != nil {
			return e
		}
		f, err := os.OpenFile(keyPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if err != nil {
			return err
		}
		_, e = f.Write(keyBytes)
		if e == nil {
			e = f.Sync()
		}
		closeErr := f.Close()
		if e == nil {
			e = closeErr
		}
	}
	if e != nil {
		return e
	}
	info, e := os.Lstat(keyPath)
	if e != nil || !info.Mode().IsRegular() || info.Mode().Perm()&0077 != 0 || len(keyBytes) != 32 {
		return errors.New("invalid IM channel key")
	}
	block, e := aes.NewCipher(keyBytes)
	if e != nil {
		return e
	}
	seal, e := cipher.NewGCM(block)
	if e != nil {
		return e
	}
	g := &imGateway{server: s, db: s.Store.db, seal: seal, workers: map[string]*imWorker{}}
	_, e = g.db.Exec(`CREATE TABLE IF NOT EXISTS im_channels(host TEXT NOT NULL,channel TEXT NOT NULL,gen TEXT UNIQUE NOT NULL,account BLOB NOT NULL,PRIMARY KEY(host,channel));
 CREATE TABLE IF NOT EXISTS im_tasks(id TEXT PRIMARY KEY,gen TEXT NOT NULL REFERENCES im_channels(gen) ON DELETE CASCADE,dest BLOB NOT NULL,reply BLOB,created INTEGER NOT NULL,delivered INTEGER NOT NULL DEFAULT 0);
 CREATE INDEX IF NOT EXISTS im_outbox ON im_tasks(gen,delivered,created);`)
	if e != nil {
		return e
	}
	rows, e := g.db.Query("SELECT host,channel,gen,account FROM im_channels")
	if e != nil {
		return e
	}
	var active []*imWorker
	for rows.Next() {
		var h, c, gen string
		var raw []byte
		if e = rows.Scan(&h, &c, &gen, &raw); e != nil {
			break
		}
		w := g.worker(ctx, h, c, gen)
		if e = g.decrypt(h+c+gen, raw, &w.account); e != nil {
			break
		}
		active = append(active, w)
	}
	rowErr := rows.Err()
	rows.Close()
	if e != nil {
		return e
	}
	if rowErr != nil {
		return rowErr
	}
	s.IM = g
	s.imContext = ctx
	for _, w := range active {
		g.workers[key(w.host, w.channel)] = w
	}
	for _, w := range active {
		go w.run()
	}
	go func() {
		for imWait(ctx, time.Hour) {
			g.db.Exec("DELETE FROM im_tasks WHERE created < ?", time.Now().Add(-48*time.Hour).Unix())
		}
	}()
	return nil
}
func (g *imGateway) worker(ctx context.Context, h, c, gen string) *imWorker {
	ctx, cancel := context.WithCancel(ctx)
	return &imWorker{gateway: g, host: h, channel: c, gen: gen, ctx: ctx, cancel: cancel, pin: make(chan string, 1)}
}
func (g *imGateway) online(host string) *peer {
	s := g.server
	s.mu.Lock()
	defer s.mu.Unlock()
	p := s.peers[key(host, "desktop")]
	if p == nil || p.imOnline.Load() == 0 || p.ctx.Err() != nil {
		return nil
	}
	return p
}
func (w *imWorker) status(detail, secret string) {
	m := Message{Type: "imStatus", Stage: w.channel, RunID: w.gen, Detail: detail, Token: secret}
	w.gateway.mu.Lock()
	defer w.gateway.mu.Unlock()
	w.stateMu.Lock()
	w.state = m
	w.stateMu.Unlock()
	if p := w.gateway.online(w.host); p != nil && w.ctx.Err() == nil {
		enqueue(p, m)
	}
}
func (w *imWorker) save() error {
	b, e := w.gateway.encrypt(w.host+w.channel+w.gen, w.account)
	if e != nil {
		return e
	}
	res, e := w.gateway.db.ExecContext(w.ctx, "UPDATE im_channels SET account=? WHERE gen=?", b, w.gen)
	if e != nil {
		return e
	}
	n, e := res.RowsAffected()
	if n != 1 {
		return ErrUnauthorized
	}
	return e
}
func (g *imGateway) handle(p *peer, m Message) bool {
	if p.device.Role != "host" || p.endpoint != "desktop" {
		return false
	}
	if m.Type == "imReady" {
		g.mu.Lock()
		defer g.mu.Unlock()
		if p.imOnline.Load() == 0 {
			if err := g.reconcilePending(p); err != nil {
				return false
			}
		}
		for _, c := range []string{"weixin", "telegram"} {
			w := g.workers[key(p.device.ID, c)]
			state := Message{Type: "imStatus", Stage: c, Detail: "未绑定"}
			if w != nil {
				w.stateMu.Lock()
				if w.state.Type != "" {
					state = w.state
				} else {
					state.Detail = "正在连接"
				}
				w.stateMu.Unlock()
			}
			if !enqueue(p, state) {
				return false
			}
		}
		// The Host validates each task against the channel generation it just received.
		p.imOnline.CompareAndSwap(0, time.Now().Unix())
		return true
	}
	if m.Type == "imReply" || m.Type == "imProgress" {
		if len(m.EventID) != 64 || len(m.Payload) > 22000 {
			return false
		}
		var reply imReply
		if json.Unmarshal(m.Payload, &reply) != nil || reply.Text == "" || len([]rune(reply.Text)) > 3600 || len(reply.Choices) > 16 {
			return false
		}
		if m.Type == "imProgress" {
			return g.progress(p, m.EventID, reply)
		}
		b, e := g.encrypt(m.EventID+"reply", reply)
		if e != nil {
			return false
		}
		_, e = g.db.Exec("UPDATE im_tasks SET reply=COALESCE(reply,?) WHERE id=? AND gen IN (SELECT gen FROM im_channels WHERE host=?)", b, m.EventID, p.device.ID)
		if e != nil {
			return false
		}
		return enqueue(p, Message{Type: "imAck", EventID: m.EventID})
	}
	if m.Stage != "telegram" && m.Stage != "weixin" {
		return false
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	k := key(p.device.ID, m.Stage)
	old := g.workers[k]
	switch m.Type {
	case "imRevoke":
		if _, e := g.db.Exec("DELETE FROM im_channels WHERE host=? AND channel=?", p.device.ID, m.Stage); e != nil {
			return false
		}
		if old != nil {
			old.cancel()
			delete(g.workers, k)
		}
		return enqueue(p, Message{Type: "imStatus", Stage: m.Stage, Detail: "未绑定"})
	case "imPin":
		if old != nil && len(m.Token) >= 4 && len(m.Token) <= 12 {
			select {
			case old.pin <- m.Token:
			default:
			}
		}
		return true
	case "imSetup":
		if old != nil {
			return enqueue(p, Message{Type: "imStatus", Stage: m.Stage, Detail: "请先解除当前绑定，再连接新账号"})
		}
		if m.Stage == "telegram" && !telegramToken.MatchString(m.Token) {
			return enqueue(p, Message{Type: "imStatus", Stage: m.Stage, Detail: "Bot Token 格式无效"})
		}
		w := g.worker(g.server.imContext, p.device.ID, m.Stage, randomIMID())
		if m.Stage == "telegram" {
			w.account = imAccount{Token: m.Token, PairCode: randomIMID()[:16], PairExpires: time.Now().Add(10 * time.Minute).Unix()}
		}
		b, e := g.encrypt(w.host+w.channel+w.gen, w.account)
		if e != nil {
			w.cancel()
			return false
		}
		if _, e = g.db.Exec("INSERT INTO im_channels VALUES(?,?,?,?)", w.host, w.channel, w.gen, b); e != nil {
			w.cancel()
			return false
		}
		g.workers[k] = w
		go w.run()
		return true
	}
	return false
}

// A socket may close after enqueue but before the Host journals a task. Keep
// its original result slot open and send one notice without replaying commands.
func (g *imGateway) reconcilePending(p *peer) error {
	rows, err := g.db.QueryContext(p.ctx, `SELECT t.id FROM im_tasks t
		JOIN im_channels c ON c.gen=t.gen WHERE c.host=? AND t.reply IS NULL`, p.device.ID)
	if err != nil {
		return err
	}
	var ids []string
	for rows.Next() {
		var id string
		if err = rows.Scan(&id); err != nil {
			rows.Close()
			return err
		}
		ids = append(ids, id)
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return err
	}
	for _, id := range ids {
		if !g.progress(p, id, imReply{Text: "Studio 已重新连接，上一条任务的送达状态待核对。请先发送 /status 查看进度。"}) {
			return errors.New("could not queue IM delivery notice")
		}
	}
	return nil
}
func (w *imWorker) run() {
	if w.account.Token == "" {
		if e := w.loginWeixin(); e != nil {
			w.status("微信授权未完成，请解除后重新扫码", "")
			return
		}
		if w.save() != nil {
			return
		}
	}
	if w.channel == "telegram" {
		var bot struct{ Result struct{ Username string } }
		if imRequest(w.ctx, w.account.telegram("getMe"), "", nil, &bot) != nil {
			w.status("Telegram 无法连接，请检查 Token 和网关网络", "")
			return
		}
		if w.account.Owner == "" {
			w.status("在 @"+bot.Result.Username+" 私聊中发送以下绑定指令", "/bind "+w.account.PairCode)
		}
	}
	if w.account.Owner != "" {
		w.status("已绑定", "")
	}
	account := w.account // delivery uses immutable credentials; the polling cursor is private to this goroutine.
	go w.deliver(account)
	for w.ctx.Err() == nil {
		items, cursor, e := w.account.poll(w.ctx, w.channel)
		if e != nil {
			w.status("渠道连接中断，正在重试", "")
			if !imWait(w.ctx, 5*time.Second) {
				return
			}
			continue
		}
		if w.account.Owner != "" {
			w.stateMu.Lock()
			st := w.state.Detail
			w.stateMu.Unlock()
			if st != "已绑定" {
				w.status("已绑定", "")
			}
		}
		for _, item := range items {
			if e = w.receive(item); e != nil {
				break
			}
		}
		if e != nil {
			if !imWait(w.ctx, 2*time.Second) {
				return
			}
			continue
		}
		if cursor != w.account.Cursor {
			w.account.Cursor = cursor
			if w.save() != nil {
				return
			}
		}
		if len(items) == 0 && !imWait(w.ctx, 250*time.Millisecond) {
			return
		}
	}
}
func (w *imWorker) receive(in imIncoming) error {
	if in.Sender == "" || in.ID == "" || len(in.ID) > 128 || len(in.Text) > 16000 {
		return nil
	}
	if w.account.Owner == "" {
		if w.channel == "telegram" && time.Now().Unix() < w.account.PairExpires && in.Text == "/bind "+w.account.PairCode {
			w.account.Owner = in.Sender
			w.account.PairCode = ""
			if e := w.save(); e != nil {
				return e
			}
			w.status("已绑定", "")
			return w.account.reply(w.ctx, w.channel, in.Sender, in.ReplyToken, randomIMID(), imReply{Text: "已绑定 Mac Studio。发送 /project 选择项目，或直接描述任务。"})
		}
		return nil
	}
	if in.Sender != w.account.Owner {
		return nil
	}
	id := digest(w.gen + "|" + in.ID)
	dest, e := w.gateway.encrypt(id, imDestination{in.Sender, in.ReplyToken})
	if e != nil {
		return e
	}
	p := w.gateway.online(w.host)
	var reply []byte
	if p == nil || in.Sent < p.imOnline.Load() || in.Sent < time.Now().Add(-2*time.Minute).Unix() {
		reply, e = w.gateway.encrypt(id+"reply", imReply{Text: "发送时 Studio 离线或消息已过期，任务未执行。恢复后请重新发送。"})
		if e != nil {
			return e
		}
	}
	res, e := w.gateway.db.ExecContext(w.ctx, "INSERT INTO im_tasks(id,gen,dest,reply,created) VALUES(?,?,?,?,?) ON CONFLICT(id) DO NOTHING", id, w.gen, dest, reply, time.Now().Unix())
	if e != nil {
		return e
	}
	n, e := res.RowsAffected()
	if e != nil || n == 0 || reply != nil {
		return e
	}
	if !enqueue(p, Message{Type: "imTask", Stage: w.channel, EventID: id, Detail: in.Text, Token: w.gen}) {
		out, _ := w.gateway.encrypt(id+"reply", imReply{Text: "Studio 连接已中断，任务未送达，请重新发送。"})
		_, e = w.gateway.db.Exec("UPDATE im_tasks SET reply=? WHERE id=?", out, id)
		return e
	}
	return nil
}
func (w *imWorker) deliver(account imAccount) {
	for w.ctx.Err() == nil {
		var id string
		var dest, raw []byte
		e := w.gateway.db.QueryRowContext(w.ctx, "SELECT id,dest,reply FROM im_tasks WHERE gen=? AND delivered=0 AND reply IS NOT NULL ORDER BY created,rowid LIMIT 1", w.gen).Scan(&id, &dest, &raw)
		if e == nil {
			var target imDestination
			var reply imReply
			if w.gateway.decrypt(id, dest, &target) == nil && w.gateway.decrypt(id+"reply", raw, &reply) == nil {
				e = account.reply(w.ctx, w.channel, target.Sender, target.Context, id, reply)
				if e == nil {
					_, e = w.gateway.db.ExecContext(w.ctx, "UPDATE im_tasks SET delivered=1,dest=X'',reply=X'' WHERE id=?", id)
				}
			}
		}
		if e == nil {
			continue
		}
		delay := time.Second
		if !errors.Is(e, sql.ErrNoRows) {
			delay = 5 * time.Second
		}
		if !imWait(w.ctx, delay) {
			return
		}
	}
}

func (g *imGateway) progress(p *peer, id string, reply imReply) bool {
	var gen string
	var raw []byte
	err := g.db.QueryRow("SELECT t.gen,t.dest FROM im_tasks t JOIN im_channels c ON t.gen=c.gen WHERE id=? AND c.host=? AND t.reply IS NULL", id, p.device.ID).Scan(&gen, &raw)
	if errors.Is(err, sql.ErrNoRows) {
		return true
	}
	if err != nil {
		return false
	}
	var dest imDestination
	if g.decrypt(id, raw, &dest) != nil {
		return false
	}
	progress := digest(id + "start")
	target, e := g.encrypt(progress, dest)
	if e != nil {
		return false
	}
	result, e := g.encrypt(progress+"reply", reply)
	if e != nil {
		return false
	}
	_, e = g.db.Exec("INSERT OR IGNORE INTO im_tasks(id,gen,dest,reply,created) VALUES(?,?,?,?,?)", progress, gen, target, result, time.Now().Unix()-1)
	return e == nil
}
