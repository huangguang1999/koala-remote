package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"testing"

	"github.com/gorilla/websocket"
)

// TestMain keeps the relay tests off the network before any test runs.
// The tests talk to httptest servers on loopback; a test that reached a real
// host would depend on that host being up and could send it test traffic.
func TestMain(m *testing.M) {
	keepTestsOffline()
	os.Exit(m.Run())
}

// keepTestsOffline restricts the shared dialers to this computer:
// http.DefaultTransport (and so http.Get and http.DefaultClient) and
// websocket.DefaultDialer. Any other address fails at once, before a DNS
// lookup, and stderr says why once per address.
//
// Both proxies are cleared as well. Proxy settings come from the environment;
// with a proxy on loopback, a request for a remote host would dial the proxy,
// pass the loopback check and still reach the network.
//
// Dialers that a test builds itself (websocket.Dialer{...} or net.Dialer{...})
// are not covered; they must point at a loopback listener too.
func keepTestsOffline() {
	guard := newOfflineDialGuard(os.Stderr)

	if transport, ok := http.DefaultTransport.(*http.Transport); ok {
		transport.Proxy = nil
		transport.DialContext = guard.wrap(transport.DialContext)
	}

	websocket.DefaultDialer.Proxy = nil
	websocket.DefaultDialer.NetDialContext = guard.wrap(websocket.DefaultDialer.NetDialContext)
}

type dialContextFunc func(ctx context.Context, network, addr string) (net.Conn, error)

type offlineDialGuard struct {
	out      io.Writer
	mu       sync.Mutex
	reported map[string]bool
}

func newOfflineDialGuard(out io.Writer) *offlineDialGuard {
	return &offlineDialGuard{out: out, reported: map[string]bool{}}
}

func (g *offlineDialGuard) wrap(next dialContextFunc) dialContextFunc {
	if next == nil {
		next = (&net.Dialer{}).DialContext
	}
	return func(ctx context.Context, network, addr string) (net.Conn, error) {
		if isLoopbackDialAddress(addr) {
			return next(ctx, network, addr)
		}
		g.reportOnce(addr)
		return nil, fmt.Errorf("refused to dial %s: tests stay off the network (loopback only)", addr)
	}
}

func (g *offlineDialGuard) reportOnce(addr string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.reported[addr] {
		return
	}
	g.reported[addr] = true
	fmt.Fprintf(g.out, "relay tests: refused to dial %s; tests stay off the network, use a loopback listener such as httptest.NewServer\n", addr)
}

// isLoopbackDialAddress reports whether addr (host:port) is this computer,
// without resolving names: localhost, a name under .localhost, or a loopback
// or unspecified IP address.
func isLoopbackDialAddress(addr string) bool {
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		host = addr
	}
	host = strings.ToLower(strings.TrimSuffix(host, "."))
	if host == "localhost" || strings.HasSuffix(host, ".localhost") {
		return true
	}
	ip := net.ParseIP(strings.Trim(host, "[]"))
	return ip != nil && (ip.IsLoopback() || ip.IsUnspecified())
}

func TestIsLoopbackDialAddress(t *testing.T) {
	cases := []struct {
		addr string
		want bool
	}{
		{"127.0.0.1:8080", true},
		{"127.8.9.10:1", true},
		{"[::1]:443", true},
		{"localhost:80", true},
		{"LOCALHOST.:80", true},
		{"relay.localhost:80", true},
		{"0.0.0.0:80", true},
		{"[::]:80", true},
		{"203.0.113.1:443", false},
		{"192.0.2.10:80", false},
		{"[2001:db8::1]:443", false},
		{"example.com:443", false},
		{"localhost.example.com:443", false},
	}
	for _, tc := range cases {
		if got := isLoopbackDialAddress(tc.addr); got != tc.want {
			t.Errorf("isLoopbackDialAddress(%q) = %v, want %v", tc.addr, got, tc.want)
		}
	}
}

func TestOfflineDialGuardRefusesRemoteAddressAndReportsOnce(t *testing.T) {
	var out strings.Builder
	guard := newOfflineDialGuard(&out)
	var dialed []string
	dial := guard.wrap(func(_ context.Context, _, addr string) (net.Conn, error) {
		dialed = append(dialed, addr)
		return nil, fmt.Errorf("fake dialer: %s", addr)
	})

	for i := 0; i < 2; i++ {
		_, err := dial(context.Background(), "tcp", "203.0.113.1:443")
		if err == nil || !strings.Contains(err.Error(), "tests stay off the network") {
			t.Fatalf("dial remote address: err = %v, want a refusal that names the reason", err)
		}
	}
	if got := strings.Count(out.String(), "refused to dial 203.0.113.1:443"); got != 1 {
		t.Fatalf("refusal reported %d times, want once; output: %q", got, out.String())
	}

	_, _ = dial(context.Background(), "tcp", "127.0.0.1:9")
	if len(dialed) != 1 || dialed[0] != "127.0.0.1:9" {
		t.Fatalf("dialed = %v, want only the loopback address to reach the real dialer", dialed)
	}
}

func TestSharedDialersIgnoreProxyEnvironment(t *testing.T) {
	transport, ok := http.DefaultTransport.(*http.Transport)
	if !ok {
		t.Fatalf("http.DefaultTransport is %T, want *http.Transport", http.DefaultTransport)
	}
	if transport.Proxy != nil || transport.DialContext == nil {
		t.Fatalf("http.DefaultTransport is not guarded: Proxy set = %v, DialContext set = %v", transport.Proxy != nil, transport.DialContext != nil)
	}
	if websocket.DefaultDialer.Proxy != nil || websocket.DefaultDialer.NetDialContext == nil {
		t.Fatalf("websocket.DefaultDialer is not guarded: Proxy set = %v, NetDialContext set = %v", websocket.DefaultDialer.Proxy != nil, websocket.DefaultDialer.NetDialContext != nil)
	}
}
