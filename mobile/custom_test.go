package mobile

import (
	"encoding/json"
	"io"
	"net"
	"testing"
	"time"

	"github.com/buldozerchik/taran-server/internal/clientsdb"
	"github.com/buldozerchik/taran-server/internal/logx"
	"github.com/buldozerchik/taran-server/internal/transport/dtlsdial"
	"github.com/pion/dtls/v3"
	"github.com/pion/turn/v5"
)

// Exercise the full browser-credentials -> TURN -> Taran DTLS verification path.
func TestProbeCustomTURNReachesPeer(t *testing.T) {
	ClearCustomTURN()
	t.Cleanup(ClearCustomTURN)
	certificate, err := dtlsdial.GenerateSelfSignedCert()
	if err != nil {
		t.Fatal(err)
	}
	peer, err := dtls.ListenWithOptions("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)},
		dtls.WithCertificates(certificate), dtls.WithExtendedMasterSecret(dtls.RequireExtendedMasterSecret),
		dtls.WithCipherSuites(dtls.TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = peer.Close() })
	accepted := make(chan struct{})
	go func() {
		conn, acceptErr := peer.Accept()
		if acceptErr != nil {
			return
		}
		defer func() { _ = conn.Close() }()
		_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
		if _, _, readErr := clientsdb.AcceptClientID(conn, func(id string, mode byte) error {
			if id != "deadbeef" || mode != clientsdb.ModeUDP {
				return io.ErrUnexpectedEOF
			}
			return nil
		}); readErr == nil {
			close(accepted)
		}
		_, _ = io.Copy(io.Discard, conn)
	}()
	pc, err := (&net.ListenConfig{}).ListenPacket(t.Context(), "udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	relay, err := turn.NewServer(turn.ServerConfig{
		Realm: "custom-test",
		AuthHandler: func(attr *turn.RequestAttributes) (string, []byte, bool) {
			return attr.Username, turn.GenerateAuthKey(attr.Username, attr.Realm, "secret"), true
		},
		PacketConnConfigs: []turn.PacketConnConfig{{PacketConn: pc, RelayAddressGenerator: &turn.RelayAddressGeneratorStatic{RelayAddress: net.IPv4(127, 0, 0, 1), Address: "127.0.0.1"}}},
	})
	if err != nil {
		_ = pc.Close()
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = relay.Close() })
	const source = "https://conference.example/room"
	ice, err := json.Marshal([]map[string]any{{"urls": []string{"turn:" + pc.LocalAddr().String() + "?transport=udp"}, "username": "guest", "credential": "secret"}})
	if err != nil {
		t.Fatal(err)
	}
	if err = SetCustomTURN(source, string(ice)); err != nil {
		t.Fatal(err)
	}
	cfg := `{"provider":"custom","peer":"` + peer.Addr().String() + `","clientId":"deadbeef","vk":{"links":["` + source + `"]},"turn":{"transport":"udp","n":1}}`
	if err = probeCustomTURN(cfg, logx.Nop()); err != nil {
		t.Fatal(err)
	}
	select {
	case <-accepted:
	case <-time.After(time.Second):
		t.Fatal("verification succeeded without peer receiving Taran identification")
	}
	if current.Load() != nil {
		t.Fatal("probe leaked into the active mobile session")
	}
}

func TestCustomProbeRejectsOtherProvider(t *testing.T) {
	if ProbeCustomTURN(`{"provider":"direct","peer":"127.0.0.1:53530"}`) == nil {
		t.Fatal("accepted non-custom probe")
	}
}

func TestCustomProbeCancellationReleasesResources(t *testing.T) {
	ClearCustomTURN()
	t.Cleanup(ClearCustomTURN)
	pc, err := (&net.ListenConfig{}).ListenPacket(t.Context(), "udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = pc.Close() }()
	const source = "https://conference.example/cancel"
	payload := `[{"urls":["turn:` + pc.LocalAddr().String() + `?transport=udp"],"username":"u","credential":"p"}]`
	if err = SetCustomTURN(source, payload); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		done <- ProbeCustomTURN(`{"provider":"custom","peer":"127.0.0.1:53530","vk":{"links":["` + source + `"]},"turn":{"transport":"udp"}}`)
	}()
	deadline := time.Now().Add(2 * time.Second)
	for {
		customProbe.Lock()
		registered := customProbe.cancel != nil
		customProbe.Unlock()
		if registered {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("probe did not register cancellation")
		}
		time.Sleep(time.Millisecond)
	}
	CancelCustomTURNProbe()
	select {
	case err = <-done:
		if err == nil {
			t.Fatal("cancelled probe reported success")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("cancelled probe leaked")
	}
	customProbe.Lock()
	registered := customProbe.cancel != nil
	customProbe.Unlock()
	if registered {
		t.Fatal("completed probe retained a cancel callback")
	}
}
