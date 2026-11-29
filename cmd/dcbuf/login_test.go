package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/Shougo/goda.vim/sdk"
)

type loginTransport func(*http.Request) (*http.Response, error)

func (f loginTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

type loginHost struct {
	sdk.Host
	replies chan string
}

func (h loginHost) Notify(_ context.Context, _ string, args ...any) error {
	h.replies <- args[1].(string)
	return nil
}

func TestLoginRPCWithExistingToken(t *testing.T) {
	original := http.DefaultTransport
	t.Cleanup(func() { http.DefaultTransport = original })
	http.DefaultTransport = loginTransport(func(r *http.Request) (*http.Response, error) {
		response := &http.Response{StatusCode: http.StatusOK, Header: make(http.Header)}
		var body string
		switch r.URL.Path {
		case "/api/v9/auth/login":
			body = `{"mfa":true,"totp":true,"ticket":"ticket","login_instance_id":"instance"}`
		case "/api/v10/users/@me":
			if r.Method != "GET" {
				t.Error("expected a read-only token check")
			}
			switch r.Header.Get("Authorization") {
			case "fixture-token":
				body = `{"id":"123"}`
			case "fixture-bot":
				body = `{"id":"123","bot":true}`
			default:
				response.StatusCode = http.StatusUnauthorized
				body = `{"message":"private"}`
			}
		default:
			t.Errorf("unexpected path %s", r.URL.Path)
			response.StatusCode = http.StatusNotFound
		}
		response.Body = io.NopCloser(strings.NewReader(body))
		return response, nil
	})
	a := &adapter{}
	h := loginHost{replies: make(chan string, 1)}
	call := func(query map[string]any, token string) string {
		t.Helper()
		_, err := a.Handlers()["request"](context.Background(), h, []any{int64(1), query, token})
		if err != nil {
			t.Fatal(err)
		}
		select {
		case reply := <-h.replies:
			return reply
		case <-time.After(3 * time.Second):
			t.Fatal("RPC timed out")
			return ""
		}
	}
	login := call(map[string]any{"op": "login", "email": "test@example.com", "password": "fixture"}, "")
	if login != `{"result":{"mfa":true}}` {
		t.Fatal("expected only the MFA flag at the RPC boundary")
	}
	validate := map[string]any{"op": "validate_token"}
	if call(validate, "fixture-token") != `{"result":true}` {
		t.Fatal("expected a validated user token")
	}
	var rejected struct {
		Status int
		Error  string
	}
	reply := call(validate, "fixture-rejected")
	if err := json.Unmarshal([]byte(reply), &rejected); err != nil || rejected.Status != 401 || strings.Contains(reply, "private") || strings.Contains(reply, "fixture-rejected") {
		t.Fatal("expected a sanitized token rejection")
	}
	if !strings.Contains(call(validate, "fixture-bot"), "personal Discord account") {
		t.Fatal("accepted a bot token")
	}
}
