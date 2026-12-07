package custom

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/buldozerchik/taran-server/internal/provider"
)

const source = "https://conference.example/join/room?token=private"
const ice = `[{"urls":["stun:ignored.example","turn:relay.example:3478?transport=udp","turn:relay.example:3478?transport=tcp","turns:secure.example:443?transport=tcp"],"username":"guest","credential":"secret"}]`

func TestTransportAndSourceIsolation(t *testing.T) {
	var store Store
	if err := store.Set(source, ice); err != nil {
		t.Fatal(err)
	}
	for _, udp := range []bool{true, false} {
		p, err := New(&store, source, udp)
		if err != nil {
			t.Fatal(err)
		}
		c, err := p.GetCredentials(context.Background(), 0)
		if err != nil {
			t.Fatal(err)
		}
		want := 2
		if udp {
			want = 1
		}
		if c.User != "guest" || c.Pass != "secret" || len(c.ServerAddrs) != want {
			t.Fatalf("unexpected credentials for UDP=%v", udp)
		}
		if !udp && c.ServerAddrs[1] != "turns:secure.example:443" {
			t.Fatal("TLS endpoint lost")
		}
	}
	p, _ := New(&store, "https://other.example/room", false)
	if _, err := p.GetCredentials(context.Background(), 0); !errors.Is(err, provider.ErrFatalNoStreams) {
		t.Fatal("credentials crossed source boundary")
	}
}

func TestRefreshExpiryAndCancellation(t *testing.T) {
	var store Store
	_ = store.Set(source, ice)
	p, _ := New(&store, source, false)
	p.DropCredentials(0)
	if _, err := p.GetCredentials(context.Background(), 0); err == nil {
		t.Fatal("invalid credentials reused")
	}
	if err := store.Set(source, ice); err != nil {
		t.Fatal(err)
	}
	store.received = time.Now().Add(-31 * time.Minute)
	if _, err := p.GetCredentials(context.Background(), 0); err == nil {
		t.Fatal("expired snapshot reused")
	}
	_ = store.Set(source, ice)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := p.GetCredentials(ctx, 0); !errors.Is(err, context.Canceled) {
		t.Fatal("cancellation ignored")
	}
	store.Clear()
	if _, err := p.GetCredentials(context.Background(), 0); err == nil {
		t.Fatal("cleared snapshot reused")
	}
}

func TestEndpointValidation(t *testing.T) {
	for _, raw := range []string{"https://relay.example", "turn:host:0", "turn:host:70000", "turns:host?transport=udp", "turn:host?transport=quic", "turn://user:pass@host", "turn:host/path", "turn://host/path", "turn:host:bad"} {
		if _, _, err := endpoint(raw); err == nil {
			t.Errorf("accepted %s", raw)
		}
	}
	for _, raw := range []string{"turn:host", "turn:[2001:db8::1]:3478", "turns:host"} {
		if _, _, err := endpoint(raw); err != nil {
			t.Errorf("rejected %s: %v", raw, err)
		}
	}
	var s Store
	for _, raw := range []string{`[]`, `{}`, `[{"urls":["stun:host"],"username":"u","credential":"p"}]`} {
		if s.Set(source, raw) == nil {
			t.Fatal("accepted unusable snapshot")
		}
	}
	if s.Set("http://conference.example", ice) == nil {
		t.Fatal("accepted HTTP source")
	}
}

func TestCredentialGroupsStayPaired(t *testing.T) {
	var store Store
	const payload = `[{"urls":["turn:one.example?transport=tcp"],"username":"one","credential":"first"},{"urls":["turn:two.example?transport=tcp"],"username":"two","credential":"second"}]`
	if err := store.Set(source, payload); err != nil {
		t.Fatal(err)
	}
	p, _ := New(&store, source, false)
	for i, want := range []string{"one", "two"} {
		cred, err := p.GetCredentials(context.Background(), i+1)
		if err != nil || cred.User != want || cred.ServerAddrs[0] != want+".example:3478" {
			t.Fatalf("credential group mismatch: stream=%d error=%v", i+1, err)
		}
	}
}
