// Personal direct-message adapters. HTTP errors intentionally exclude URLs,
// which can carry the Telegram bot credential or Weixin pairing token.
package gateway

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const weixinOrigin = "https://ilinkai.weixin.qq.com"

var telegramToken = regexp.MustCompile("^[0-9]{5,20}:[a-zA-Z0-9_-]{25,100}$")
var errIMProvider = errors.New("channel request failed")
var imHTTP = &http.Client{Timeout: 42 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}

type imAccount struct {
	Token, Origin, Owner, Cursor, PairCode string
	PairExpires                            int64
}
type imIncoming struct {
	ID, Sender, Text, ReplyToken string
	Sent                         int64
}

func weixinURL(raw string) (string, error) {
	u, e := url.Parse(raw)
	if e != nil || u.Scheme != "https" || u.User != nil || u.Port() != "" || !(u.Hostname() == "ilinkai.weixin.qq.com" || strings.HasSuffix(u.Hostname(), ".weixin.qq.com")) {
		return "", errIMProvider
	}
	return "https://" + u.Hostname(), nil
}
func imRequest(ctx context.Context, endpoint, token string, body, out any) error {
	var input io.Reader
	method := "GET"
	if body != nil {
		data, e := json.Marshal(body)
		if e != nil {
			return e
		}
		input = bytes.NewReader(data)
		method = "POST"
	}
	req, e := http.NewRequestWithContext(ctx, method, endpoint, input)
	if e != nil {
		return errIMProvider
	}
	req.Header.Set("Content-Type", "application/json")
	if strings.HasSuffix(req.URL.Hostname(), ".weixin.qq.com") {
		req.Header.Set("iLink-App-Id", "bot")
		req.Header.Set("iLink-App-ClientVersion", "196608")
		var n [4]byte
		if _, e = rand.Read(n[:]); e != nil {
			return e
		}
		req.Header.Set("X-WECHAT-UIN", base64.StdEncoding.EncodeToString([]byte(strconv.FormatUint(uint64(binary.BigEndian.Uint32(n[:])), 10))))
		if token != "" {
			req.Header.Set("AuthorizationType", "ilink_bot_token")
			req.Header.Set("Authorization", "Bearer "+token)
		}
	}
	res, e := imHTTP.Do(req)
	if e != nil {
		return errIMProvider
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		return errIMProvider
	}
	data, e := io.ReadAll(io.LimitReader(res.Body, 2<<20))
	if e != nil {
		return errIMProvider
	}
	if len(bytes.TrimSpace(data)) == 0 && strings.HasSuffix(endpoint, "/sendmessage") {
		return nil
	}
	var status struct {
		OK           *bool
		Ret, Errcode int
	}
	if json.Unmarshal(data, &status) != nil || status.OK != nil && !*status.OK || status.Ret != 0 || status.Errcode != 0 {
		return errIMProvider
	}
	if out != nil && json.Unmarshal(data, out) != nil {
		return errIMProvider
	}
	return nil
}
func (a imAccount) telegram(method string) string {
	return "https://api.telegram.org/bot" + a.Token + "/" + method
}
func (a imAccount) poll(ctx context.Context, channel string) ([]imIncoming, string, error) {
	var result []imIncoming
	if channel == "telegram" {
		offset, _ := strconv.ParseInt(a.Cursor, 10, 64)
		var res struct {
			Result []struct {
				ID      int64 `json:"update_id"`
				Message struct {
					Text string
					Date int64
					Chat struct {
						ID   int64
						Type string
					}
					From struct {
						ID  int64
						Bot bool `json:"is_bot"`
					}
				}
			}
		}
		e := imRequest(ctx, a.telegram("getUpdates"), "", map[string]any{"offset": offset, "timeout": 20, "allowed_updates": []string{"message"}}, &res)
		if e != nil {
			return nil, a.Cursor, e
		}
		for _, u := range res.Result {
			offset = u.ID + 1
			m := u.Message
			if m.Chat.Type == "private" && m.From.ID == m.Chat.ID && !m.From.Bot && m.Text != "" {
				result = append(result, imIncoming{ID: strconv.FormatInt(u.ID, 10), Sender: strconv.FormatInt(m.From.ID, 10), Text: m.Text, Sent: m.Date})
			}
		}
		return result, strconv.FormatInt(offset, 10), nil
	}
	var res struct {
		Cursor string `json:"get_updates_buf"`
		Msgs   []struct {
			ID      json.RawMessage `json:"message_id"`
			From    string          `json:"from_user_id"`
			Group   string          `json:"group_id"`
			Type    int             `json:"message_type"`
			Sent    int64           `json:"create_time_ms"`
			Context string          `json:"context_token"`
			Items   []struct {
				Type int
				Text struct{ Text string } `json:"text_item"`
			} `json:"item_list"`
		}
	}
	e := imRequest(ctx, a.Origin+"/ilink/bot/getupdates", a.Token, map[string]any{"get_updates_buf": a.Cursor, "base_info": map[string]string{"channel_version": "3.0.0"}}, &res)
	if e != nil {
		return nil, a.Cursor, e
	}
	for _, m := range res.Msgs {
		id := strings.Trim(string(m.ID), "\"")
		if m.Type != 1 || m.Group != "" || m.From == "" || id == "" || id == "null" {
			continue
		}
		for _, item := range m.Items {
			if item.Type == 1 && item.Text.Text != "" {
				result = append(result, imIncoming{ID: id, Sender: m.From, Text: item.Text.Text, Sent: m.Sent / 1000, ReplyToken: m.Context})
				break
			}
		}
	}
	if res.Cursor == "" {
		res.Cursor = a.Cursor
	}
	return result, res.Cursor, nil
}

type imReply struct {
	Text    string   `json:"text"`
	Choices []string `json:"choices,omitempty"`
}

func (a imAccount) reply(ctx context.Context, channel, sender, replyToken, id string, reply imReply) error {
	if channel == "telegram" {
		body := map[string]any{"chat_id": sender, "text": reply.Text}
		if len(reply.Choices) > 0 {
			var rows [][]string
			for _, choice := range reply.Choices {
				rows = append(rows, []string{choice})
			}
			body["reply_markup"] = map[string]any{"keyboard": rows, "one_time_keyboard": true, "resize_keyboard": true}
		}
		return imRequest(ctx, a.telegram("sendMessage"), "", body, nil)
	}
	msg := map[string]any{"from_user_id": "", "to_user_id": sender, "client_id": id, "message_type": 2, "message_state": 2, "context_token": replyToken, "item_list": []any{map[string]any{"type": 1, "text_item": map[string]string{"text": reply.Text}}}}
	return imRequest(ctx, a.Origin+"/ilink/bot/sendmessage", a.Token, map[string]any{"msg": msg, "base_info": map[string]string{"channel_version": "3.0.0"}}, nil)
}
func (w *imWorker) loginWeixin() error {
	var qr struct {
		Code  string `json:"qrcode"`
		Image string `json:"qrcode_img_content"`
	}
	ctx, done := context.WithTimeout(w.ctx, 5*time.Minute)
	defer done()
	if e := imRequest(ctx, weixinOrigin+"/ilink/bot/get_bot_qrcode?bot_type=3", "", map[string]any{"local_token_list": []string{}}, &qr); e != nil || qr.Code == "" || qr.Image == "" {
		return errIMProvider
	}
	w.status("请用个人微信扫码并确认绑定", qr.Image)
	origin := weixinOrigin
	pin := ""
	for ctx.Err() == nil {
		var res struct {
			Status   string
			Token    string `json:"bot_token"`
			Owner    string `json:"ilink_user_id"`
			Base     string `json:"baseurl"`
			Redirect string `json:"redirect_host"`
		}
		endpoint := origin + "/ilink/bot/get_qrcode_status?qrcode=" + url.QueryEscape(qr.Code)
		if pin != "" {
			endpoint += "&verify_code=" + url.QueryEscape(pin)
		}
		e := imRequest(ctx, endpoint, "", nil, &res)
		if e != nil {
			if !imWait(ctx, 2*time.Second) {
				break
			}
			continue
		}
		switch res.Status {
		case "confirmed":
			base := weixinOrigin
			if res.Base != "" {
				base, e = weixinURL(res.Base)
			}
			if e != nil || res.Token == "" || res.Owner == "" {
				return errIMProvider
			}
			w.account = imAccount{Token: res.Token, Owner: res.Owner, Origin: base}
			return nil
		case "scaned_but_redirect", "binded_redirect":
			if res.Redirect != "" {
				origin, e = weixinURL("https://" + res.Redirect)
				if e != nil {
					return e
				}
			}
		case "need_verifycode", "confirmed_but_need_verifycode":
			w.status("请输入微信手机端显示的配对码", "")
			select {
			case pin = <-w.pin:
			case <-ctx.Done():
				return ctx.Err()
			}
		case "expired", "verify_code_blocked":
			return fmt.Errorf("qr expired")
		}
		if !imWait(ctx, time.Second) {
			break
		}
	}
	return ctx.Err()
}
func imWait(ctx context.Context, d time.Duration) bool {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-t.C:
		return true
	}
}
