package core

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"
)

type Client struct {
	authorization string
	base          string
	http          *http.Client
}

func NewUser(token string) (*Client, error) {
	if token == "" || strings.IndexFunc(token, func(r rune) bool { return r < 33 || r > 126 }) >= 0 {
		return nil, errors.New("open :DcBuf to sign in or set DCBUF_USER_TOKEN to a valid Discord user token")
	}
	c := newClient("https://discord.com/api/v10")
	c.authorization = token
	return c, nil
}

func NewLoginClient() *Client {
	return newClient("https://discord.com/api/v9")
}

func newClient(base string) *Client {
	return &Client{base: base, http: &http.Client{
		Timeout:       12 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
}

type LoginResult struct {
	Token string `json:"token,omitempty"`
	MFA   bool   `json:"mfa,omitempty"`
}

func (c *Client) Login(ctx context.Context, email, password string) (LoginResult, error) {
	var reply struct {
		LoginResult
		WebAuthn        json.RawMessage `json:"webauthn"`
		RequiredActions []string        `json:"required_actions"`
	}
	err := c.call(ctx, "POST", "/auth/login", map[string]string{"login": email, "password": password}, &reply)
	if err != nil {
		return LoginResult{}, err
	}
	for _, action := range reply.RequiredActions {
		if action == "update_password" {
			return LoginResult{}, errors.New("Discord requires a password update; complete it in the official client before signing in")
		}
	}
	if len(reply.RequiredActions) > 0 {
		return LoginResult{}, errors.New("Discord requires additional account actions; check the official client before signing in")
	}
	if reply.Token != "" {
		return LoginResult{Token: reply.Token}, nil
	}
	if reply.MFA {
		return LoginResult{MFA: true}, nil
	}
	switch string(reply.WebAuthn) {
	case "", "false", "null", `""`:
		return LoginResult{}, errors.New("Discord did not return a token or a recognized MFA challenge")
	default:
		return LoginResult{MFA: true}, nil
	}
}

type APIError struct {
	Status      int
	RetryAfter  float64
	authStage   string
	discordCode int
}

func (e *APIError) Error() string {
	switch e.Status {
	case 400:
		if e.authStage != "" {
			if e.discordCode != 0 {
				return fmt.Sprintf("Discord rejected %s (HTTP 400, Discord code %d)", e.authStage, e.discordCode)
			}
			return fmt.Sprintf("Discord rejected %s (HTTP 400)", e.authStage)
		}
	case 401:
		return "Discord rejected the token (401)"
	case 403:
		if e.discordCode != 0 {
			return fmt.Sprintf("Discord denied access (HTTP 403, Discord code %d)", e.discordCode)
		}
		return "Discord denied access (HTTP 403)"
	case 404:
		return "Discord resource not found (404)"
	case 429:
		return fmt.Sprintf("Discord rate limit; retry after %.1fs", e.RetryAfter)
	}
	return fmt.Sprintf("Discord HTTP %d", e.Status)
}

func (c *Client) call(ctx context.Context, method, path string, body any, out any) error {
	var payload []byte
	if body != nil {
		var err error
		payload, err = json.Marshal(body)
		if err != nil {
			return err
		}
	}
	req, err := http.NewRequestWithContext(ctx, method, c.base+path, bytes.NewReader(payload))
	if err != nil {
		return errors.New("invalid Discord request")
	}
	if c.authorization != "" {
		req.Header.Set("Authorization", c.authorization)
	}
	req.Header.Set("User-Agent", "dcbuf.nvim/0.1.0")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := c.http.Do(req)
	if err != nil {
		return errors.New("Discord request did not complete")
	}
	defer res.Body.Close()
	data, err := io.ReadAll(io.LimitReader(res.Body, 8<<20+1))
	if err != nil || len(data) > 8<<20 {
		return errors.New("could not read Discord response")
	}
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		if path == "/auth/login" && res.StatusCode == http.StatusBadRequest {
			var challenge struct {
				Captcha json.RawMessage `json:"captcha_key"`
				Code    int             `json:"code"`
			}
			_ = json.Unmarshal(data, &challenge)
			if len(challenge.Captcha) > 0 && string(challenge.Captcha) != "null" {
				return errors.New("Discord requires a CAPTCHA; choose an existing user token to sign in")
			}
			return &APIError{Status: res.StatusCode, authStage: "email/password login", discordCode: challenge.Code}
		}
		e := &APIError{Status: res.StatusCode}
		if e.Status == http.StatusForbidden {
			var denied struct {
				Code int `json:"code"`
			}
			_ = json.Unmarshal(data, &denied)
			e.discordCode = denied.Code
		}
		if e.Status == 429 {
			var b struct {
				Retry float64 `json:"retry_after"`
			}
			_ = json.Unmarshal(data, &b)
			e.RetryAfter = b.Retry
			if e.RetryAfter <= 0 {
				e.RetryAfter, _ = strconv.ParseFloat(res.Header.Get("Retry-After"), 64)
			}
			if e.RetryAfter <= 0 {
				e.RetryAfter = 1
			}
		}
		return e
	}
	if err := json.Unmarshal(data, out); err != nil {
		return errors.New("invalid Discord response")
	}
	return nil
}

type Guild struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}
type User struct {
	ID         string `json:"id"`
	Username   string `json:"username"`
	GlobalName string `json:"global_name"`
	Bot        bool   `json:"bot"`
}
type Overwrite struct {
	ID    string `json:"id"`
	Type  int    `json:"type"`
	Allow uint64 `json:"allow,string"`
	Deny  uint64 `json:"deny,string"`
}
type Channel struct {
	ID         string      `json:"id"`
	Name       string      `json:"name"`
	Type       int         `json:"type"`
	Parent     string      `json:"parent_id"`
	Position   int         `json:"position"`
	Overwrites []Overwrite `json:"permission_overwrites,omitempty"`
}
type Message struct {
	ID          string    `json:"id"`
	Channel     string    `json:"channel_id"`
	Content     string    `json:"content"`
	Author      User      `json:"author"`
	Timestamp   time.Time `json:"timestamp"`
	Thread      *Channel  `json:"thread,omitempty"`
	Attachments []struct {
		Name string `json:"filename"`
	} `json:"attachments,omitempty"`
	Reactions []struct {
		Count int `json:"count"`
		Emoji struct {
			Name string `json:"name"`
			ID   string `json:"id"`
		} `json:"emoji"`
	} `json:"reactions,omitempty"`
}
type role struct {
	ID          string `json:"id"`
	Permissions uint64 `json:"permissions,string"`
}

const viewChannel = uint64(1 << 10)
const administrator = uint64(1 << 3)

func canView(base uint64, guild, member string, roles map[string]bool, overwrites []Overwrite) bool {
	if base&administrator != 0 {
		return true
	}
	var everyoneAllow, everyoneDeny, roleAllow, roleDeny, memberAllow, memberDeny uint64
	for _, o := range overwrites {
		switch {
		case o.Type == 0 && o.ID == guild:
			everyoneAllow, everyoneDeny = o.Allow, o.Deny
		case o.Type == 0 && roles[o.ID]:
			roleAllow, roleDeny = roleAllow|o.Allow, roleDeny|o.Deny
		case o.Type == 1 && o.ID == member:
			memberAllow, memberDeny = o.Allow, o.Deny
		}
	}
	p := (base &^ everyoneDeny) | everyoneAllow
	p = (p &^ roleDeny) | roleAllow
	p = (p &^ memberDeny) | memberAllow
	return p&viewChannel != 0
}
func validID(s string) bool {
	n, e := strconv.ParseUint(s, 10, 64)
	return e == nil && n > 0 && strconv.FormatUint(n, 10) == s
}

func (c *Client) Guilds(ctx context.Context) ([]Guild, error) {
	var result = []Guild{}
	after := "0"
	for {
		var page []Guild
		if err := c.call(ctx, "GET", "/users/@me/guilds?limit=200&after="+after, nil, &page); err != nil {
			return nil, err
		}
		result = append(result, page...)
		if len(page) < 200 {
			break
		}
		next := after
		for _, g := range page {
			if validID(g.ID) && (len(g.ID) > len(next) || len(g.ID) == len(next) && g.ID > next) {
				next = g.ID
			}
		}
		if next == after {
			return nil, errors.New("guild pagination stalled")
		}
		after = next
	}
	sort.SliceStable(result, func(i, j int) bool { return result[i].Name < result[j].Name })
	return result, nil
}

func (c *Client) CurrentUser(ctx context.Context) (User, error) {
	var me User
	if err := c.call(ctx, "GET", "/users/@me", nil, &me); err != nil {
		return User{}, err
	}
	if me.Bot || !validID(me.ID) {
		return User{}, errors.New("expected a personal Discord account")
	}
	return me, nil
}

// If a channel omits calculated permissions, use
// the member's roles and the returned overwrites before displaying any names.
func (c *Client) channelVisibility(ctx context.Context, id string) (func(Channel) bool, error) {
	me, err := c.CurrentUser(ctx)
	if err != nil {
		return nil, fmt.Errorf("get current user: %w", err)
	}
	root := "/guilds/" + id
	var guild struct {
		Owner string `json:"owner_id"`
		Roles []role `json:"roles"`
	}
	if err := c.call(ctx, "GET", root, nil, &guild); err != nil {
		return nil, fmt.Errorf("get server roles: %w", err)
	}
	if guild.Owner == me.ID {
		return func(Channel) bool { return true }, nil
	}
	var member struct {
		Roles []string `json:"roles"`
	}
	if err := c.call(ctx, "GET", "/users/@me/guilds/"+id+"/member", nil, &member); err != nil {
		return nil, fmt.Errorf("get your server membership: %w", err)
	}
	roleSet := map[string]bool{}
	for _, id := range member.Roles {
		roleSet[id] = true
	}
	var base uint64
	for _, r := range guild.Roles {
		if r.ID == id || roleSet[r.ID] {
			base |= r.Permissions
		}
	}
	return func(ch Channel) bool { return canView(base, id, me.ID, roleSet, ch.Overwrites) }, nil
}

func (c *Client) Channels(ctx context.Context, id string) ([]Channel, error) {
	if !validID(id) {
		return nil, errors.New("invalid server ID")
	}
	var channels []struct {
		Channel
		Permissions *uint64 `json:"permissions,string"`
	}
	if err := c.call(ctx, "GET", "/guilds/"+id+"/channels?permissions=true", nil, &channels); err != nil {
		return nil, fmt.Errorf("list server channels: %w", err)
	}
	result := []Channel{}
	var fallback func(Channel) bool
	for _, ch := range channels {
		if !validID(ch.ID) {
			continue
		}
		switch ch.Type {
		case 0, 5, 15, 16:
		default:
			continue
		}
		if ch.Permissions != nil {
			if *ch.Permissions&(viewChannel|administrator) == 0 {
				continue
			}
		} else {
			if fallback == nil {
				var err error
				fallback, err = c.channelVisibility(ctx, id)
				if err != nil {
					return nil, err
				}
			}
			if !fallback(ch.Channel) {
				continue
			}
		}
		ch.Overwrites = nil
		result = append(result, ch.Channel)
	}
	sort.SliceStable(result, func(i, j int) bool { return result[i].Position < result[j].Position })
	return result, nil
}

func (c *Client) ActiveThreads(ctx context.Context, parent string) ([]Channel, error) {
	if !validID(parent) {
		return nil, errors.New("invalid parent channel ID")
	}
	// The guild-wide active-threads endpoint is for bots. Personal accounts
	// search the selected channel, with Discord enforcing thread membership.
	path := "/channels/" + parent + "/threads/search?archived=false&sort_by=creation_time&sort_order=desc&limit=25"
	result := []Channel{}
	var before uint64
	for {
		page := path
		if before != 0 {
			page += "&max_id=" + strconv.FormatUint(before, 10)
		}
		var reply struct {
			Threads []Channel `json:"threads"`
			More    bool      `json:"has_more"`
			Code    int       `json:"code"`
		}
		if err := c.call(ctx, "GET", page, nil, &reply); err != nil {
			return nil, fmt.Errorf("list active threads: %w", err)
		}
		if reply.Code == 110000 {
			return nil, errors.New("Discord is indexing this channel; try opening its threads again shortly")
		}
		if reply.Threads == nil {
			return nil, errors.New("Discord did not return a thread list")
		}
		var oldest uint64
		for _, ch := range reply.Threads {
			id, err := strconv.ParseUint(ch.ID, 10, 64)
			if err != nil || id == 0 || (before != 0 && id >= before) || ch.Parent != parent || ch.Type < 10 || ch.Type > 12 {
				return nil, errors.New("Discord returned an invalid thread page")
			}
			if oldest == 0 || id < oldest {
				oldest = id
			}
			ch.Overwrites = nil
			result = append(result, ch)
		}
		if !reply.More {
			return result, nil
		}
		if oldest == 0 {
			return nil, errors.New("Discord thread pagination stalled")
		}
		before = oldest
	}
}

func (c *Client) History(ctx context.Context, channel, before string, limit int) ([]Message, error) {
	if !validID(channel) || (before != "" && !validID(before)) || limit < 1 || limit > 100 {
		return nil, errors.New("invalid history request")
	}
	path := "/channels/" + channel + "/messages?limit=" + strconv.Itoa(limit)
	if before != "" {
		path += "&before=" + before
	}
	result := []Message{}
	if err := c.call(ctx, "GET", path, nil, &result); err != nil {
		return nil, err
	}
	for _, m := range result {
		if !validID(m.ID) || m.Channel != channel || m.Author.ID == "" {
			return nil, errors.New("Discord returned invalid history")
		}
	}
	return result, nil
}

func (c *Client) Send(ctx context.Context, channel, content, nonce string) (Message, error) {
	var result Message
	if !validID(channel) || strings.TrimSpace(content) == "" || len(nonce) == 0 || len(nonce) > 25 {
		return result, errors.New("invalid send request")
	}
	body := map[string]any{"content": content, "nonce": nonce, "enforce_nonce": true, "allowed_mentions": map[string]any{"parse": []string{}}}
	if err := c.call(ctx, "POST", "/channels/"+channel+"/messages", body, &result); err != nil {
		return result, err
	}
	if result.Channel != channel || !validID(result.ID) || result.Author.ID == "" {
		return result, errors.New("Discord did not confirm a message in this channel")
	}
	return result, nil
}
