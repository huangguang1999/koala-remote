package main

import (
	"context"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
)

const (
	maxStandbyPerRoom     = 2
	maxActivePairsPerRoom = 2
	roomIDHexLength       = 64
)

// Config holds runtime parameters for the koala-relay server.
type Config struct {
	ListenAddr      string
	PathPrefix      string
	TokenFile       string
	TLSCertFile     string
	TLSKeyFile      string
	StatsInterval   time.Duration
	PairTimeout     time.Duration
	WriteTimeout    time.Duration
	MaxMessageBytes int64
	MaxBacklogBytes int64
	PingInterval    time.Duration
	PongTimeout     time.Duration
}

func DefaultConfig() Config {
	return Config{
		ListenAddr:      "127.0.0.1:18700",
		PathPrefix:      "/koala-relay",
		StatsInterval:   time.Hour,
		PairTimeout:     10 * time.Second,
		WriteTimeout:    30 * time.Second,
		MaxMessageBytes: 1 << 20, // 1 MiB
		MaxBacklogBytes: 8 << 20, // 8 MiB
		PingInterval:    20 * time.Second,
		PongTimeout:     60 * time.Second,
	}
}

type waitingPhone struct {
	phone    *peerConn
	pairedCh chan struct{}
	claimed  bool
}

type roomState struct {
	standbyMacs   []*peerConn
	waitingPhones []*waitingPhone
	activePairs   int
}

func (r *roomState) empty() bool {
	return len(r.standbyMacs) == 0 && len(r.waitingPhones) == 0 && r.activePairs == 0
}

type pairSession struct {
	server  *Server
	roomID  string
	mac     *peerConn
	phone   *peerConn
	readyCh chan struct{}
	endOnce sync.Once
}

func newPairSession(server *Server, roomID string, mac *peerConn, phone *peerConn) *pairSession {
	return &pairSession{
		server:  server,
		roomID:  roomID,
		mac:     mac,
		phone:   phone,
		readyCh: make(chan struct{}),
	}
}

func (ps *pairSession) begin() {
	if ps.server.stats != nil {
		ps.server.stats.RecordPairStarted()
	}

	var wg sync.WaitGroup
	var macErr, phoneErr error
	wg.Add(2)
	go func() {
		defer wg.Done()
		macErr = ps.mac.writePairedNotification()
	}()
	go func() {
		defer wg.Done()
		phoneErr = ps.phone.writePairedNotification()
	}()
	wg.Wait()

	close(ps.readyCh)

	if macErr != nil {
		ps.onPeerWriteFailed(ps.mac)
		return
	}
	if phoneErr != nil {
		ps.onPeerWriteFailed(ps.phone)
		return
	}
}

func (ps *pairSession) closeBoth(code int, reason string, drainPeer *peerConn) {
	ps.endOnce.Do(func() {
		ps.server.releaseActivePair(ps.roomID)
		ps.mac.closeFromServer(code, reason, false, drainPeer == ps.mac)
		ps.phone.closeFromServer(code, reason, false, drainPeer == ps.phone)
	})
}

func (ps *pairSession) onPeerDisconnected(disconnected *peerConn) {
	ps.endOnce.Do(func() {
		ps.server.releaseActivePair(ps.roomID)
		other := ps.phone
		if disconnected == ps.phone {
			other = ps.mac
		}
		other.closeFromServer(websocket.CloseNormalClosure, ReasonPeerClosed, false, false)
	})
}

func (ps *pairSession) onPeerWriteFailed(failed *peerConn) {
	ps.endOnce.Do(func() {
		ps.server.releaseActivePair(ps.roomID)
		failed.initiateClose(websocket.CloseAbnormalClosure, ReasonIOError, false, true, false)
		other := ps.phone
		if failed == ps.phone {
			other = ps.mac
		}
		other.closeFromServer(websocket.CloseNormalClosure, ReasonPeerClosed, false, false)
	})
}

func (ps *pairSession) shutdown() {
	ps.endOnce.Do(func() {
		ps.server.releaseActivePair(ps.roomID)
		ps.mac.closeFromServer(websocket.CloseGoingAway, ReasonServerShutdown, true, false)
		ps.phone.closeFromServer(websocket.CloseGoingAway, ReasonServerShutdown, true, false)
	})
}

// Server implements the HTTP and WebSocket relay handler.
type Server struct {
	cfg         Config
	pathPrefix  string
	healthzPath string
	macPath     string
	phonePath   string

	tokens   *TokenStore
	logger   *Logger
	stats    *StatsCollector
	upgrader websocket.Upgrader

	mu               sync.Mutex
	closed           bool
	rooms            map[string]*roomState
	connections      map[*peerConn]struct{}
	activePairsTotal atomic.Int64
}

func NewServer(cfg Config, tokens *TokenStore, logger *Logger) *Server {
	defaults := DefaultConfig()
	if cfg.PairTimeout <= 0 {
		cfg.PairTimeout = defaults.PairTimeout
	}
	if cfg.WriteTimeout <= 0 {
		cfg.WriteTimeout = defaults.WriteTimeout
	}
	if cfg.MaxMessageBytes <= 0 {
		cfg.MaxMessageBytes = defaults.MaxMessageBytes
	}
	if cfg.MaxBacklogBytes <= 0 {
		cfg.MaxBacklogBytes = defaults.MaxBacklogBytes
	}
	if cfg.PingInterval <= 0 {
		cfg.PingInterval = defaults.PingInterval
	}
	if cfg.PongTimeout <= 0 {
		cfg.PongTimeout = defaults.PongTimeout
	}

	prefix := normalizePathPrefix(cfg.PathPrefix)
	stats := NewStatsCollector()

	return &Server{
		cfg:         cfg,
		pathPrefix:  prefix,
		healthzPath: prefix + "/healthz",
		macPath:     prefix + "/v1/mac",
		phonePath:   prefix + "/v1/phone",
		tokens:      tokens,
		logger:      logger,
		stats:       stats,
		upgrader: websocket.Upgrader{
			ReadBufferSize:  32 * 1024,
			WriteBufferSize: 32 * 1024,
			CheckOrigin: func(*http.Request) bool {
				return true
			},
		},
		rooms:       make(map[string]*roomState),
		connections: make(map[*peerConn]struct{}),
	}
}

func (s *Server) Stats() *StatsCollector {
	return s.stats
}

func (s *Server) StartStatsLoop(ctx context.Context) {
	if s.cfg.StatsInterval <= 0 {
		return
	}
	go s.stats.RunLoop(ctx, s.cfg.StatsInterval, s.logger, s.ActivePairsCount)
}

func (s *Server) ActivePairsCount() int64 {
	return s.activePairsTotal.Load()
}

// TotalBufferedBytes returns the total payload bytes currently held in memory
// across all live connections waiting for outbound writes to complete.
func (s *Server) TotalBufferedBytes() int64 {
	s.mu.Lock()
	conns := make([]*peerConn, 0, len(s.connections))
	for conn := range s.connections {
		conns = append(conns, conn)
	}
	s.mu.Unlock()

	var total int64
	for _, conn := range conns {
		total += conn.pendingBytes.Load()
	}
	return total
}

// Shutdown closes all active and standby WebSocket connections and waits for
// their teardown and final JSON log lines to complete.
func (s *Server) Shutdown(ctx context.Context) error {
	s.mu.Lock()
	s.closed = true
	conns := make([]*peerConn, 0, len(s.connections))
	for conn := range s.connections {
		conns = append(conns, conn)
	}
	s.mu.Unlock()

	for _, conn := range conns {
		conn.stateMu.Lock()
		sess := conn.session
		conn.stateMu.Unlock()
		if sess != nil {
			sess.shutdown()
		} else {
			conn.closeFromServer(websocket.CloseGoingAway, ReasonServerShutdown, true, false)
		}
	}

	for _, conn := range conns {
		select {
		case <-conn.doneCh:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return nil
}

func (s *Server) ServeHTTP(writer http.ResponseWriter, request *http.Request) {
	switch request.URL.Path {
	case s.healthzPath:
		s.handleHealthz(writer, request)
	case s.macPath:
		s.handleWebSocket(writer, request, RoleMac)
	case s.phonePath:
		s.handleWebSocket(writer, request, RolePhone)
	default:
		http.NotFound(writer, request)
	}
}

func (s *Server) handleHealthz(writer http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodGet && request.Method != http.MethodHead {
		http.Error(writer, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	writer.Header().Set("Content-Type", "text/plain; charset=utf-8")
	writer.WriteHeader(http.StatusOK)
	if request.Method == http.MethodGet {
		_, _ = writer.Write([]byte("ok"))
	}
}

func (s *Server) handleWebSocket(writer http.ResponseWriter, request *http.Request, role string) {
	if !s.tokens.VerifyRequest(request) {
		http.Error(writer, "unauthorized", http.StatusUnauthorized)
		return
	}
	if request.Method != http.MethodGet {
		http.Error(writer, "method not allowed", http.StatusMethodNotAllowed)
		return
	}

	roomValues := request.URL.Query()["room"]
	if len(roomValues) != 1 || !isValidRoomID(roomValues[0]) {
		http.Error(writer, "invalid room", http.StatusBadRequest)
		return
	}
	roomID := roomValues[0]

	wsConn, err := s.upgrader.Upgrade(writer, request, nil)
	if err != nil {
		return
	}

	remoteIP := extractClientIP(request)
	conn := newPeerConn(
		wsConn,
		roomID,
		role,
		remoteIP,
		s.cfg,
		s.logger,
		s.stats,
		func(closedConn *peerConn) {
			s.removeUnpairedConnection(roomID, closedConn)
		},
	)

	s.registerConn(conn)
	conn.start()

	if role == RoleMac {
		s.admitMac(roomID, conn)
	} else {
		s.admitPhone(roomID, conn)
	}
}

func (s *Server) registerConn(conn *peerConn) {
	s.mu.Lock()
	s.connections[conn] = struct{}{}
	s.mu.Unlock()

	go func() {
		<-conn.doneCh
		s.mu.Lock()
		delete(s.connections, conn)
		s.mu.Unlock()
	}()
}

func (s *Server) getOrCreateRoomLocked(roomID string) *roomState {
	room, exists := s.rooms[roomID]
	if !exists {
		room = &roomState{}
		s.rooms[roomID] = room
	}
	return room
}

func (s *Server) cleanupRoomIfEmptyLocked(roomID string, room *roomState) {
	if room != nil && room.empty() {
		delete(s.rooms, roomID)
	}
}

func (s *Server) releaseActivePair(roomID string) {
	s.mu.Lock()
	defer s.mu.Unlock()

	s.activePairsTotal.Add(-1)
	room, exists := s.rooms[roomID]
	if !exists {
		return
	}
	if room.activePairs > 0 {
		room.activePairs--
	}
	s.cleanupRoomIfEmptyLocked(roomID, room)
}

func (s *Server) removeUnpairedConnection(roomID string, target *peerConn) {
	s.mu.Lock()
	defer s.mu.Unlock()

	room, exists := s.rooms[roomID]
	if !exists {
		return
	}

	if target.role == RoleMac {
		filtered := room.standbyMacs[:0]
		for _, candidate := range room.standbyMacs {
			if candidate != target {
				filtered = append(filtered, candidate)
			}
		}
		for i := len(filtered); i < len(room.standbyMacs); i++ {
			room.standbyMacs[i] = nil
		}
		room.standbyMacs = filtered
	} else {
		filtered := room.waitingPhones[:0]
		for _, wp := range room.waitingPhones {
			if wp.phone == target && !wp.claimed {
				wp.claimed = true
				continue
			}
			filtered = append(filtered, wp)
		}
		for i := len(filtered); i < len(room.waitingPhones); i++ {
			room.waitingPhones[i] = nil
		}
		room.waitingPhones = filtered
	}

	s.cleanupRoomIfEmptyLocked(roomID, room)
}

func (s *Server) admitMac(roomID string, mac *peerConn) {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		mac.closeFromServer(websocket.CloseGoingAway, ReasonServerShutdown, true, false)
		return
	}
	if mac.isClosing() {
		s.mu.Unlock()
		return
	}

	room := s.getOrCreateRoomLocked(roomID)

	// Pair immediately if a Phone is already waiting for a standby Mac in this room.
	for len(room.waitingPhones) > 0 {
		wp := room.waitingPhones[0]
		room.waitingPhones[0] = nil
		room.waitingPhones = room.waitingPhones[1:]
		if wp.claimed || wp.phone.isClosing() {
			wp.claimed = true
			continue
		}

		sess := newPairSession(s, roomID, mac, wp.phone)
		if !wp.phone.attachPair(sess, mac) {
			wp.claimed = true
			continue
		}
		if !mac.attachPair(sess, wp.phone) {
			// Mac closed concurrently; close waiting phone as peer disconnect.
			wp.claimed = true
			s.cleanupRoomIfEmptyLocked(roomID, room)
			s.mu.Unlock()
			wp.phone.closeFromServer(websocket.CloseNormalClosure, ReasonPeerClosed, false, false)
			close(wp.pairedCh)
			return
		}

		wp.claimed = true
		room.activePairs++
		s.activePairsTotal.Add(1)
		s.mu.Unlock()

		close(wp.pairedCh)
		go sess.begin()
		return
	}

	// Prune any standby Macs that have already entered closing state.
	aliveStandby := room.standbyMacs[:0]
	for _, candidate := range room.standbyMacs {
		if !candidate.isClosing() {
			aliveStandby = append(aliveStandby, candidate)
		}
	}
	for i := len(aliveStandby); i < len(room.standbyMacs); i++ {
		room.standbyMacs[i] = nil
	}
	room.standbyMacs = aliveStandby

	var evicted []*peerConn
	for len(room.standbyMacs) >= maxStandbyPerRoom {
		oldest := room.standbyMacs[0]
		room.standbyMacs[0] = nil
		room.standbyMacs = room.standbyMacs[1:]
		evicted = append(evicted, oldest)
	}

	room.standbyMacs = append(room.standbyMacs, mac)
	s.mu.Unlock()

	for _, oldMac := range evicted {
		oldMac.closeFromServer(CloseCodeRoomLimitReached, ReasonStandbyReplaced, false, false)
	}
}

func (s *Server) admitPhone(roomID string, phone *peerConn) {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		phone.closeFromServer(websocket.CloseGoingAway, ReasonServerShutdown, true, false)
		return
	}
	if phone.isClosing() {
		s.mu.Unlock()
		return
	}

	room := s.getOrCreateRoomLocked(roomID)

	// Prune any waiting phones that have already disconnected.
	aliveWaiting := room.waitingPhones[:0]
	for _, wp := range room.waitingPhones {
		if !wp.claimed && !wp.phone.isClosing() {
			aliveWaiting = append(aliveWaiting, wp)
		} else {
			wp.claimed = true
		}
	}
	for i := len(aliveWaiting); i < len(room.waitingPhones); i++ {
		room.waitingPhones[i] = nil
	}
	room.waitingPhones = aliveWaiting

	if room.activePairs+len(room.waitingPhones) >= maxActivePairsPerRoom {
		s.cleanupRoomIfEmptyLocked(roomID, room)
		s.mu.Unlock()
		phone.closeFromServer(CloseCodeRoomLimitReached, ReasonRoomLimitExceeded, false, false)
		return
	}

	// Pair with the latest (most recently connected) standby Mac if one is available.
	for len(room.standbyMacs) > 0 {
		lastIdx := len(room.standbyMacs) - 1
		mac := room.standbyMacs[lastIdx]
		room.standbyMacs[lastIdx] = nil
		room.standbyMacs = room.standbyMacs[:lastIdx]
		if mac.isClosing() {
			continue
		}

		sess := newPairSession(s, roomID, mac, phone)
		if !mac.attachPair(sess, phone) {
			continue
		}
		if !phone.attachPair(sess, mac) {
			s.cleanupRoomIfEmptyLocked(roomID, room)
			s.mu.Unlock()
			mac.closeFromServer(websocket.CloseNormalClosure, ReasonPeerClosed, false, false)
			return
		}

		room.activePairs++
		s.activePairsTotal.Add(1)
		s.mu.Unlock()

		go sess.begin()
		return
	}

	wp := &waitingPhone{
		phone:    phone,
		pairedCh: make(chan struct{}),
	}
	room.waitingPhones = append(room.waitingPhones, wp)
	s.mu.Unlock()

	timer := time.NewTimer(s.cfg.PairTimeout)
	defer timer.Stop()

	select {
	case <-wp.pairedCh:
		return
	case <-phone.closingCh:
		s.cancelWaitingPhone(roomID, wp)
		return
	case <-timer.C:
		if s.cancelWaitingPhone(roomID, wp) {
			phone.closeFromServer(CloseCodeMacOffline, ReasonPairTimeout, false, false)
		}
		return
	}
}

func (s *Server) cancelWaitingPhone(roomID string, target *waitingPhone) bool {
	s.mu.Lock()
	defer s.mu.Unlock()

	if target.claimed {
		return false
	}
	target.claimed = true

	room, exists := s.rooms[roomID]
	if !exists {
		return true
	}

	filtered := room.waitingPhones[:0]
	for _, wp := range room.waitingPhones {
		if wp != target {
			filtered = append(filtered, wp)
		}
	}
	for i := len(filtered); i < len(room.waitingPhones); i++ {
		room.waitingPhones[i] = nil
	}
	room.waitingPhones = filtered
	s.cleanupRoomIfEmptyLocked(roomID, room)
	return true
}

func normalizePathPrefix(prefix string) string {
	trimmed := strings.TrimSpace(prefix)
	trimmed = strings.TrimRight(trimmed, "/")
	if trimmed == "" {
		return ""
	}
	if !strings.HasPrefix(trimmed, "/") {
		return "/" + trimmed
	}
	return trimmed
}

func isValidRoomID(roomID string) bool {
	if len(roomID) != roomIDHexLength {
		return false
	}
	for i := 0; i < len(roomID); i++ {
		ch := roomID[i]
		isDigit := ch >= '0' && ch <= '9'
		isLowerHex := ch >= 'a' && ch <= 'f'
		if !isDigit && !isLowerHex {
			return false
		}
	}
	return true
}
