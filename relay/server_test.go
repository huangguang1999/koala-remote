package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

type safeBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *safeBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *safeBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

type testRelayEnv struct {
	cfg        Config
	tokens     *TokenStore
	logBuf     *safeBuffer
	logger     *Logger
	relay      *Server
	httpServer *httptest.Server
	cancel     context.CancelFunc
	// socketBufferBytes, when positive, is applied as SO_RCVBUF and SO_SNDBUF
	// to the relay listener (inherited by accepted sockets) and to every
	// client socket dialed through dialWS.
	socketBufferBytes int
}

// smallSocketBufferBytes is the socket buffer size used by the backpressure
// tests. It is set before listen and connect, not on an established socket:
// Linux otherwise autotunes loopback buffers to several MiB, and shrinking an
// established socket on Linux leaves the sender retransmitting into a closed
// window with exponential backoff, which can stall a single write past the
// relay's write timeout.
const smallSocketBufferBytes = 16 * 1024

func newTestRelayEnv(t *testing.T, cfg Config, tokenFile string) *testRelayEnv {
	t.Helper()
	return newTestRelayEnvWithSocketBuffers(t, cfg, tokenFile, 0)
}

// newSmallBufferTestRelayEnv is newTestRelayEnv with small socket buffers on
// the relay and on test clients, so TCP backpressure appears after a few
// hundred KiB on every platform.
func newSmallBufferTestRelayEnv(t *testing.T, cfg Config, tokenFile string) *testRelayEnv {
	t.Helper()
	return newTestRelayEnvWithSocketBuffers(t, cfg, tokenFile, smallSocketBufferBytes)
}

func newTestRelayEnvWithSocketBuffers(t *testing.T, cfg Config, tokenFile string, socketBufferBytes int) *testRelayEnv {
	t.Helper()

	cfg.TokenFile = tokenFile
	tokens, _, err := NewTokenStore(tokenFile)
	if err != nil {
		t.Fatalf("NewTokenStore failed: %v", err)
	}

	logBuf := &safeBuffer{}
	logger := NewLogger(logBuf)
	if !tokens.Enabled() {
		logger.LogSystem("warn", "auth_disabled", "WARNING: --token-file is not configured")
	}

	relay := NewServer(cfg, tokens, logger)
	ctx, cancel := context.WithCancel(context.Background())
	relay.StartStatsLoop(ctx)

	var httpServer *httptest.Server
	if socketBufferBytes > 0 {
		listenConfig := net.ListenConfig{Control: socketBufferControl(socketBufferBytes)}
		listener, err := listenConfig.Listen(context.Background(), "tcp", "127.0.0.1:0")
		if err != nil {
			cancel()
			t.Fatalf("listen with small socket buffers: %v", err)
		}
		httpServer = httptest.NewUnstartedServer(relay)
		_ = httpServer.Listener.Close()
		httpServer.Listener = listener
		httpServer.Start()
	} else {
		httpServer = httptest.NewServer(relay)
	}

	env := &testRelayEnv{
		cfg:               cfg,
		tokens:            tokens,
		logBuf:            logBuf,
		logger:            logger,
		relay:             relay,
		httpServer:        httpServer,
		cancel:            cancel,
		socketBufferBytes: socketBufferBytes,
	}
	t.Cleanup(func() {
		env.close(t)
	})
	return env
}

func (e *testRelayEnv) close(t *testing.T) {
	t.Helper()
	e.cancel()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = e.relay.Shutdown(shutdownCtx)
	e.httpServer.Close()
}

func (e *testRelayEnv) wsURL(role string, roomID string) string {
	wsBase := "ws" + strings.TrimPrefix(e.httpServer.URL, "http")
	prefix := normalizePathPrefix(e.cfg.PathPrefix)
	return fmt.Sprintf("%s%s/v1/%s?room=%s", wsBase, prefix, role, roomID)
}

func (e *testRelayEnv) dialWS(t *testing.T, role string, roomID string, token string) (*websocket.Conn, *http.Response, error) {
	t.Helper()
	headers := http.Header{}
	if token != "" {
		headers.Set("Authorization", "Bearer "+token)
	}
	dialer := websocket.Dialer{
		HandshakeTimeout: 5 * time.Second,
	}
	if e.socketBufferBytes > 0 {
		netDialer := &net.Dialer{Control: socketBufferControl(e.socketBufferBytes)}
		dialer.NetDialContext = netDialer.DialContext
	}
	return dialer.Dial(e.wsURL(role, roomID), headers)
}

func makeRoomID(index int) string {
	raw := make([]byte, 32)
	raw[0] = byte(index >> 8)
	raw[1] = byte(index)
	for i := 2; i < len(raw); i++ {
		raw[i] = byte((index*31 + i*17) & 0xff)
	}
	return hex.EncodeToString(raw)
}

func writeTempTokenFile(t *testing.T, content string) string {
	t.Helper()
	dir := t.TempDir()
	path := filepath.Join(dir, "tokens.txt")
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatalf("write temp token file: %v", err)
	}
	return path
}

// waitForCondition polls cond until it returns true or timeout elapses.
func waitForCondition(t *testing.T, timeout time.Duration, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out after %v waiting for %s", timeout, what)
		}
		time.Sleep(2 * time.Millisecond)
	}
}

// waitForRoomState waits until roomID holds exactly wantStandby standby Macs
// (plus wantWaitingPhones waiting phones and wantActivePairs active pairs).
func (e *testRelayEnv) waitForRoom(t *testing.T, roomID string, wantStandby, wantWaitingPhones, wantActivePairs int) {
	t.Helper()
	waitForCondition(t, 2*time.Second, "room state", func() bool {
		e.relay.mu.Lock()
		defer e.relay.mu.Unlock()
		room := e.relay.rooms[roomID]
		if room == nil {
			return wantStandby == 0 && wantWaitingPhones == 0 && wantActivePairs == 0
		}
		return len(room.standbyMacs) == wantStandby && len(room.waitingPhones) == wantWaitingPhones && room.activePairs == wantActivePairs
	})
}

// waitForStandbyCount waits until roomID has at least n standby Macs.
func (e *testRelayEnv) waitForStandbyCount(t *testing.T, roomID string, n int) {
	t.Helper()
	waitForCondition(t, 2*time.Second, "standby Mac registered", func() bool {
		e.relay.mu.Lock()
		defer e.relay.mu.Unlock()
		room := e.relay.rooms[roomID]
		return room != nil && len(room.standbyMacs) >= n
	})
}

// waitForWaitingPhone waits until roomID has at least one phone waiting for a Mac.
func (e *testRelayEnv) waitForWaitingPhone(t *testing.T, roomID string) {
	t.Helper()
	waitForCondition(t, 2*time.Second, "phone waiting for standby Mac", func() bool {
		e.relay.mu.Lock()
		defer e.relay.mu.Unlock()
		room := e.relay.rooms[roomID]
		return room != nil && len(room.waitingPhones) >= 1
	})
}

// waitForBufferedBytes waits until the relay holds more than n buffered bytes.
func (e *testRelayEnv) waitForBufferedBytes(t *testing.T, n int64) {
	t.Helper()
	waitForCondition(t, 2*time.Second, "buffered bytes", func() bool {
		return e.relay.TotalBufferedBytes() > n
	})
}

// waitForLogLine waits until the relay log buffer contains a stats entry with a
// paired count >= minPairs and a total byte count >= minBytes.
func (e *testRelayEnv) waitForStatsLog(t *testing.T, minPairs, minBytes int64) {
	t.Helper()
	waitForCondition(t, 2*time.Second, "stats log entry", func() bool {
		var pairs, total int64
		for _, line := range strings.Split(strings.TrimSpace(e.logBuf.String()), "\n") {
			if line == "" {
				continue
			}
			var entry StatsLogEntry
			if err := json.Unmarshal([]byte(line), &entry); err == nil && entry.Type == "stats" {
				pairs += entry.PairedCount
				total += entry.TotalBytes
			}
		}
		return pairs >= minPairs && total >= minBytes
	})
}

func readPairedNotification(t *testing.T, conn *websocket.Conn) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	defer func() { _ = conn.SetReadDeadline(time.Time{}) }()

	msgType, data, err := conn.ReadMessage()
	if err != nil {
		t.Fatalf("expected paired notification, got error: %v", err)
	}
	if msgType != websocket.TextMessage {
		t.Fatalf("expected TextMessage (%d), got %d", websocket.TextMessage, msgType)
	}
	var parsed struct {
		Type string `json:"type"`
		V    int    `json:"v"`
	}
	if err := json.Unmarshal(data, &parsed); err != nil {
		t.Fatalf("unmarshal paired JSON %q: %v", string(data), err)
	}
	if parsed.Type != "paired" || parsed.V != 1 {
		t.Fatalf("unexpected paired control payload: %s", string(data))
	}
}

func expectCloseCode(t *testing.T, conn *websocket.Conn, wantCode int, maxWait time.Duration) {
	t.Helper()
	_ = conn.SetReadDeadline(time.Now().Add(maxWait))
	for {
		_, _, err := conn.ReadMessage()
		if err == nil {
			continue
		}
		var closeErr *websocket.CloseError
		if !errors.As(err, &closeErr) {
			t.Fatalf("expected websocket.CloseError with code %d, got %T: %v", wantCode, err, err)
		}
		if closeErr.Code != wantCode {
			t.Fatalf("expected close code %d, got %d (%v)", wantCode, closeErr.Code, closeErr)
		}
		return
	}
}

func TestHealthzNoAuthRequired(t *testing.T) {
	tokenFile := writeTempTokenFile(t, "secret-token-for-healthz-test\n")
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	cfg.PathPrefix = "custom-relay/"
	env := newTestRelayEnv(t, cfg, tokenFile)

	resp, err := http.Get(env.httpServer.URL + "/custom-relay/healthz")
	if err != nil {
		t.Fatalf("GET healthz failed: %v", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected status 200, got %d", resp.StatusCode)
	}
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatalf("read healthz body: %v", err)
	}
	if string(body) != "ok" {
		t.Fatalf("expected body %q, got %q", "ok", string(body))
	}

	notFoundResp, err := http.Get(env.httpServer.URL + "/koala-relay/healthz")
	if err != nil {
		t.Fatalf("GET wrong prefix healthz: %v", err)
	}
	defer notFoundResp.Body.Close()
	if notFoundResp.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 on unconfigured prefix, got %d", notFoundResp.StatusCode)
	}
}

func TestAuthenticationMissingOrInvalidReturns401(t *testing.T) {
	const validToken = "valid-relay-token-001"
	tokenFile := writeTempTokenFile(t, "# production tokens\n\n"+validToken+"\n")

	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	env := newTestRelayEnv(t, cfg, tokenFile)
	roomID := makeRoomID(1)

	invalidCases := []struct {
		name   string
		role   string
		header string
	}{
		{name: "mac_missing_header", role: RoleMac, header: ""},
		{name: "phone_missing_header", role: RolePhone, header: ""},
		{name: "wrong_scheme", role: RoleMac, header: "Basic dmFsaWQ="},
		{name: "empty_bearer", role: RoleMac, header: "Bearer   "},
		{name: "wrong_token", role: RolePhone, header: "Bearer wrong-relay-token"},
	}

	for _, tc := range invalidCases {
		t.Run(tc.name, func(t *testing.T) {
			headers := http.Header{}
			if tc.header != "" {
				headers.Set("Authorization", tc.header)
			}
			conn, resp, err := websocket.DefaultDialer.Dial(env.wsURL(tc.role, roomID), headers)
			if err == nil {
				_ = conn.Close()
				t.Fatalf("expected handshake failure with 401, but dial succeeded")
			}
			if resp == nil {
				t.Fatalf("expected HTTP response on handshake rejection, got nil (err=%v)", err)
			}
			_ = resp.Body.Close()
			if resp.StatusCode != http.StatusUnauthorized {
				t.Fatalf("expected status 401, got %d", resp.StatusCode)
			}
		})
	}

	// Valid token succeeds.
	macConn, resp, err := env.dialWS(t, RoleMac, roomID, validToken)
	if err != nil {
		t.Fatalf("expected valid token dial to succeed, got err=%v", err)
	}
	if resp != nil {
		_ = resp.Body.Close()
	}
	_ = macConn.Close()

	// Open mode (no --token-file) emits warning and allows connection without token.
	openEnv := newTestRelayEnv(t, cfg, "")
	if !strings.Contains(openEnv.logBuf.String(), `"auth_disabled"`) {
		t.Fatalf("expected startup warning when token file is omitted, logs: %s", openEnv.logBuf.String())
	}
	openConn, openResp, err := openEnv.dialWS(t, RoleMac, roomID, "")
	if err != nil {
		t.Fatalf("expected unauthenticated dial to succeed when token-file is empty: %v", err)
	}
	if openResp != nil {
		_ = openResp.Body.Close()
	}
	_ = openConn.Close()
}

func TestInvalidRoomFormatReturns400(t *testing.T) {
	const token = "room-check-token"
	tokenFile := writeTempTokenFile(t, token+"\n")
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	env := newTestRelayEnv(t, cfg, tokenFile)

	badQueries := []struct {
		name  string
		query string
	}{
		{name: "missing_room", query: ""},
		{name: "empty_room", query: "?room="},
		{name: "short_63_chars", query: "?room=" + strings.Repeat("a", 63)},
		{name: "long_65_chars", query: "?room=" + strings.Repeat("a", 65)},
		{name: "uppercase_hex", query: "?room=" + strings.Repeat("a", 63) + "F"},
		{name: "non_hex_char", query: "?room=" + strings.Repeat("0", 63) + "g"},
		{name: "duplicate_room_param", query: "?room=" + makeRoomID(1) + "&room=" + makeRoomID(2)},
	}

	wsBase := "ws" + strings.TrimPrefix(env.httpServer.URL, "http")
	for _, tc := range badQueries {
		t.Run(tc.name, func(t *testing.T) {
			headers := http.Header{"Authorization": []string{"Bearer " + token}}
			targetURL := wsBase + "/koala-relay/v1/mac" + tc.query
			conn, resp, err := websocket.DefaultDialer.Dial(targetURL, headers)
			if err == nil {
				_ = conn.Close()
				t.Fatalf("expected HTTP 400 for %s, but dial succeeded", tc.query)
			}
			if resp == nil {
				t.Fatalf("expected HTTP response, got nil: %v", err)
			}
			_ = resp.Body.Close()
			if resp.StatusCode != http.StatusBadRequest {
				t.Fatalf("expected status 400, got %d", resp.StatusCode)
			}
		})
	}
}

func TestPairAndBidirectionalForward5MBRandomData(t *testing.T) {
	const (
		token      = "super-secret-token-never-log-me"
		totalBytes = 5 * 1024 * 1024 // 5 MiB per direction
	)
	tokenFile := writeTempTokenFile(t, token+"\n")
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	env := newTestRelayEnv(t, cfg, tokenFile)

	roomID := makeRoomID(42)

	macConn, _, err := env.dialWS(t, RoleMac, roomID, token)
	if err != nil {
		t.Fatalf("dial mac: %v", err)
	}
	defer macConn.Close()

	phoneConn, _, err := env.dialWS(t, RolePhone, roomID, token)
	if err != nil {
		t.Fatalf("dial phone: %v", err)
	}
	defer phoneConn.Close()

	readPairedNotification(t, macConn)
	readPairedNotification(t, phoneConn)

	macToPhoneExpected := make([]byte, totalBytes)
	phoneToMacExpected := make([]byte, totalBytes)
	if _, err := rand.Read(macToPhoneExpected); err != nil {
		t.Fatalf("rand.Read macToPhone: %v", err)
	}
	if _, err := rand.Read(phoneToMacExpected); err != nil {
		t.Fatalf("rand.Read phoneToMac: %v", err)
	}

	// Text control messages sent by either peer after pairing must NOT be forwarded.
	if err := macConn.WriteMessage(websocket.TextMessage, []byte(`{"type":"noop_secret_text"}`)); err != nil {
		t.Fatalf("mac write text: %v", err)
	}
	if err := phoneConn.WriteMessage(websocket.TextMessage, []byte(`{"type":"noop_phone_text"}`)); err != nil {
		t.Fatalf("phone write text: %v", err)
	}

	chunkPattern := []int{0, 1024, 16384, 65536, 131072, 262144, 49152}

	sendStream := func(conn *websocket.Conn, data []byte) error {
		offset := 0
		step := 0
		// Also test an empty 0-byte binary frame at start.
		if err := conn.WriteMessage(websocket.BinaryMessage, []byte{}); err != nil {
			return err
		}
		for offset < len(data) {
			size := chunkPattern[step%len(chunkPattern)]
			step++
			if size == 0 {
				size = 32768
			}
			if offset+size > len(data) {
				size = len(data) - offset
			}
			if err := conn.WriteMessage(websocket.BinaryMessage, data[offset:offset+size]); err != nil {
				return err
			}
			offset += size
		}
		return nil
	}

	recvStream := func(conn *websocket.Conn, expectedLen int) ([]byte, error) {
		received := make([]byte, 0, expectedLen)
		_ = conn.SetReadDeadline(time.Now().Add(20 * time.Second))
		for len(received) < expectedLen {
			msgType, chunk, err := conn.ReadMessage()
			if err != nil {
				return nil, err
			}
			if msgType != websocket.BinaryMessage {
				return nil, fmt.Errorf("unexpected non-binary message forwarded: type=%d", msgType)
			}
			received = append(received, chunk...)
		}
		return received, nil
	}

	errCh := make(chan error, 4)
	var phoneReceived, macReceived []byte
	var wg sync.WaitGroup
	wg.Add(4)

	go func() {
		defer wg.Done()
		if err := sendStream(macConn, macToPhoneExpected); err != nil {
			errCh <- fmt.Errorf("mac send: %w", err)
		}
	}()
	go func() {
		defer wg.Done()
		if err := sendStream(phoneConn, phoneToMacExpected); err != nil {
			errCh <- fmt.Errorf("phone send: %w", err)
		}
	}()
	go func() {
		defer wg.Done()
		var recvErr error
		phoneReceived, recvErr = recvStream(phoneConn, totalBytes)
		if recvErr != nil {
			errCh <- fmt.Errorf("phone recv: %w", recvErr)
		}
	}()
	go func() {
		defer wg.Done()
		var recvErr error
		macReceived, recvErr = recvStream(macConn, totalBytes)
		if recvErr != nil {
			errCh <- fmt.Errorf("mac recv: %w", recvErr)
		}
	}()

	wg.Wait()
	close(errCh)
	for streamErr := range errCh {
		t.Fatalf("5MB bidirectional transfer failed: %v", streamErr)
	}

	if !bytes.Equal(phoneReceived, macToPhoneExpected) {
		t.Fatalf("mac->phone 5MB payload mismatch (got %d bytes)", len(phoneReceived))
	}
	if !bytes.Equal(macReceived, phoneToMacExpected) {
		t.Fatalf("phone->mac 5MB payload mismatch (got %d bytes)", len(macReceived))
	}

	_ = macConn.WriteControl(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""), time.Now().Add(time.Second))
	env.close(t)

	// Verify structured JSON logs: valid JSON per line, 8-char room prefix, accurate byte totals, no token leaks.
	rawLogs := env.logBuf.String()
	if strings.Contains(rawLogs, token) {
		t.Fatalf("SECURITY VIOLATION: token leaked in logs: %s", rawLogs)
	}
	if strings.Contains(rawLogs, roomID) {
		t.Fatalf("PRIVACY VIOLATION: full 64-char roomID leaked in logs: %s", rawLogs)
	}
	if strings.Contains(rawLogs, "noop_secret_text") {
		t.Fatalf("PRIVACY VIOLATION: control message text leaked in logs: %s", rawLogs)
	}

	lines := strings.Split(strings.TrimSpace(rawLogs), "\n")
	var connLogs []ConnectionLogEntry
	for _, line := range lines {
		var generic map[string]any
		if err := json.Unmarshal([]byte(line), &generic); err != nil {
			t.Fatalf("invalid JSON log line %q: %v", line, err)
		}
		if generic["type"] == "connection" {
			var entry ConnectionLogEntry
			if err := json.Unmarshal([]byte(line), &entry); err != nil {
				t.Fatalf("unmarshal ConnectionLogEntry: %v", err)
			}
			connLogs = append(connLogs, entry)
		}
	}
	if len(connLogs) != 2 {
		t.Fatalf("expected 2 connection log lines, got %d: %s", len(connLogs), rawLogs)
	}
	for _, entry := range connLogs {
		if entry.Room != roomID[:8] {
			t.Fatalf("expected room prefix %q, got %q", roomID[:8], entry.Room)
		}
		if entry.BytesIn != totalBytes || entry.BytesOut != totalBytes {
			t.Fatalf("role %s byte count mismatch: in=%d out=%d want=%d", entry.Role, entry.BytesIn, entry.BytesOut, totalBytes)
		}
	}
}

func TestPhoneWithoutStandbyMacTimesOutWith4404(t *testing.T) {
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	cfg.PairTimeout = 140 * time.Millisecond
	env := newTestRelayEnv(t, cfg, "")

	roomTimeout := makeRoomID(100)
	phoneConn, _, err := env.dialWS(t, RolePhone, roomTimeout, "")
	if err != nil {
		t.Fatalf("dial phone: %v", err)
	}
	defer phoneConn.Close()

	started := time.Now()
	expectCloseCode(t, phoneConn, CloseCodeMacOffline, 2*time.Second)
	elapsed := time.Since(started)
	if elapsed < 100*time.Millisecond {
		t.Fatalf("phone closed too early (%v < pair-timeout %v)", elapsed, cfg.PairTimeout)
	}

	// Verify late-arriving Mac within pair-timeout pairs cleanly instead of 4404.
	roomLateMac := makeRoomID(101)
	waitingPhone, _, err := env.dialWS(t, RolePhone, roomLateMac, "")
	if err != nil {
		t.Fatalf("dial waiting phone: %v", err)
	}
	defer waitingPhone.Close()
	env.waitForWaitingPhone(t, roomLateMac)

	lateMac, _, err := env.dialWS(t, RoleMac, roomLateMac, "")
	if err != nil {
		t.Fatalf("dial late mac: %v", err)
	}
	defer lateMac.Close()

	readPairedNotification(t, waitingPhone)
	readPairedNotification(t, lateMac)
}

func TestStandbyAndActivePairLimitsCloseWith4429(t *testing.T) {
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	cfg.PairTimeout = 2 * time.Second
	env := newTestRelayEnv(t, cfg, "")

	t.Run("standby_limit_2_evicts_oldest_with_4429", func(t *testing.T) {
		roomID := makeRoomID(201)
		mac1, _, err := env.dialWS(t, RoleMac, roomID, "")
		if err != nil {
			t.Fatalf("dial mac1: %v", err)
		}
		defer mac1.Close()
		env.waitForStandbyCount(t, roomID, 1)

		mac2, _, err := env.dialWS(t, RoleMac, roomID, "")
		if err != nil {
			t.Fatalf("dial mac2: %v", err)
		}
		defer mac2.Close()
		env.waitForStandbyCount(t, roomID, 2)

		mac3, _, err := env.dialWS(t, RoleMac, roomID, "")
		if err != nil {
			t.Fatalf("dial mac3: %v", err)
		}
		defer mac3.Close()

		// Oldest standby (mac1) is evicted with 4429; mac2 and mac3 remain active in standby.
		expectCloseCode(t, mac1, CloseCodeRoomLimitReached, 2*time.Second)
	})

	t.Run("active_pair_limit_2", func(t *testing.T) {
		roomID := makeRoomID(202)

		// Establish Pair 1.
		mac1, _, err := env.dialWS(t, RoleMac, roomID, "")
		if err != nil {
			t.Fatalf("dial mac1: %v", err)
		}
		defer mac1.Close()
		phone1, _, err := env.dialWS(t, RolePhone, roomID, "")
		if err != nil {
			t.Fatalf("dial phone1: %v", err)
		}
		defer phone1.Close()
		readPairedNotification(t, mac1)
		readPairedNotification(t, phone1)

		// Establish Pair 2.
		mac2, _, err := env.dialWS(t, RoleMac, roomID, "")
		if err != nil {
			t.Fatalf("dial mac2: %v", err)
		}
		defer mac2.Close()
		phone2, _, err := env.dialWS(t, RolePhone, roomID, "")
		if err != nil {
			t.Fatalf("dial phone2: %v", err)
		}
		defer phone2.Close()
		readPairedNotification(t, mac2)
		readPairedNotification(t, phone2)

		// 3rd Phone with NO standby Mac must immediately receive 4429 (not wait 2s for 4404).
		phone3NoStandby, _, err := env.dialWS(t, RolePhone, roomID, "")
		if err != nil {
			t.Fatalf("dial phone3NoStandby: %v", err)
		}
		defer phone3NoStandby.Close()
		start := time.Now()
		expectCloseCode(t, phone3NoStandby, CloseCodeRoomLimitReached, time.Second)
		if time.Since(start) > 500*time.Millisecond {
			t.Fatalf("expected immediate 4429 when active pairs == 2, took %v", time.Since(start))
		}

		// Replenished standby Mac 3 is allowed even while 2 pairs are active,
		// and a 3rd Phone still gets 4429 without consuming standby Mac 3.
		mac3, _, err := env.dialWS(t, RoleMac, roomID, "")
		if err != nil {
			t.Fatalf("dial mac3 standby: %v", err)
		}
		defer mac3.Close()

		phone3WithStandby, _, err := env.dialWS(t, RolePhone, roomID, "")
		if err != nil {
			t.Fatalf("dial phone3WithStandby: %v", err)
		}
		defer phone3WithStandby.Close()
		expectCloseCode(t, phone3WithStandby, CloseCodeRoomLimitReached, time.Second)

		// Once Pair 1 closes, Phone 4 can immediately pair with standby Mac 3.
		_ = phone1.Close()
		expectCloseCode(t, mac1, websocket.CloseNormalClosure, 2*time.Second)

		phone4, _, err := env.dialWS(t, RolePhone, roomID, "")
		if err != nil {
			t.Fatalf("dial phone4: %v", err)
		}
		defer phone4.Close()
		readPairedNotification(t, mac3)
		readPairedNotification(t, phone4)
	})
}

func TestOversizedMessageAndHardBacklogCapCloseWith4413(t *testing.T) {
	t.Run("oversized_message_4413", func(t *testing.T) {
		cfg := DefaultConfig()
		cfg.StatsInterval = 0
		cfg.MaxMessageBytes = 64 * 1024 // 64 KiB
		env := newTestRelayEnv(t, cfg, "")

		roomID := makeRoomID(301)
		macConn, _, err := env.dialWS(t, RoleMac, roomID, "")
		if err != nil {
			t.Fatalf("dial mac: %v", err)
		}
		defer macConn.Close()

		phoneConn, _, err := env.dialWS(t, RolePhone, roomID, "")
		if err != nil {
			t.Fatalf("dial phone: %v", err)
		}
		defer phoneConn.Close()

		readPairedNotification(t, macConn)
		readPairedNotification(t, phoneConn)

		// Exact 64 KiB boundary message succeeds.
		exactMsg := bytes.Repeat([]byte{0x5a}, int(cfg.MaxMessageBytes))
		if err := macConn.WriteMessage(websocket.BinaryMessage, exactMsg); err != nil {
			t.Fatalf("write exact limit message: %v", err)
		}
		_, gotExact, err := phoneConn.ReadMessage()
		if err != nil || !bytes.Equal(gotExact, exactMsg) {
			t.Fatalf("read exact limit message failed: len=%d err=%v", len(gotExact), err)
		}

		// Oversized message (256 KiB > 64 KiB limit) closes BOTH sides of the pair with 4413.
		oversized := make([]byte, 256*1024)
		go func() {
			_ = macConn.WriteMessage(websocket.BinaryMessage, oversized)
		}()

		expectCloseCode(t, phoneConn, CloseCodePayloadTooLarge, 3*time.Second)
		expectCloseCode(t, macConn, CloseCodePayloadTooLarge, 3*time.Second)
	})

	t.Run("hard_backlog_cap_4413", func(t *testing.T) {
		cfg := DefaultConfig()
		cfg.StatsInterval = 0
		cfg.MaxMessageBytes = 64 * 1024
		cfg.MaxBacklogBytes = 32 * 1024
		env := newTestRelayEnv(t, cfg, "")

		roomID := makeRoomID(302)
		macConn, _, err := env.dialWS(t, RoleMac, roomID, "")
		if err != nil {
			t.Fatalf("dial mac: %v", err)
		}
		defer macConn.Close()

		phoneConn, _, err := env.dialWS(t, RolePhone, roomID, "")
		if err != nil {
			t.Fatalf("dial phone: %v", err)
		}
		defer phoneConn.Close()

		readPairedNotification(t, macConn)
		readPairedNotification(t, phoneConn)

		exceedingBacklog := make([]byte, 48*1024)
		if err := macConn.WriteMessage(websocket.BinaryMessage, exceedingBacklog); err != nil {
			t.Fatalf("write message exceeding backlog cap: %v", err)
		}

		expectCloseCode(t, phoneConn, CloseCodePayloadTooLarge, 3*time.Second)
		expectCloseCode(t, macConn, CloseCodePayloadTooLarge, 3*time.Second)
	})
}

func TestStalledReceiverDoesNotGrowRelayBufferAndTimesOutWith4413(t *testing.T) {
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	cfg.MaxMessageBytes = 32 * 1024 // 32 KiB
	cfg.MaxBacklogBytes = 8 << 20   // 8 MiB hard cap
	cfg.WriteTimeout = 450 * time.Millisecond
	// Small socket buffers on the relay and both clients so the TCP window
	// fills rapidly on loopback.
	env := newSmallBufferTestRelayEnv(t, cfg, "")

	roomID := makeRoomID(350)
	macConn, _, err := env.dialWS(t, RoleMac, roomID, "")
	if err != nil {
		t.Fatalf("dial mac: %v", err)
	}
	defer macConn.Close()

	phoneConn, _, err := env.dialWS(t, RolePhone, roomID, "")
	if err != nil {
		t.Fatalf("dial phone: %v", err)
	}
	defer phoneConn.Close()

	readPairedNotification(t, macConn)
	readPairedNotification(t, phoneConn)

	// Phone deliberately stops reading from this point onward!
	var chunksSent atomic.Int64
	senderDone := make(chan struct{})
	go func() {
		defer close(senderDone)
		chunk := bytes.Repeat([]byte{0xab}, int(cfg.MaxMessageBytes))
		for i := 0; i < 1024; i++ { // 32 MiB attempted
			_ = macConn.SetWriteDeadline(time.Now().Add(2 * time.Second))
			if err := macConn.WriteMessage(websocket.BinaryMessage, chunk); err != nil {
				return
			}
			chunksSent.Add(1)
		}
	}()

	// Wait briefly for TCP window to saturate and relay's synchronous write to block.
	// Wait until the relay has taken the first chunk and is blocked writing it to the stalled phone.
	env.waitForBufferedBytes(t, 0)

	runtime.GC()
	var baselineMem runtime.MemStats
	runtime.ReadMemStats(&baselineMem)
	sentAtStall := chunksSent.Load()

	// Sample relay in-memory buffered bytes and Go heap repeatedly while phone stays stalled.
	for sample := 0; sample < 6; sample++ {
		buffered := env.relay.TotalBufferedBytes()
		if buffered > cfg.MaxMessageBytes {
			t.Fatalf(
				"relay buffered bytes grew beyond 1 synchronous message: got %d bytes, max allowed %d bytes",
				buffered,
				cfg.MaxMessageBytes,
			)
		}
		time.Sleep(10 * time.Millisecond)
	}

	// Verify TCP backpressure stopped Mac from pumping all 1024 chunks into relay memory.
	sentAfterSamples := chunksSent.Load()
	if sentAfterSamples >= 1024 {
		t.Fatalf("expected TCP backpressure to block sender, but all 1024 chunks completed")
	}
	if sentAfterSamples-sentAtStall > 64 {
		t.Fatalf("expected sender to stall under TCP backpressure, chunks grew from %d to %d", sentAtStall, sentAfterSamples)
	}

	runtime.GC()
	var afterMem runtime.MemStats
	runtime.ReadMemStats(&afterMem)
	if afterMem.HeapAlloc > baselineMem.HeapAlloc+2*1024*1024 {
		t.Fatalf(
			"heap allocation grew unexpectedly while peer was stalled: baseline=%d after=%d",
			baselineMem.HeapAlloc,
			afterMem.HeapAlloc,
		)
	}

	// Once WriteTimeout (450ms) elapses, relay closes the stalled pair with 4413.
	<-senderDone
	expectCloseCode(t, macConn, CloseCodePayloadTooLarge, 3*time.Second)

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if env.relay.ActivePairsCount() == 0 && env.relay.TotalBufferedBytes() == 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if env.relay.ActivePairsCount() != 0 || env.relay.TotalBufferedBytes() != 0 {
		t.Fatalf(
			"expected activePairs=0 and bufferedBytes=0 after 4413 close, got active=%d buffered=%d",
			env.relay.ActivePairsCount(),
			env.relay.TotalBufferedBytes(),
		)
	}
}

func TestPeerDisconnectClosesCounterpart(t *testing.T) {
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	env := newTestRelayEnv(t, cfg, "")

	t.Run("mac_closes_cleanly_phone_disconnects", func(t *testing.T) {
		roomID := makeRoomID(401)
		mac, _, err := env.dialWS(t, RoleMac, roomID, "")
		if err != nil {
			t.Fatalf("dial mac: %v", err)
		}
		defer mac.Close()
		phone, _, err := env.dialWS(t, RolePhone, roomID, "")
		if err != nil {
			t.Fatalf("dial phone: %v", err)
		}
		defer phone.Close()

		readPairedNotification(t, mac)
		readPairedNotification(t, phone)

		_ = mac.WriteControl(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""), time.Now().Add(time.Second))
		_ = mac.Close()

		expectCloseCode(t, phone, websocket.CloseNormalClosure, 2*time.Second)
	})

	t.Run("phone_abrupt_tcp_drop_mac_disconnects", func(t *testing.T) {
		roomID := makeRoomID(402)
		mac, _, err := env.dialWS(t, RoleMac, roomID, "")
		if err != nil {
			t.Fatalf("dial mac: %v", err)
		}
		defer mac.Close()
		phone, _, err := env.dialWS(t, RolePhone, roomID, "")
		if err != nil {
			t.Fatalf("dial phone: %v", err)
		}
		defer phone.Close()

		readPairedNotification(t, mac)
		readPairedNotification(t, phone)

		_ = phone.UnderlyingConn().Close()
		expectCloseCode(t, mac, websocket.CloseNormalClosure, 2*time.Second)
	})
}

func TestSecondStandbyHandlesNextPhoneInLIFOOrder(t *testing.T) {
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	env := newTestRelayEnv(t, cfg, "")

	roomID := makeRoomID(501)

	mac1, _, err := env.dialWS(t, RoleMac, roomID, "")
	if err != nil {
		t.Fatalf("dial mac1: %v", err)
	}
	defer mac1.Close()

	// Ensure mac1 enters standby queue strictly before mac2.
	env.waitForStandbyCount(t, roomID, 1)

	mac2, _, err := env.dialWS(t, RoleMac, roomID, "")
	if err != nil {
		t.Fatalf("dial mac2: %v", err)
	}
	defer mac2.Close()
	env.waitForStandbyCount(t, roomID, 2)

	// First phone connects and must pair with the LATEST standby (mac2).
	phone1, _, err := env.dialWS(t, RolePhone, roomID, "")
	if err != nil {
		t.Fatalf("dial phone1: %v", err)
	}
	defer phone1.Close()

	readPairedNotification(t, mac2)
	readPairedNotification(t, phone1)

	if err := mac2.WriteMessage(websocket.BinaryMessage, []byte("hello-from-mac2")); err != nil {
		t.Fatalf("mac2 write: %v", err)
	}
	_, got1, err := phone1.ReadMessage()
	if err != nil || string(got1) != "hello-from-mac2" {
		t.Fatalf("phone1 expected hello-from-mac2, got %q (err=%v)", string(got1), err)
	}

	// Second phone connects and must pair with the remaining older standby (mac1).
	phone2, _, err := env.dialWS(t, RolePhone, roomID, "")
	if err != nil {
		t.Fatalf("dial phone2: %v", err)
	}
	defer phone2.Close()

	readPairedNotification(t, mac1)
	readPairedNotification(t, phone2)

	if err := mac1.WriteMessage(websocket.BinaryMessage, []byte("hello-from-mac1")); err != nil {
		t.Fatalf("mac1 write: %v", err)
	}
	_, got2, err := phone2.ReadMessage()
	if err != nil || string(got2) != "hello-from-mac1" {
		t.Fatalf("phone2 expected hello-from-mac1, got %q (err=%v)", string(got2), err)
	}

	if err := phone2.WriteMessage(websocket.BinaryMessage, []byte("reply-from-phone2")); err != nil {
		t.Fatalf("phone2 write: %v", err)
	}
	_, gotReply2, err := mac1.ReadMessage()
	if err != nil || string(gotReply2) != "reply-from-phone2" {
		t.Fatalf("mac1 expected reply-from-phone2, got %q (err=%v)", string(gotReply2), err)
	}
}

func TestThreeStandbyMacsEvictsFirstWith4429AndKeepsLastTwo(t *testing.T) {
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	env := newTestRelayEnv(t, cfg, "")

	roomID := makeRoomID(502)

	mac1, _, err := env.dialWS(t, RoleMac, roomID, "")
	if err != nil {
		t.Fatalf("dial mac1: %v", err)
	}
	defer mac1.Close()
	env.waitForStandbyCount(t, roomID, 1)

	mac2, _, err := env.dialWS(t, RoleMac, roomID, "")
	if err != nil {
		t.Fatalf("dial mac2: %v", err)
	}
	defer mac2.Close()
	env.waitForStandbyCount(t, roomID, 2)

	mac3, _, err := env.dialWS(t, RoleMac, roomID, "")
	if err != nil {
		t.Fatalf("dial mac3: %v", err)
	}
	defer mac3.Close()

	// 1st standby Mac is evicted with 4429 (standby_replaced).
	expectCloseCode(t, mac1, CloseCodeRoomLimitReached, 2*time.Second)

	// Remaining 2 standby Macs (mac3 newest, mac2 second) must both stay alive and pair in LIFO order.
	phone1, _, err := env.dialWS(t, RolePhone, roomID, "")
	if err != nil {
		t.Fatalf("dial phone1: %v", err)
	}
	defer phone1.Close()
	readPairedNotification(t, mac3)
	readPairedNotification(t, phone1)
	if err := mac3.WriteMessage(websocket.BinaryMessage, []byte("from-mac3")); err != nil {
		t.Fatalf("mac3 write: %v", err)
	}
	if _, got, err := phone1.ReadMessage(); err != nil || string(got) != "from-mac3" {
		t.Fatalf("phone1 expected from-mac3, got %q err=%v", string(got), err)
	}

	phone2, _, err := env.dialWS(t, RolePhone, roomID, "")
	if err != nil {
		t.Fatalf("dial phone2: %v", err)
	}
	defer phone2.Close()
	readPairedNotification(t, mac2)
	readPairedNotification(t, phone2)
	if err := mac2.WriteMessage(websocket.BinaryMessage, []byte("from-mac2")); err != nil {
		t.Fatalf("mac2 write: %v", err)
	}
	if _, got, err := phone2.ReadMessage(); err != nil || string(got) != "from-mac2" {
		t.Fatalf("phone2 expected from-mac2, got %q err=%v", string(got), err)
	}

	env.close(t)

	var sawStandbyReplaced bool
	for _, line := range strings.Split(strings.TrimSpace(env.logBuf.String()), "\n") {
		var entry ConnectionLogEntry
		if err := json.Unmarshal([]byte(line), &entry); err == nil && entry.Type == "connection" {
			if entry.CloseCode == CloseCodeRoomLimitReached && entry.CloseReason == ReasonStandbyReplaced {
				sawStandbyReplaced = true
			}
		}
	}
	if !sawStandbyReplaced {
		t.Fatalf("expected connection log with close_code=4429 close_reason=standby_replaced, logs:\n%s", env.logBuf.String())
	}
}

func TestConcurrent20RoomsPairingAndForwarding(t *testing.T) {
	const (
		roomCount       = 20
		bytesPerWayRoom = 256 * 1024 // 256 KiB per direction per room
		token           = "concurrent-20-rooms-token"
	)

	tokenFile := writeTempTokenFile(t, token+"\n")
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	env := newTestRelayEnv(t, cfg, tokenFile)

	errCh := make(chan error, roomCount)
	var wg sync.WaitGroup
	wg.Add(roomCount)

	for idx := 0; idx < roomCount; idx++ {
		idx := idx
		go func() {
			defer wg.Done()
			roomID := makeRoomID(1000 + idx)

			var macConn, phoneConn *websocket.Conn
			var dialErr error

			// Half the rooms connect Mac first; the other half connect Phone first.
			if idx%2 == 0 {
				macConn, _, dialErr = env.dialWS(t, RoleMac, roomID, token)
				if dialErr != nil {
					errCh <- fmt.Errorf("room %d dial mac: %w", idx, dialErr)
					return
				}
				defer macConn.Close()

				phoneConn, _, dialErr = env.dialWS(t, RolePhone, roomID, token)
				if dialErr != nil {
					errCh <- fmt.Errorf("room %d dial phone: %w", idx, dialErr)
					return
				}
				defer phoneConn.Close()
			} else {
				phoneConn, _, dialErr = env.dialWS(t, RolePhone, roomID, token)
				if dialErr != nil {
					errCh <- fmt.Errorf("room %d dial phone: %w", idx, dialErr)
					return
				}
				defer phoneConn.Close()

				macConn, _, dialErr = env.dialWS(t, RoleMac, roomID, token)
				if dialErr != nil {
					errCh <- fmt.Errorf("room %d dial mac: %w", idx, dialErr)
					return
				}
				defer macConn.Close()
			}

			for _, conn := range []*websocket.Conn{macConn, phoneConn} {
				_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
				msgType, data, err := conn.ReadMessage()
				if err != nil || msgType != websocket.TextMessage || string(data) != `{"type":"paired","v":1}` {
					errCh <- fmt.Errorf("room %d paired msg mismatch: type=%d data=%q err=%v", idx, msgType, string(data), err)
					return
				}
			}

			macPayload := make([]byte, bytesPerWayRoom)
			phonePayload := make([]byte, bytesPerWayRoom)
			_, _ = rand.Read(macPayload)
			_, _ = rand.Read(phonePayload)

			var innerWG sync.WaitGroup
			innerWG.Add(4)
			var macRecv, phoneRecv []byte
			var sendMacErr, sendPhoneErr, recvMacErr, recvPhoneErr error

			writeChunks := func(c *websocket.Conn, payload []byte) error {
				for off := 0; off < len(payload); off += 32768 {
					end := off + 32768
					if end > len(payload) {
						end = len(payload)
					}
					if err := c.WriteMessage(websocket.BinaryMessage, payload[off:end]); err != nil {
						return err
					}
				}
				return nil
			}
			readExact := func(c *websocket.Conn, n int) ([]byte, error) {
				out := make([]byte, 0, n)
				_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
				for len(out) < n {
					mt, chunk, err := c.ReadMessage()
					if err != nil {
						return nil, err
					}
					if mt != websocket.BinaryMessage {
						return nil, fmt.Errorf("expected binary message, got %d", mt)
					}
					out = append(out, chunk...)
				}
				return out, nil
			}

			go func() {
				defer innerWG.Done()
				sendMacErr = writeChunks(macConn, macPayload)
			}()
			go func() {
				defer innerWG.Done()
				sendPhoneErr = writeChunks(phoneConn, phonePayload)
			}()
			go func() {
				defer innerWG.Done()
				phoneRecv, recvPhoneErr = readExact(phoneConn, bytesPerWayRoom)
			}()
			go func() {
				defer innerWG.Done()
				macRecv, recvMacErr = readExact(macConn, bytesPerWayRoom)
			}()
			innerWG.Wait()

			for _, e := range []error{sendMacErr, sendPhoneErr, recvMacErr, recvPhoneErr} {
				if e != nil {
					errCh <- fmt.Errorf("room %d transfer error: %w", idx, e)
					return
				}
			}
			if !bytes.Equal(phoneRecv, macPayload) {
				errCh <- fmt.Errorf("room %d mac->phone mismatch", idx)
				return
			}
			if !bytes.Equal(macRecv, phonePayload) {
				errCh <- fmt.Errorf("room %d phone->mac mismatch", idx)
				return
			}
		}()
	}

	wg.Wait()
	close(errCh)
	for roomErr := range errCh {
		t.Fatal(roomErr)
	}
}

func TestTokenReloadOnSIGHUP(t *testing.T) {
	tokenFile := writeTempTokenFile(t, "token-initial-alpha\n")
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	env := newTestRelayEnv(t, cfg, tokenFile)
	roomID := makeRoomID(701)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	sighupCh := make(chan os.Signal, 1)
	go handleReloadSignals(ctx, sighupCh, env.tokens, env.logger)

	// Initial token works; new token fails with 401.
	conn1, _, err := env.dialWS(t, RoleMac, roomID, "token-initial-alpha")
	if err != nil {
		t.Fatalf("expected initial token to succeed: %v", err)
	}
	_ = conn1.Close()

	_, resp, err := env.dialWS(t, RoleMac, roomID, "token-rotated-beta")
	if err == nil || resp == nil || resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected rotated token to fail before SIGHUP, resp=%v err=%v", resp, err)
	}
	_ = resp.Body.Close()

	// Rotate token file and trigger SIGHUP handler.
	if err := os.WriteFile(tokenFile, []byte("# rotated\ntoken-rotated-beta\n"), 0o600); err != nil {
		t.Fatalf("overwrite token file: %v", err)
	}
	sighupCh <- syscall.SIGHUP

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if env.tokens.VerifyToken("token-rotated-beta") && !env.tokens.VerifyToken("token-initial-alpha") {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	// Old token must now return 401; new token must succeed.
	_, oldResp, err := env.dialWS(t, RoleMac, roomID, "token-initial-alpha")
	if err == nil || oldResp == nil || oldResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected revoked token to return 401, resp=%v err=%v", oldResp, err)
	}
	_ = oldResp.Body.Close()

	conn2, _, err := env.dialWS(t, RoleMac, roomID, "token-rotated-beta")
	if err != nil {
		t.Fatalf("expected new token to succeed after SIGHUP: %v", err)
	}
	_ = conn2.Close()

	// If token file is deleted and reload fails, previous valid tokens stay active.
	if err := os.Remove(tokenFile); err != nil {
		t.Fatalf("remove token file: %v", err)
	}
	if err := reloadTokenStore(env.tokens, env.logger); err == nil {
		t.Fatalf("expected reloadTokenStore to return error on missing file")
	}
	if !env.tokens.VerifyToken("token-rotated-beta") {
		t.Fatalf("expected previous token snapshot to remain active after failed reload")
	}
}

func TestKeepalivePingAndPongTimeout(t *testing.T) {
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	cfg.PingInterval = 40 * time.Millisecond
	cfg.PongTimeout = 130 * time.Millisecond
	env := newTestRelayEnv(t, cfg, "")

	// 1. Healthy standby Mac replies to pings and survives well past PongTimeout.
	roomHealthy := makeRoomID(801)
	healthyMac, _, err := env.dialWS(t, RoleMac, roomHealthy, "")
	if err != nil {
		t.Fatalf("dial healthyMac: %v", err)
	}
	defer healthyMac.Close()

	// Actively read on healthyMac so gorilla/websocket client processes incoming Pings and sends Pongs.
	healthyReadCh := make(chan string, 1)
	go func() {
		_, msg, readErr := healthyMac.ReadMessage()
		if readErr == nil {
			healthyReadCh <- string(msg)
		}
	}()

	time.Sleep(260 * time.Millisecond) // 2x PongTimeout
	phone, _, err := env.dialWS(t, RolePhone, roomHealthy, "")
	if err != nil {
		t.Fatalf("dial phone for healthyMac: %v", err)
	}
	defer phone.Close()

	readPairedNotification(t, phone)
	select {
	case pairedMsg := <-healthyReadCh:
		if pairedMsg != `{"type":"paired","v":1}` {
			t.Fatalf("unexpected message on healthyMac: %s", pairedMsg)
		}
	case <-time.After(2 * time.Second):
		t.Fatalf("healthyMac did not receive paired message after surviving keepalive")
	}

	// 2. Dead Mac that ignores Ping (never replies Pong and sends no frames) is disconnected after PongTimeout.
	roomDead := makeRoomID(802)
	deadMac, _, err := env.dialWS(t, RoleMac, roomDead, "")
	if err != nil {
		t.Fatalf("dial deadMac: %v", err)
	}
	defer deadMac.Close()
	deadMac.SetPingHandler(func(string) error {
		return nil // Suppress Pong response!
	})

	_ = deadMac.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, _, err := deadMac.ReadMessage(); err == nil {
		t.Fatalf("expected deadMac without Pong to be disconnected")
	}

	// 3. Inbound data frames extend read deadline even when Pong is suppressed.
	roomInbound := makeRoomID(803)
	activeMac, _, err := env.dialWS(t, RoleMac, roomInbound, "")
	if err != nil {
		t.Fatalf("dial activeMac: %v", err)
	}
	defer activeMac.Close()
	activePhone, _, err := env.dialWS(t, RolePhone, roomInbound, "")
	if err != nil {
		t.Fatalf("dial activePhone: %v", err)
	}
	defer activePhone.Close()

	readPairedNotification(t, activeMac)
	readPairedNotification(t, activePhone)

	activeMac.SetPingHandler(func(string) error {
		return nil // Suppress Pong; only inbound binary frames will refresh server ReadDeadline!
	})
	// Drain server pings on activeMac in background.
	go func() {
		for {
			if _, _, rErr := activeMac.ReadMessage(); rErr != nil {
				return
			}
		}
	}()

	for i := 0; i < 8; i++ { // 8 * 40ms = 320ms > 2x PongTimeout (130ms)
		time.Sleep(40 * time.Millisecond)
		if err := activeMac.WriteMessage(websocket.BinaryMessage, []byte("keepalive-by-data")); err != nil {
			t.Fatalf("activeMac write at tick %d failed: %v", i, err)
		}
		_ = activePhone.SetReadDeadline(time.Now().Add(time.Second))
		if _, msg, err := activePhone.ReadMessage(); err != nil || string(msg) != "keepalive-by-data" {
			t.Fatalf("activePhone read at tick %d failed: msg=%q err=%v", i, string(msg), err)
		}
	}
}

func TestPingDoesNotKillStalledConnectionBelowWriteTimeout(t *testing.T) {
	const (
		totalChunks = 256
		chunkBytes  = 16 * 1024 // 16 KiB per chunk (4 MiB total, guaranteed to saturate loopback TCP buffers)
	)

	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	cfg.PingInterval = 100 * time.Millisecond
	cfg.WriteTimeout = 5 * time.Second
	cfg.PongTimeout = 10 * time.Second
	cfg.MaxMessageBytes = 64 * 1024
	// Small socket buffers on the relay and both clients so the 1.5s read
	// pause saturates the sockets and blocks relay writes.
	env := newSmallBufferTestRelayEnv(t, cfg, "")

	roomID := makeRoomID(850)
	macConn, _, err := env.dialWS(t, RoleMac, roomID, "")
	if err != nil {
		t.Fatalf("dial mac: %v", err)
	}
	defer macConn.Close()

	phoneConn, _, err := env.dialWS(t, RolePhone, roomID, "")
	if err != nil {
		t.Fatalf("dial phone: %v", err)
	}
	defer phoneConn.Close()

	readPairedNotification(t, macConn)
	readPairedNotification(t, phoneConn)

	buildChunk := func(seq int) []byte {
		buf := make([]byte, chunkBytes)
		binary.BigEndian.PutUint32(buf[:4], uint32(seq))
		for i := 4; i < len(buf); i++ {
			buf[i] = byte((seq*13 + i) & 0xff)
		}
		return buf
	}

	// Keep macConn reading in background so incoming Pings are answered and final echo can be verified.
	macInboundCh := make(chan []byte, 1)
	macReadErrCh := make(chan error, 1)
	go func() {
		_, data, rErr := macConn.ReadMessage()
		if rErr != nil {
			macReadErrCh <- rErr
			return
		}
		macInboundCh <- data
	}()

	var sentCount atomic.Int64
	sendErrCh := make(chan error, 1)
	go func() {
		for seq := 0; seq < totalChunks; seq++ {
			_ = macConn.SetWriteDeadline(time.Now().Add(8 * time.Second))
			if wErr := macConn.WriteMessage(websocket.BinaryMessage, buildChunk(seq)); wErr != nil {
				sendErrCh <- fmt.Errorf("mac write chunk %d: %w", seq, wErr)
				return
			}
			sentCount.Add(1)
		}
		sendErrCh <- nil
	}()

	verifyChunk := func(seq int) {
		t.Helper()
		_ = phoneConn.SetReadDeadline(time.Now().Add(5 * time.Second))
		msgType, got, rErr := phoneConn.ReadMessage()
		if rErr != nil {
			t.Fatalf("phone read chunk %d failed: %v", seq, rErr)
		}
		if msgType != websocket.BinaryMessage {
			t.Fatalf("chunk %d expected binary message, got %d", seq, msgType)
		}
		want := buildChunk(seq)
		if !bytes.Equal(got, want) {
			gotSeq := uint32(0)
			if len(got) >= 4 {
				gotSeq = binary.BigEndian.Uint32(got[:4])
			}
			t.Fatalf("chunk %d corrupted or out of order: got len=%d headerSeq=%d", seq, len(got), gotSeq)
		}
	}

	// Read first 4 chunks, then stall reading for 1.5s while sender keeps writing and 100ms pings fire ~15 times.
	for seq := 0; seq < 4; seq++ {
		verifyChunk(seq)
	}

	time.Sleep(1500 * time.Millisecond)
	if sent := sentCount.Load(); sent >= totalChunks {
		t.Fatalf("expected sender to be backpressured mid-stream during 1.5s stall, but sent all %d chunks", sent)
	}

	// Resume reading and assert all remaining chunks arrive intact and in exact order.
	for seq := 4; seq < totalChunks; seq++ {
		verifyChunk(seq)
	}

	if sendErr := <-sendErrCh; sendErr != nil {
		t.Fatalf("sender failed during or after 1.5s stall: %v", sendErr)
	}

	// Verify connection remains healthy bidirectionally after stall recovery.
	if err := phoneConn.WriteMessage(websocket.BinaryMessage, []byte("recovered-ok")); err != nil {
		t.Fatalf("phone post-stall write failed: %v", err)
	}
	select {
	case got := <-macInboundCh:
		if string(got) != "recovered-ok" {
			t.Fatalf("unexpected post-stall message on mac: %q", string(got))
		}
	case rErr := <-macReadErrCh:
		t.Fatalf("mac reader errored during stall test: %v", rErr)
	case <-time.After(3 * time.Second):
		t.Fatalf("timed out waiting for post-stall message on mac")
	}

	// Also verify finalize upper bound (~1s) when shutting down a stalled stream with a 5s writeTimeout.
	go func() {
		for i := 0; i < totalChunks; i++ {
			if macConn.WriteMessage(websocket.BinaryMessage, buildChunk(i)) != nil {
				return
			}
		}
	}()
	env.waitForBufferedBytes(t, 0) // Let relay block on phone write + ping again.
	closeStart := time.Now()
	env.close(t)
	if closeElapsed := time.Since(closeStart); closeElapsed > 1500*time.Millisecond {
		t.Fatalf("expected stalled connection finalize to finish in ~1s, took %v", closeElapsed)
	}
}

func TestBinaryDataBeforePairedClosesWith1008(t *testing.T) {
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	cfg.PairTimeout = 3 * time.Second
	env := newTestRelayEnv(t, cfg, "")

	t.Run("mac_sends_binary_before_paired", func(t *testing.T) {
		roomID := makeRoomID(881)
		macConn, _, err := env.dialWS(t, RoleMac, roomID, "")
		if err != nil {
			t.Fatalf("dial mac: %v", err)
		}
		defer macConn.Close()

		if err := macConn.WriteMessage(websocket.BinaryMessage, []byte{0x16, 0x03, 0x03, 0x00, 0x05}); err != nil {
			t.Fatalf("mac write pre-pair binary: %v", err)
		}
		expectCloseCode(t, macConn, websocket.ClosePolicyViolation, 2*time.Second)
	})

	t.Run("phone_sends_binary_before_paired", func(t *testing.T) {
		roomID := makeRoomID(882)
		phoneConn, _, err := env.dialWS(t, RolePhone, roomID, "")
		if err != nil {
			t.Fatalf("dial phone: %v", err)
		}
		defer phoneConn.Close()

		if err := phoneConn.WriteMessage(websocket.BinaryMessage, []byte{0x16, 0x03, 0x01, 0x02, 0x00}); err != nil {
			t.Fatalf("phone write pre-pair binary: %v", err)
		}
		expectCloseCode(t, phoneConn, websocket.ClosePolicyViolation, 2*time.Second)
	})

	env.close(t)

	var macLogged, phoneLogged bool
	for _, line := range strings.Split(strings.TrimSpace(env.logBuf.String()), "\n") {
		var entry ConnectionLogEntry
		if err := json.Unmarshal([]byte(line), &entry); err == nil && entry.Type == "connection" {
			if entry.CloseCode == websocket.ClosePolicyViolation && entry.CloseReason == ReasonDataBeforePaired {
				if entry.Role == RoleMac {
					macLogged = true
				}
				if entry.Role == RolePhone {
					phoneLogged = true
				}
			}
		}
	}
	if !macLogged || !phoneLogged {
		t.Fatalf(
			"expected 1008 data_before_paired connection logs for both mac (%v) and phone (%v), logs:\n%s",
			macLogged,
			phoneLogged,
			env.logBuf.String(),
		)
	}
}

func TestClientIPTrustAndPeriodicStatsLogging(t *testing.T) {
	t.Run("x_forwarded_for_trusted_only_from_127_0_0_1", func(t *testing.T) {
		reqLocal, _ := http.NewRequest(http.MethodGet, "http://relay.example.com/koala-relay/v1/mac", nil)
		reqLocal.RemoteAddr = "127.0.0.1:54321"
		reqLocal.Header.Set("X-Forwarded-For", "203.0.113.19, 198.51.100.1")
		if got := extractClientIP(reqLocal); got != "203.0.113.19" {
			t.Fatalf("expected 203.0.113.19 from local reverse proxy, got %q", got)
		}

		reqLocalNoHeader, _ := http.NewRequest(http.MethodGet, "http://relay.example.com/koala-relay/v1/mac", nil)
		reqLocalNoHeader.RemoteAddr = "127.0.0.1:54321"
		if got := extractClientIP(reqLocalNoHeader); got != "127.0.0.1" {
			t.Fatalf("expected 127.0.0.1 fallback, got %q", got)
		}

		reqExternal, _ := http.NewRequest(http.MethodGet, "http://relay.example.com/koala-relay/v1/mac", nil)
		reqExternal.RemoteAddr = "198.51.100.77:54321"
		reqExternal.Header.Set("X-Forwarded-For", "203.0.113.19")
		if got := extractClientIP(reqExternal); got != "198.51.100.77" {
			t.Fatalf("expected untrusted X-Forwarded-For to be ignored, got %q", got)
		}
	})

	t.Run("periodic_stats_json_line", func(t *testing.T) {
		cfg := DefaultConfig()
		cfg.StatsInterval = 60 * time.Millisecond
		env := newTestRelayEnv(t, cfg, "")

		roomID := makeRoomID(901)
		mac, _, err := env.dialWS(t, RoleMac, roomID, "")
		if err != nil {
			t.Fatalf("dial mac: %v", err)
		}
		defer mac.Close()
		phone, _, err := env.dialWS(t, RolePhone, roomID, "")
		if err != nil {
			t.Fatalf("dial phone: %v", err)
		}
		defer phone.Close()

		readPairedNotification(t, mac)
		readPairedNotification(t, phone)

		payload := bytes.Repeat([]byte{0x42}, 4096)
		if err := mac.WriteMessage(websocket.BinaryMessage, payload); err != nil {
			t.Fatalf("mac write: %v", err)
		}
		if _, _, err := phone.ReadMessage(); err != nil {
			t.Fatalf("phone read: %v", err)
		}

		env.waitForStatsLog(t, 1, 4096)
		env.close(t)

		var totalPairsLogged, totalBytesLogged int64
		var sawStats bool
		for _, line := range strings.Split(strings.TrimSpace(env.logBuf.String()), "\n") {
			if line == "" {
				continue
			}
			var entry StatsLogEntry
			if err := json.Unmarshal([]byte(line), &entry); err == nil && entry.Type == "stats" {
				sawStats = true
				totalPairsLogged += entry.PairedCount
				totalBytesLogged += entry.TotalBytes
			}
		}
		if !sawStats {
			t.Fatalf("expected periodic stats log lines, got: %s", env.logBuf.String())
		}
		if totalPairsLogged != 1 || totalBytesLogged != 4096 {
			t.Fatalf("unexpected aggregated stats: pairs=%d bytes=%d", totalPairsLogged, totalBytesLogged)
		}
	})
}

func TestStartupConfigValidationAndTLSForwarding(t *testing.T) {
	validCfg := DefaultConfig()
	if err := validateStartupConfig(validCfg); err != nil {
		t.Fatalf("expected default config to be valid, got: %v", err)
	}

	onlyCert := validCfg
	onlyCert.TLSCertFile = "/etc/koala-relay/cert.pem"
	if err := validateStartupConfig(onlyCert); err == nil {
		t.Fatalf("expected error when --tls-cert is set without --tls-key")
	}

	badMaxMsg := validCfg
	badMaxMsg.MaxMessageBytes = 0
	if err := validateStartupConfig(badMaxMsg); err == nil {
		t.Fatalf("expected error when --max-message-bytes <= 0")
	}

	// Verify WSS over TLS end-to-end via httptest.NewTLSServer.
	tokenFile := writeTempTokenFile(t, "wss-test-token\n")
	tokens, _, err := NewTokenStore(tokenFile)
	if err != nil {
		t.Fatalf("NewTokenStore: %v", err)
	}
	cfg := DefaultConfig()
	cfg.StatsInterval = 0
	relay := NewServer(cfg, tokens, NewLogger(&safeBuffer{}))
	tlsServer := httptest.NewTLSServer(relay)
	defer func() {
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = relay.Shutdown(shutdownCtx)
		tlsServer.Close()
	}()

	dialer := websocket.Dialer{
		TLSClientConfig:  tlsServer.Client().Transport.(*http.Transport).TLSClientConfig,
		HandshakeTimeout: 5 * time.Second,
	}
	wssBase := "wss" + strings.TrimPrefix(tlsServer.URL, "https")
	headers := http.Header{"Authorization": []string{"Bearer wss-test-token"}}
	roomID := makeRoomID(999)

	macConn, _, err := dialer.Dial(wssBase+"/koala-relay/v1/mac?room="+roomID, headers)
	if err != nil {
		t.Fatalf("wss dial mac: %v", err)
	}
	defer macConn.Close()

	phoneConn, _, err := dialer.Dial(wssBase+"/koala-relay/v1/phone?room="+roomID, headers)
	if err != nil {
		t.Fatalf("wss dial phone: %v", err)
	}
	defer phoneConn.Close()

	readPairedNotification(t, macConn)
	readPairedNotification(t, phoneConn)

	if err := macConn.WriteMessage(websocket.BinaryMessage, []byte("tls-encrypted-frame")); err != nil {
		t.Fatalf("wss write: %v", err)
	}
	_, data, err := phoneConn.ReadMessage()
	if err != nil || string(data) != "tls-encrypted-frame" {
		t.Fatalf("wss read mismatch: %q err=%v", string(data), err)
	}
}
