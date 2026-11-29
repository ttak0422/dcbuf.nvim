package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

func TestGatewaySubscriptionAndResume(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c, err := websocket.Accept(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer c.CloseNow()
		write := func(raw string) {
			if err := c.Write(ctx, websocket.MessageText, []byte(raw)); err != nil {
				t.Error(err)
			}
		}
		write(`{"op":10,"d":{"heartbeat_interval":45000}}`)
		var p packet
		if err := wsjson.Read(ctx, c, &p); err != nil {
			t.Error(err)
			return
		}
		switch p.Op {
		case 2:
			write(`{"op":0,"t":"READY","s":1,"d":{"session_id":"fixture","resume_gateway_url":"wss://gateway.discord.gg"}}`)
		case 6:
			var data struct {
				ID  string `json:"session_id"`
				Seq int
			}
			if json.Unmarshal(p.D, &data) != nil || data.ID != "fixture" || data.Seq != 3 {
				t.Error("incorrect resume payload")
			}
			write(`{"op":0,"t":"RESUMED","s":4,"d":{}}`)
		default:
			t.Errorf("unexpected handshake: %d", p.Op)
			return
		}
		for {
			if err := wsjson.Read(ctx, c, &p); err != nil {
				t.Error(err)
				return
			}
			if p.Op == 1 {
				write(`{"op":11,"d":null}`)
				continue
			}
			if p.Op != 37 || !strings.Contains(string(p.D), `"thread_member_lists":["20"]`) {
				t.Error("missing thread subscription")
			}
			break
		}
		write(`{"op":0,"t":"MESSAGE_CREATE","s":2,"d":{"channel_id":"99","id":"201"}}`)
		write(`{"op":0,"t":"MESSAGE_UPDATE","s":3,"d":{"channel_id":"20","id":"200"}}`)
		write(`{"op":7,"d":null}`)
	}))
	defer server.Close()
	s := session{watches: []watch{{Guild: "10", Channel: "20", Thread: true}}}
	for range 2 {
		var events []string
		err := s.connect(ctx, "ws"+strings.TrimPrefix(server.URL, "http"), "test-token", nil, func(ch, id, event string) {
			events = append(events, event+":"+ch+":"+id)
		})
		if err == nil || err.Error() != "gateway requested reconnect" || strings.Join(events, ",") != "sync::,MESSAGE_UPDATE:20:200" {
			t.Fatalf("gateway dispatch: %v, %v", events, err)
		}
		if s.resumeURL != "wss://gateway.discord.gg?v=10&encoding=json" {
			t.Fatal("did not retain the resume endpoint")
		}
	}
}
