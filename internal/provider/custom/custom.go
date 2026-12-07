// Package custom supplies temporary TURN credentials captured by the host browser.
package custom

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/buldozerchik/taran-server/internal/provider"
	"github.com/pion/stun/v4"
)

const maxPayload = 64 << 10

// Store holds credentials in memory only, scoped to the exact conference URL.
type Store struct {
	mu       sync.Mutex
	source   string
	servers  []iceServer
	received time.Time
	invalid  bool
}

type iceServer struct {
	URLs       []string `json:"urls"`
	Username   string   `json:"username"`
	Credential string   `json:"credential"`
}

// ValidSource accepts HTTPS conference pages without embedded HTTP credentials.
func ValidSource(source string) bool {
	u, err := url.Parse(source)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || len(source) > 8192 {
		return false
	}
	if u.Port() == "" {
		return true
	}
	port, err := strconv.Atoi(u.Port())
	return err == nil && port > 0 && port <= 65535
}

// Set replaces the browser snapshot. It never persists or logs credentials.
func (s *Store) Set(source, payload string) error {
	if !ValidSource(source) || len(payload) > maxPayload {
		return errors.New("custom: invalid conference URL or oversized ICE configuration")
	}
	var servers []iceServer
	if err := json.Unmarshal([]byte(payload), &servers); err != nil || len(servers) == 0 || len(servers) > 32 {
		return errors.New("custom: invalid ICE configuration")
	}
	usable := make([]iceServer, 0, len(servers))
	for _, server := range servers {
		if !server.valid() {
			continue
		}
		var urls []string
		for _, raw := range server.URLs {
			if _, _, err := endpoint(raw); err == nil {
				urls = append(urls, raw)
			}
		}
		if len(urls) > 0 {
			server.URLs = urls
			usable = append(usable, server)
		}
	}
	if len(usable) == 0 {
		return errors.New("custom: page did not provide usable TURN credentials")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.source, s.servers, s.received, s.invalid = source, usable, time.Now(), false
	return nil
}

func (s iceServer) valid() bool {
	return s.Username != "" && s.Credential != "" && len(s.Username) <= 4096 && len(s.Credential) <= 4096 && len(s.URLs) <= 32
}

// Clear discards all captured credentials.
func (s *Store) Clear() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.source = ""
	s.servers = nil
	s.invalid = true
}

func endpoint(raw string) (string, bool, error) {
	u, err := url.Parse(raw)
	if err != nil || (u.Scheme != "turn" && u.Scheme != "turns") || u.User != nil || u.Fragment != "" || u.Path != "" {
		return "", false, errors.New("invalid TURN URL")
	}
	address := u.Opaque
	if address == "" {
		address = u.Host
	}
	if address == "" || strings.ContainsAny(address, "/@# \r\n\t") {
		return "", false, errors.New("invalid TURN address")
	}
	address, err = endpointAddress(address, u.Scheme == "turns")
	if err != nil {
		return "", false, err
	}
	udp, err := endpointUDP(u)
	if err != nil {
		return "", false, err
	}
	if u.Scheme == "turns" {
		address = "turns:" + address
	}
	return address, udp, nil
}

func endpointAddress(address string, secure bool) (string, error) {
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		host = strings.Trim(address, "[]")
		if strings.Contains(host, ":") && net.ParseIP(host) == nil {
			return "", errors.New("invalid TURN address")
		}
		port = "3478"
		if secure {
			port = "5349"
		}
	}
	n, err := strconv.Atoi(port)
	if host == "" || err != nil || n < 1 || n > 65535 {
		return "", errors.New("invalid TURN port")
	}
	return net.JoinHostPort(host, port), nil
}

func endpointUDP(u *url.URL) (bool, error) {
	transport := u.Query().Get("transport")
	if transport != "" && transport != "udp" && transport != "tcp" {
		return false, errors.New("unsupported TURN transport")
	}
	udp := transport != "tcp" && u.Scheme != "turns"
	if u.Scheme == "turns" && transport == "udp" {
		return false, errors.New("TURN over DTLS is unsupported")
	}
	return udp, nil
}

// Provider reads the latest browser snapshot for a conference and transport.
type Provider struct {
	store  *Store
	source string
	udp    bool
}

func New(store *Store, source string, udp bool) (*Provider, error) {
	if store == nil || !ValidSource(source) {
		return nil, errors.New("custom: open the conference in the Android app first")
	}
	return &Provider{store: store, source: source, udp: udp}, nil
}

func (p *Provider) GetCredentials(ctx context.Context, streamID int) (provider.Credentials, error) {
	if err := ctx.Err(); err != nil {
		return provider.Credentials{}, err
	}
	s := p.store
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.source != p.source || s.invalid || time.Since(s.received) > 30*time.Minute {
		return provider.Credentials{}, fmt.Errorf("%w: custom: reopen the conference to refresh TURN access", provider.ErrFatalNoStreams)
	}
	var groups []provider.Credentials
	for _, server := range s.servers {
		cred := provider.Credentials{User: server.Username, Pass: server.Credential}
		for _, raw := range server.URLs {
			addr, udp, err := endpoint(raw)
			if err == nil && udp == p.udp {
				cred.ServerAddrs = append(cred.ServerAddrs, addr)
			}
		}
		if len(cred.ServerAddrs) > 0 {
			groups = append(groups, cred)
		}
	}
	if len(groups) == 0 {
		return provider.Credentials{}, fmt.Errorf("%w: custom: no TURN endpoints for the selected UDP/TCP transport", provider.ErrFatalNoStreams)
	}
	index := streamID
	if index > 0 {
		index--
	}
	return groups[int(uint(index)%uint(len(groups)))], nil
}

func (*Provider) Name() string            { return "custom" }
func (*Provider) BackoffUntilUnix() int64 { return 0 }
func (*Provider) ResetErrors(int)         {}
func (*Provider) IsAuthError(err error) bool {
	var turnErr *stun.TurnError
	return errors.As(err, &turnErr) && (turnErr.ErrorCodeAttr.Code == stun.CodeUnauthorized || turnErr.ErrorCodeAttr.Code == stun.CodeWrongCredentials)
}
func (p *Provider) HandleAuthError(id int) bool { p.DropCredentials(id); return true }
func (p *Provider) DropCredentials(int) {
	p.store.mu.Lock()
	defer p.store.mu.Unlock()
	if p.store.source == p.source {
		p.store.invalid = true
	}
}
