package core

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestVisibility(t *testing.T) {
	if canView(viewChannel, "1", "2", map[string]bool{"3": true}, []Overwrite{
		{ID: "1", Deny: viewChannel}, {ID: "3", Allow: viewChannel}, {ID: "2", Type: 1, Deny: viewChannel},
	}) {
		t.Fatal("member deny must win")
	}
	if !canView(0, "1", "2", map[string]bool{"3": true, "4": true}, []Overwrite{{ID: "3", Deny: viewChannel}, {ID: "4", Allow: viewChannel}}) {
		t.Fatal("role allow must win over role deny")
	}
	if !canView(administrator, "1", "2", nil, []Overwrite{{ID: "1", Deny: viewChannel}}) {
		t.Fatal("administrator should bypass overwrites")
	}
}

func TestPasswordLogin(t *testing.T) {
	for _, tc := range []struct {
		name, body string
		status     int
		want       LoginResult
		wantError  string
	}{
		{"success", `{"token":"test-token"}`, 200, LoginResult{Token: "test-token"}, ""},
		{"MFA", `{"mfa":true,"totp":true,"sms":true,"ticket":"private"}`, 200, LoginResult{MFA: true}, ""},
		{"passkey", `{"webauthn":{"challenge":"private"}}`, 200, LoginResult{MFA: true}, ""},
		{"required action", `{"mfa":true,"required_actions":["update_password"]}`, 200, LoginResult{}, "password update"},
		{"no challenge", `{"webauthn":null}`, 200, LoginResult{}, "did not return a token"},
		{"rejected", `{"message":"private","code":50035}`, 400, LoginResult{}, "Discord code 50035"},
		{"CAPTCHA", `{"captcha_key":["private"]}`, 400, LoginResult{}, "CAPTCHA"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/auth/login" || r.Method != "POST" || r.Header.Get("Authorization") != "" {
					t.Error("unexpected password login request")
				}
				var body map[string]string
				if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body["login"] != "a@example.com" || body["password"] != "test" {
					t.Error("missing credentials")
				}
				w.WriteHeader(tc.status)
				io.WriteString(w, tc.body)
			}))
			defer server.Close()
			c := NewLoginClient()
			c.base = server.URL
			result, err := c.Login(context.Background(), "a@example.com", "test")
			if result != tc.want || (err == nil) != (tc.wantError == "") {
				t.Fatalf("unexpected login result: %+v, %v", result, err)
			}
			if err != nil && (!strings.Contains(err.Error(), tc.wantError) || strings.Contains(err.Error(), "private")) {
				t.Fatalf("unexpected login error: %v", err)
			}
		})
	}
}

func TestRequests(t *testing.T) {
	rejected := false
	fixture := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "test-token" {
			t.Error("incorrect authentication")
		}
		switch r.URL.Path {
		case "/users/@me/guilds":
			io.WriteString(w, `[{"id":"1","name":"fixture"}]`)
		case "/guilds/1/channels":
			if r.URL.Query().Get("permissions") != "true" {
				t.Error("missing calculated channel permissions")
			}
			io.WriteString(w, `[{"id":"9","name":"private","type":0,"permissions":"0"},{"id":"3","name":"general","type":0,"permissions":"1024"}]`)
		case "/channels/3/messages":
			const data = `{"id":"90071992547409931","channel_id":"3","content":"こんにちは","author":{"id":"2","username":"bot"},"timestamp":"2026-11-29T00:00:00Z"}`
			if r.Method == "POST" {
				var body struct {
					Content  string
					Nonce    string
					Enforce  bool                     `json:"enforce_nonce"`
					Mentions struct{ Parse []string } `json:"allowed_mentions"`
				}
				if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.Content != "こんにちは" || body.Nonce != "test-nonce" || !body.Enforce || body.Mentions.Parse == nil || len(body.Mentions.Parse) != 0 {
					t.Errorf("invalid send: %+v, %v", body, err)
				}
				if rejected {
					w.WriteHeader(429)
					io.WriteString(w, `{"retry_after":1.5,"message":"test-token"}`)
					return
				}
				io.WriteString(w, data)
				return
			}
			if r.URL.Query().Get("before") != "90071992547409932" || r.URL.Query().Get("limit") != "50" {
				t.Errorf("unexpected query: %s", r.URL.RawQuery)
			}
			io.WriteString(w, "["+data+"]")
		default:
			t.Errorf("unexpected request: %s", r.URL)
			w.WriteHeader(404)
		}
	}))
	defer fixture.Close()
	c, _ := NewUser("test-token")
	c.base = fixture.URL
	ctx := context.Background()
	if guilds, err := c.Guilds(ctx); err != nil || len(guilds) != 1 {
		t.Fatalf("guilds: %+v %v", guilds, err)
	}
	if channels, err := c.Channels(ctx, "1"); err != nil || len(channels) != 1 || channels[0].ID != "3" {
		t.Fatalf("channels: %+v %v", channels, err)
	}
	if messages, err := c.History(ctx, "3", "90071992547409932", 50); err != nil || len(messages) != 1 || messages[0].ID != "90071992547409931" {
		t.Fatalf("history: %+v %v", messages, err)
	}
	if message, err := c.Send(ctx, "3", "こんにちは", "test-nonce"); err != nil || message.ID != "90071992547409931" {
		t.Fatalf("send: %+v %v", message, err)
	}
	rejected = true
	_, err := c.Send(ctx, "3", "こんにちは", "test-nonce")
	var api *APIError
	if !errors.As(err, &api) || api.Status != 429 || api.RetryAfter != 1.5 || strings.Contains(err.Error(), "test-token") {
		t.Fatalf("rate limit: %v", err)
	}
	if _, err := c.History(ctx, "../guilds", "", 5); err == nil {
		t.Fatal("accepted invalid channel ID")
	}
}

func TestChannelPermissionsFallback(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/guilds/1/channels":
			io.WriteString(w, `[{"id":"3","type":0},{"id":"9","type":0,"permission_overwrites":[{"id":"2","type":1,"deny":"1024","allow":"0"}]}]`)
		case "/users/@me":
			io.WriteString(w, `{"id":"2"}`)
		case "/guilds/1":
			io.WriteString(w, `{"owner_id":"99","roles":[{"id":"4","permissions":"1024"}]}`)
		case "/users/@me/guilds/1/member":
			io.WriteString(w, `{"roles":["4"]}`)
		default:
			t.Errorf("unexpected request: %s", r.URL.Path)
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	c := newClient(server.URL)
	channels, err := c.Channels(context.Background(), "1")
	if err != nil || len(channels) != 1 || channels[0].ID != "3" {
		t.Fatalf("channels: %+v %v", channels, err)
	}
}

func TestActiveThreads(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if r.URL.Path != "/channels/3/threads/search" || q.Get("archived") != "false" || q.Get("sort_by") != "creation_time" || q.Get("sort_order") != "desc" {
			t.Errorf("unexpected search: %s", r.URL)
		}
		switch q.Get("max_id") {
		case "":
			io.WriteString(w, `{"threads":[{"id":"5","type":11,"parent_id":"3"}],"has_more":true}`)
		case "5":
			io.WriteString(w, `{"threads":[{"id":"4","type":12,"parent_id":"3"}],"has_more":false}`)
		default:
			t.Errorf("unexpected cursor: %s", r.URL)
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	c := newClient(server.URL)
	threads, err := c.ActiveThreads(context.Background(), "3")
	if err != nil || len(threads) != 2 || threads[0].ID != "5" || threads[1].ID != "4" {
		t.Fatalf("threads: %+v %v", threads, err)
	}
}

func TestChannelListingDenied(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusForbidden)
		io.WriteString(w, `{"code":50001,"message":"private details"}`)
	}))
	defer server.Close()
	c := newClient(server.URL)
	_, err := c.Channels(context.Background(), "1")
	var api *APIError
	if !errors.As(err, &api) || api.Status != 403 || err.Error() != "list server channels: Discord denied access (HTTP 403, Discord code 50001)" {
		t.Fatalf("expected the channel listing error: %v", err)
	}
}
