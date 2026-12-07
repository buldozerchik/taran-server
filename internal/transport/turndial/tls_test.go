package turndial

import (
	"context"
	"crypto/tls"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestTURNOverTLSVerifiesCertificates(t *testing.T) {
	server := httptest.NewTLSServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	defer server.Close()
	addr, err := net.ResolveUDPAddr("udp", server.Listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	conn, closeConn, err := dialTransport(ctx, Config{TLS: true, ServerName: "127.0.0.1"}, addr)
	if err == nil {
		if closeConn != nil {
			_ = closeConn()
		}
		t.Fatalf("accepted an untrusted TLS certificate: %v", conn)
	}
	var verification *tls.CertificateVerificationError
	if !errors.As(err, &verification) {
		t.Fatalf("expected certificate verification failure, got %v", err)
	}
}
