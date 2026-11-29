package main

import (
	"context"
	"encoding/json"
	"errors"
	"math/rand/v2"
	"net/url"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/Shougo/goda.vim/sdk"
	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

type watch struct {
	Guild, Channel string
	Thread         bool
}

type gateway struct {
	mu      sync.Mutex
	version int
	token   string
	cancel  context.CancelFunc
	updates chan []watch
}

func (g *gateway) configure(_ context.Context, h sdk.Host, args []any) (any, error) {
	var version int
	var token string
	var watches []watch
	if err := sdk.DecodeArgs(args, &version, &token, &watches); err != nil {
		return nil, errors.New("invalid gateway subscription")
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	if version <= g.version {
		return nil, nil
	}
	g.version = version
	if len(watches) == 0 || token != g.token {
		g.stop()
	}
	if len(watches) == 0 || token == "" {
		return nil, nil
	}
	if g.cancel == nil {
		ctx, cancel := context.WithCancel(context.Background())
		g.token, g.cancel = token, cancel
		g.updates = make(chan []watch, 1)
		go runGateway(ctx, token, g.updates, func(channel, id, event string) {
			if ctx.Err() == nil {
				_ = h.Notify(ctx, "dcbuf#gateway", version, channel, id, event)
			}
		})
	}
	select {
	case <-g.updates:
	default:
	}
	g.updates <- watches
	return nil, nil
}

func (g *gateway) stop() {
	if g.cancel != nil {
		g.cancel()
	}
	g.cancel, g.token = nil, ""
}

type session struct {
	id        string
	resumeURL string
	seq       *int64
	watches   []watch
}

type packet struct {
	Op int
	T  string
	S  *int64
	D  json.RawMessage
}

type gatewayEvent func(channel, id, event string)

func runGateway(ctx context.Context, token string, updates <-chan []watch, emit gatewayEvent) {
	var s session
	delay := time.Second
	for ctx.Err() == nil {
		connected := time.Now()
		endpoint := "wss://gateway.discord.gg/?v=10&encoding=json"
		if s.id != "" && s.resumeURL != "" {
			endpoint = s.resumeURL
		}
		err := s.connect(ctx, endpoint, token, updates, emit)
		switch websocket.CloseStatus(err) {
		case 4004, 4010, 4011, 4012, 4013, 4014:
			emit("", "", "unavailable")
			return
		case 4007, 4009:
			s.id, s.seq = "", nil
		}
		if time.Since(connected) > time.Minute {
			delay = time.Second
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(delay + time.Duration(rand.Int64N(int64(delay)))):
		}
		delay = min(30*time.Second, delay*2)
	}
}

func (s *session) connect(parent context.Context, endpoint, token string, updates <-chan []watch, emit gatewayEvent) error {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	dial, stop := context.WithTimeout(ctx, 15*time.Second)
	c, _, err := websocket.Dial(dial, endpoint, nil)
	stop()
	if err != nil {
		return err
	}
	defer c.CloseNow()
	c.SetReadLimit(32 << 20)
	write := func(op int, data any) error {
		timeout, stop := context.WithTimeout(ctx, 10*time.Second)
		defer stop()
		return wsjson.Write(timeout, c, map[string]any{"op": op, "d": data})
	}
	var hello packet
	timeout, stop := context.WithTimeout(ctx, 15*time.Second)
	err = wsjson.Read(timeout, c, &hello)
	stop()
	var settings struct {
		Interval int `json:"heartbeat_interval"`
	}
	if err != nil {
		return err
	}
	if hello.Op != 10 || json.Unmarshal(hello.D, &settings) != nil || settings.Interval <= 0 || settings.Interval > 300000 {
		return errors.New("invalid gateway hello")
	}
	if s.id != "" && s.seq != nil {
		err = write(6, map[string]any{"token": token, "session_id": s.id, "seq": s.seq})
	} else {
		err = write(2, map[string]any{"token": token, "properties": map[string]string{
			"os": runtime.GOOS, "browser": "dcbuf.nvim", "device": "dcbuf.nvim",
		}})
	}
	if err != nil {
		return err
	}
	incoming := make(chan packet)
	failed := make(chan error, 1)
	go func() {
		for {
			var p packet
			if err := wsjson.Read(ctx, c, &p); err != nil {
				failed <- err
				return
			}
			select {
			case incoming <- p:
			case <-ctx.Done():
				return
			}
		}
	}()
	interval := time.Duration(settings.Interval) * time.Millisecond
	beat := time.NewTimer(time.Duration(rand.Int64N(int64(interval))))
	defer beat.Stop()
	ready, awaitingAck := false, false
	type subscription struct {
		Channels      map[string][][2]int `json:"channels"`
		Threads       bool                `json:"threads"`
		ThreadMembers []string            `json:"thread_member_lists"`
	}
	previous := map[string]subscription{}
	subscribe := func() error {
		next := map[string]subscription{}
		for _, w := range s.watches {
			sub, ok := next[w.Guild]
			if !ok {
				sub = subscription{map[string][][2]int{}, true, []string{}}
			}
			if w.Thread {
				sub.ThreadMembers = append(sub.ThreadMembers, w.Channel)
			} else {
				sub.Channels[w.Channel] = [][2]int{{0, 99}}
			}
			next[w.Guild] = sub
		}
		payload := map[string]subscription{}
		for guild := range previous {
			payload[guild] = subscription{map[string][][2]int{}, false, []string{}}
		}
		for guild, sub := range next {
			payload[guild] = sub
		}
		previous = next
		return write(37, map[string]any{"subscriptions": payload})
	}
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case err := <-failed:
			return err
		case watches := <-updates:
			s.watches = watches
			if ready {
				if err := subscribe(); err != nil {
					return err
				}
				emit("", "", "sync")
			}
		case <-beat.C:
			if awaitingAck {
				return errors.New("gateway heartbeat not acknowledged")
			}
			if err := write(1, s.seq); err != nil {
				return err
			}
			awaitingAck = true
			beat.Reset(interval)
		case p := <-incoming:
			if p.S != nil {
				s.seq = p.S
			}
			switch p.Op {
			case 1:
				if err := write(1, s.seq); err != nil {
					return err
				}
			case 11:
				awaitingAck = false
			case 7:
				return errors.New("gateway requested reconnect")
			case 9:
				if string(p.D) != "true" {
					s.id, s.seq = "", nil
				}
				return errors.New("invalid gateway session")
			case 0:
				switch p.T {
				case "READY", "RESUMED":
					if p.T == "READY" {
						var info struct {
							ID  string `json:"session_id"`
							URL string `json:"resume_gateway_url"`
						}
						if err := json.Unmarshal(p.D, &info); err != nil {
							return err
						}
						s.id = info.ID
						s.resumeURL = ""
						u, err := url.Parse(info.URL)
						if err == nil && u.Scheme == "wss" && u.User == nil && strings.HasSuffix(u.Hostname(), ".discord.gg") {
							u.RawQuery = "v=10&encoding=json"
							s.resumeURL = u.String()
						}
					}
					ready = true
					if err := subscribe(); err != nil {
						return err
					}
					emit("", "", "sync")
				case "MESSAGE_CREATE", "MESSAGE_UPDATE", "MESSAGE_DELETE", "MESSAGE_DELETE_BULK":
					var msg struct {
						Channel string `json:"channel_id"`
						ID      string `json:"id"`
					}
					if json.Unmarshal(p.D, &msg) == nil {
						for _, w := range s.watches {
							if w.Channel == msg.Channel {
								emit(msg.Channel, msg.ID, p.T)
								break
							}
						}
					}
				}
			}
		}
	}
}
