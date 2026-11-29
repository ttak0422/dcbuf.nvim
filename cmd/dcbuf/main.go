package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"time"

	"github.com/Shougo/goda.vim/host"
	"github.com/Shougo/goda.vim/sdk"
	"github.com/ttak0422/dcbuf.nvim/core"
)

type request struct {
	Op       string
	ID       string
	Before   string
	Limit    int
	Content  string
	Nonce    string
	Email    string
	Password string
}

func run(ctx context.Context, r request, token string) (any, error) {
	if r.Op == "login" {
		return core.NewLoginClient().Login(ctx, r.Email, r.Password)
	}
	c, err := core.NewUser(token)
	if err != nil {
		return nil, err
	}
	switch r.Op {
	case "validate_token":
		_, err := c.CurrentUser(ctx)
		return err == nil, err
	case "guilds":
		return c.Guilds(ctx)
	case "channels":
		return c.Channels(ctx, r.ID)
	case "threads":
		return c.ActiveThreads(ctx, r.ID)
	case "history":
		return c.History(ctx, r.ID, r.Before, r.Limit)
	case "send":
		return c.Send(ctx, r.ID, r.Content, r.Nonce)
	}
	return nil, errors.New("unknown dcbuf operation")
}

type adapter struct {
	gateway gateway
}

func (*adapter) Name() string       { return "dcbuf" }
func (*adapter) ScriptVersion() int { return 3 }
func (a *adapter) Handlers() map[string]sdk.Handler {
	return map[string]sdk.Handler{"request": a.handle, "watch": a.gateway.configure}
}
func (a *adapter) Close(context.Context) error {
	a.gateway.mu.Lock()
	defer a.gateway.mu.Unlock()
	a.gateway.stop()
	return nil
}

func (a *adapter) handle(_ context.Context, h sdk.Host, args []any) (any, error) {
	var id int
	var r request
	var token string
	if err := sdk.DecodeArgs(args, &id, &r, &token); err != nil {
		return nil, errors.New("invalid dcbuf request")
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
		defer cancel()
		result, err := run(ctx, r, token)
		data, err := json.Marshal(envelope(result, err))
		if err != nil {
			data = []byte(`{"error":"invalid dcbuf response"}`)
		}
		_ = h.Notify(context.Background(), "dcbuf#event", id, string(data))
	}()
	return nil, nil
}

func main() {
	if len(os.Args) > 1 {
		host.Main(&adapter{})
		return
	}
	var request request
	var result any
	decoder := json.NewDecoder(io.LimitReader(os.Stdin, 65536))
	decoder.DisallowUnknownFields()
	err := decoder.Decode(&request)
	if err != nil {
		err = errors.New("invalid dcbuf request")
	} else {
		ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
		result, err = run(ctx, request, os.Getenv("DCBUF_USER_TOKEN"))
		cancel()
	}
	if err := json.NewEncoder(os.Stdout).Encode(envelope(result, err)); err != nil {
		fmt.Fprintln(os.Stderr, "dcbuf: could not return response")
		os.Exit(1)
	}
}

func envelope(result any, err error) map[string]any {
	response := map[string]any{"result": result}
	if err != nil {
		response = map[string]any{"error": err.Error()}
		var api *core.APIError
		if errors.As(err, &api) {
			response["status"] = api.Status
			response["retry_after"] = api.RetryAfter
		}
	}
	return response
}
