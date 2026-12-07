package mobile

import (
	"context"
	"errors"
	"sync"
	"time"

	"github.com/buldozerchik/taran-server/internal/config"
	"github.com/buldozerchik/taran-server/internal/logx"
	"github.com/buldozerchik/taran-server/internal/provider/custom"
	"github.com/buldozerchik/taran-server/internal/session"
	"github.com/buldozerchik/taran-server/internal/tunnel"
)

var customTURN custom.Store
var customProbe struct {
	sync.Mutex
	cancel     context.CancelFunc
	generation uint64
}

// SetCustomTURN imports ICE server descriptions from a user-opened conference.
// Secrets remain in process memory and are never written to the state directory.
func SetCustomTURN(source, iceJSON string) error { return customTURN.Set(source, iceJSON) }

// ClearCustomTURN cancels a browser probe and discards captured credentials.
func ClearCustomTURN() { CancelCustomTURNProbe(); customTURN.Clear() }

// CancelCustomTURNProbe interrupts verification when the user closes the page.
func CancelCustomTURNProbe() {
	customProbe.Lock()
	defer customProbe.Unlock()
	if customProbe.cancel != nil {
		customProbe.cancel()
	}
}

type customProbeObserver struct{ connected chan struct{} }

func (o customProbeObserver) OnPhase(phase session.Phase, streams, _ int, _ string) {
	if phase == session.PhaseConnected && streams > 0 {
		select {
		case o.connected <- struct{}{}:
		default:
		}
	}
}

// ProbeCustomTURN checks a complete Taran stream, including the configured peer,
// obfuscation and DTLS handshake. It never creates a VPN or binds the user's port.
func ProbeCustomTURN(configJSON string) error {
	return probeCustomTURN(configJSON, logx.Nop())
}

func probeCustomTURN(configJSON string, logger logx.Logger) error {
	if current.Load() != nil {
		return errors.New("custom: stop the active connection before verification")
	}
	cfg, err := config.ParseClientJSON([]byte(configJSON), "")
	if err != nil {
		return err
	}
	if cfg.Provider.Name != config.ProviderCustom {
		return errors.New("custom: wrong provider")
	}
	cfg.Tunnel = config.TunnelOpts{Mode: tunnel.ModeNone}
	cfg.Proxy.Listen = "127.0.0.1:0"
	cfg.TURN.N = 1
	cfg.Proxy.Bond = false
	cfg.Routes = false
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	customProbe.Lock()
	if customProbe.cancel != nil {
		customProbe.cancel()
	}
	customProbe.generation++
	gen := customProbe.generation
	customProbe.cancel = cancel
	customProbe.Unlock()
	defer func() {
		cancel()
		customProbe.Lock()
		defer customProbe.Unlock()
		if customProbe.generation == gen {
			customProbe.cancel = nil
		}
	}()
	observer := customProbeObserver{connected: make(chan struct{}, 1)}
	s, err := session.New(cfg, session.Deps{CustomTURN: &customTURN, Logger: logger, Observer: observer, Options: session.Options{ConnectTimeout: 20 * time.Second}})
	if err != nil {
		return err
	}
	done := make(chan struct{})
	var runErr error
	go func() { runErr = s.Run(ctx); close(done) }()
	select {
	case <-observer.connected:
		cancel()
		<-done
		return nil
	case <-done:
		if runErr == nil {
			return errors.New("custom: verification ended before a stream connected")
		}
		return runErr
	case <-ctx.Done():
		cancel()
		<-done
		return errors.New("custom: verification timed out or was cancelled")
	}
}
