package main

import (
	"errors"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
)

const (
	RoleMac   = "mac"
	RolePhone = "phone"

	CloseCodeMacOffline       = 4404
	CloseCodePayloadTooLarge  = 4413
	CloseCodeRoomLimitReached = 4429

	ReasonClientClosed      = "client_closed"
	ReasonPeerClosed        = "peer_closed"
	ReasonPairTimeout       = "pair_timeout"
	ReasonRoomLimitExceeded = "room_limit_exceeded"
	ReasonStandbyReplaced   = "standby_replaced"
	ReasonDataBeforePaired  = "data_before_paired"
	ReasonMessageTooLarge   = "message_too_large"
	ReasonBacklogExceeded   = "backlog_exceeded"
	ReasonWriteTimeout      = "write_timeout"
	ReasonKeepaliveTimeout  = "keepalive_timeout"
	ReasonIOError           = "io_error"
	ReasonServerShutdown    = "server_shutdown"

	closeFlushTimeout  = 500 * time.Millisecond
	closeHandshakeWait = 150 * time.Millisecond
	maxCloseDrainBytes = 8 << 20
)

var (
	pairedControlMessage = []byte(`{"type":"paired","v":1}`)

	errBacklogExceeded = errors.New("outbound backlog exceeded")
	errWriteTimeout    = errors.New("outbound write timed out")
	errPeerClosing     = errors.New("peer connection closing")
)

type closeWriter interface {
	CloseWrite() error
}

// peerConn manages a single upgraded WebSocket connection (Mac or Phone).
// Forwarding is strictly synchronous (read one message, write it completely to
// the paired peer, then read the next message) so TCP backpressure propagates
// end-to-end without buffering frames inside the relay process.
type peerConn struct {
	ws              *websocket.Conn
	roomID          string
	role            string
	remoteIP        string
	startTime       time.Time
	maxMessageBytes int64
	maxBacklogBytes int64
	writeTimeout    time.Duration
	pingInterval    time.Duration
	pongTimeout     time.Duration
	logger          *Logger
	stats           *StatsCollector

	onUnpairedClose func(*peerConn)

	stateMu          sync.Mutex
	session          *pairSession
	peer             *peerConn
	closing          bool
	closeCode        int
	closeReason      string
	sendCloseFrame   bool
	drainUnreadInput bool
	writeTimedOut    bool

	// writeMu serializes data frame writes and SetWriteDeadline on ws.
	writeMu sync.Mutex

	closingCh      chan struct{}
	pingExitedCh   chan struct{}
	readerExitedCh chan struct{}
	doneCh         chan struct{}

	// pendingBytes tracks in-flight payload bytes currently being written to this peer.
	pendingBytes atomic.Int64
	bytesIn      atomic.Int64
	bytesOut     atomic.Int64
}

func newPeerConn(
	ws *websocket.Conn,
	roomID string,
	role string,
	remoteIP string,
	cfg Config,
	logger *Logger,
	stats *StatsCollector,
	onUnpairedClose func(*peerConn),
) *peerConn {
	return &peerConn{
		ws:              ws,
		roomID:          roomID,
		role:            role,
		remoteIP:        remoteIP,
		startTime:       time.Now(),
		maxMessageBytes: cfg.MaxMessageBytes,
		maxBacklogBytes: cfg.MaxBacklogBytes,
		writeTimeout:    cfg.WriteTimeout,
		pingInterval:    cfg.PingInterval,
		pongTimeout:     cfg.PongTimeout,
		logger:          logger,
		stats:           stats,
		onUnpairedClose: onUnpairedClose,
		closingCh:       make(chan struct{}),
		pingExitedCh:    make(chan struct{}),
		readerExitedCh:  make(chan struct{}),
		doneCh:          make(chan struct{}),
	}
}

func (pc *peerConn) start() {
	_ = pc.ws.SetWriteDeadline(time.Time{})
	if pc.pongTimeout > 0 {
		_ = pc.ws.SetReadDeadline(time.Now().Add(pc.pongTimeout))
		pc.ws.SetPongHandler(func(string) error {
			return pc.ws.SetReadDeadline(time.Now().Add(pc.pongTimeout))
		})
	}

	go pc.readLoop()
	go pc.pingLoop()
}

func (pc *peerConn) isClosing() bool {
	pc.stateMu.Lock()
	closing := pc.closing
	pc.stateMu.Unlock()
	return closing
}

func (pc *peerConn) attachPair(sess *pairSession, peer *peerConn) bool {
	pc.stateMu.Lock()
	defer pc.stateMu.Unlock()
	if pc.closing || pc.session != nil {
		return false
	}
	pc.session = sess
	pc.peer = peer
	return true
}

func (pc *peerConn) writePairedNotification() error {
	pc.writeMu.Lock()
	defer pc.writeMu.Unlock()

	if pc.isClosing() {
		return errPeerClosing
	}
	if pc.writeTimeout > 0 {
		_ = pc.ws.SetWriteDeadline(time.Now().Add(pc.writeTimeout))
	} else {
		_ = pc.ws.SetWriteDeadline(time.Time{})
	}
	err := pc.ws.WriteMessage(websocket.TextMessage, pairedControlMessage)
	if err != nil {
		var netErr net.Error
		if errors.As(err, &netErr) && netErr.Timeout() {
			pc.markWriteTimedOut()
		}
		return err
	}
	return nil
}

// writeForwardedBinary synchronously writes one binary message to this peer.
// It enforces both the hard backlog byte cap and the per-write deadline.
func (pc *peerConn) writeForwardedBinary(payload []byte) error {
	size := int64(len(payload))
	pending := pc.pendingBytes.Add(size)
	defer pc.pendingBytes.Add(-size)

	if pc.maxBacklogBytes > 0 && pending > pc.maxBacklogBytes {
		return errBacklogExceeded
	}

	pc.writeMu.Lock()
	defer pc.writeMu.Unlock()

	if pc.isClosing() {
		return errPeerClosing
	}

	if pc.writeTimeout > 0 {
		_ = pc.ws.SetWriteDeadline(time.Now().Add(pc.writeTimeout))
	} else {
		_ = pc.ws.SetWriteDeadline(time.Time{})
	}

	err := pc.ws.WriteMessage(websocket.BinaryMessage, payload)
	if err != nil {
		// If this connection began closing while WriteMessage was blocked, treat it
		// as a normal close abort rather than a slow-receiver 4413 write timeout.
		if pc.isClosing() {
			return errPeerClosing
		}
		var netErr net.Error
		if errors.As(err, &netErr) && netErr.Timeout() {
			pc.markWriteTimedOut()
			return errWriteTimeout
		}
		return err
	}

	if size > 0 {
		pc.bytesOut.Add(size)
		if pc.stats != nil {
			pc.stats.RecordForwardedBytes(pc.role, size)
		}
	}
	return nil
}

func (pc *peerConn) writePing() error {
	pc.writeMu.Lock()
	defer pc.writeMu.Unlock()

	if pc.isClosing() {
		return errPeerClosing
	}

	timeout := pc.writeTimeout
	if timeout <= 0 {
		timeout = 30 * time.Second
	}
	err := pc.ws.WriteControl(
		websocket.PingMessage,
		nil,
		time.Now().Add(timeout),
	)
	if err != nil {
		if pc.isClosing() {
			return errPeerClosing
		}
		var netErr net.Error
		if errors.As(err, &netErr) && netErr.Timeout() {
			pc.markWriteTimedOut()
			return errWriteTimeout
		}
		return err
	}
	return nil
}

func (pc *peerConn) markWriteTimedOut() {
	pc.stateMu.Lock()
	pc.writeTimedOut = true
	pc.stateMu.Unlock()
}

func (pc *peerConn) initiateClose(
	code int,
	reason string,
	sendCloseFrame bool,
	abortInFlightWrite bool,
	drainUnreadInput bool,
) *pairSession {
	pc.stateMu.Lock()
	if pc.closing {
		sess := pc.session
		pc.stateMu.Unlock()
		return sess
	}
	pc.closing = true
	pc.closeCode = code
	pc.closeReason = reason
	pc.sendCloseFrame = sendCloseFrame
	pc.drainUnreadInput = drainUnreadInput
	sess := pc.session
	close(pc.closingCh)
	pc.stateMu.Unlock()

	if abortInFlightWrite {
		if underlying := pc.ws.UnderlyingConn(); underlying != nil {
			_ = underlying.SetWriteDeadline(time.Now())
		}
	}

	if sess == nil && pc.onUnpairedClose != nil {
		pc.onUnpairedClose(pc)
	}

	go pc.finalize()
	return sess
}

func (pc *peerConn) closeFromServer(
	code int,
	reason string,
	abortInFlightWrite bool,
	drainUnreadInput bool,
) {
	pc.initiateClose(code, reason, true, abortInFlightWrite, drainUnreadInput)
}

func (pc *peerConn) finalize() {
	defer close(pc.doneCh)

	// Bound any currently running data or ping write on the underlying socket
	// FIRST so pingExitedCh and writeMu never wait the full 30s writeTimeout.
	closeDeadline := time.Now().Add(closeFlushTimeout)
	if underlying := pc.ws.UnderlyingConn(); underlying != nil {
		_ = underlying.SetWriteDeadline(closeDeadline)
	}
	stopEnforce := make(chan struct{})
	go func() {
		timer := time.NewTimer(20 * time.Millisecond)
		defer timer.Stop()
		select {
		case <-stopEnforce:
		case <-timer.C:
			if underlying := pc.ws.UnderlyingConn(); underlying != nil {
				_ = underlying.SetWriteDeadline(closeDeadline)
			}
		}
	}()

	// Wait for pingLoop to stop so no further Ping control frames are sent.
	<-pc.pingExitedCh

	pc.writeMu.Lock()
	close(stopEnforce)

	pc.stateMu.Lock()
	code := pc.closeCode
	reason := pc.closeReason
	sendClose := pc.sendCloseFrame
	drainUnread := pc.drainUnreadInput
	timedOut := pc.writeTimedOut
	pc.stateMu.Unlock()

	if sendClose && !timedOut && isWireCloseCode(code) {
		if underlying := pc.ws.UnderlyingConn(); underlying != nil {
			_ = underlying.SetWriteDeadline(time.Now().Add(closeFlushTimeout))
		}
		_ = pc.ws.WriteControl(
			websocket.CloseMessage,
			websocket.FormatCloseMessage(code, ""),
			time.Now().Add(closeFlushTimeout),
		)
		if cw, ok := pc.ws.UnderlyingConn().(closeWriter); ok {
			_ = cw.CloseWrite()
		}
	}
	pc.writeMu.Unlock()

	// Unblock readLoop promptly if it is waiting in NextReader.
	_ = pc.ws.SetReadDeadline(time.Now().Add(closeHandshakeWait))
	<-pc.readerExitedCh

	if drainUnread {
		if underlying := pc.ws.UnderlyingConn(); underlying != nil {
			_ = underlying.SetReadDeadline(time.Now().Add(closeHandshakeWait))
			_, _ = io.Copy(io.Discard, io.LimitReader(underlying, maxCloseDrainBytes))
		}
	}

	_ = pc.ws.Close()

	if pc.logger != nil {
		pc.logger.LogConnection(
			pc.roomID,
			pc.role,
			pc.remoteIP,
			pc.startTime,
			time.Now(),
			pc.bytesIn.Load(),
			pc.bytesOut.Load(),
			code,
			reason,
		)
	}
}

func (pc *peerConn) readLoop() {
	defer close(pc.readerExitedCh)

	for {
		messageType, reader, err := pc.ws.NextReader()
		if err != nil {
			pc.handleReadError(err)
			return
		}
		if pc.pongTimeout > 0 {
			_ = pc.ws.SetReadDeadline(time.Now().Add(pc.pongTimeout))
		}

		payload, tooLarge, readErr := readBoundedMessage(reader, pc.maxMessageBytes)
		if readErr != nil {
			pc.handleReadError(readErr)
			return
		}
		if tooLarge {
			pc.handleOversizedMessage()
			return
		}

		// Text messages are reserved for control only and are never forwarded.
		if messageType != websocket.BinaryMessage {
			continue
		}

		pc.stateMu.Lock()
		sess := pc.session
		peer := pc.peer
		closing := pc.closing
		pc.stateMu.Unlock()

		if closing {
			return
		}
		if sess == nil || peer == nil {
			pc.closeFromServer(websocket.ClosePolicyViolation, ReasonDataBeforePaired, false, true)
			return
		}

		// Wait until both peers have received the {"type":"paired","v":1} text message.
		select {
		case <-sess.readyCh:
		case <-pc.closingCh:
			return
		}

		pc.bytesIn.Add(int64(len(payload)))
		if err := peer.writeForwardedBinary(payload); err != nil {
			switch {
			case errors.Is(err, errBacklogExceeded):
				sess.closeBoth(CloseCodePayloadTooLarge, ReasonBacklogExceeded, pc)
			case errors.Is(err, errWriteTimeout):
				sess.closeBoth(CloseCodePayloadTooLarge, ReasonWriteTimeout, pc)
			case errors.Is(err, errPeerClosing):
				// Peer is already closing; teardown is already coordinated.
			default:
				sess.onPeerWriteFailed(peer)
			}
			return
		}
	}
}

func (pc *peerConn) handleOversizedMessage() {
	pc.stateMu.Lock()
	sess := pc.session
	pc.stateMu.Unlock()

	if sess != nil {
		sess.closeBoth(CloseCodePayloadTooLarge, ReasonMessageTooLarge, pc)
		return
	}
	pc.closeFromServer(CloseCodePayloadTooLarge, ReasonMessageTooLarge, true, true)
}

func (pc *peerConn) handleReadError(err error) {
	var closeErr *websocket.CloseError
	if errors.As(err, &closeErr) {
		// gorilla/websocket's default CloseHandler already echoed the Close frame.
		sess := pc.initiateClose(closeErr.Code, ReasonClientClosed, false, true, false)
		if sess != nil {
			sess.onPeerDisconnected(pc)
		}
		return
	}

	var netErr net.Error
	if errors.As(err, &netErr) && netErr.Timeout() {
		sess := pc.initiateClose(websocket.CloseGoingAway, ReasonKeepaliveTimeout, true, true, false)
		if sess != nil {
			sess.onPeerDisconnected(pc)
		}
		return
	}

	reason := ReasonIOError
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
		reason = ReasonClientClosed
	}
	sess := pc.initiateClose(websocket.CloseAbnormalClosure, reason, false, true, false)
	if sess != nil {
		sess.onPeerDisconnected(pc)
	}
}

func (pc *peerConn) pingLoop() {
	defer close(pc.pingExitedCh)

	if pc.pingInterval <= 0 {
		<-pc.closingCh
		return
	}

	ticker := time.NewTicker(pc.pingInterval)
	defer ticker.Stop()

	for {
		select {
		case <-pc.closingCh:
			return
		case <-ticker.C:
			err := pc.writePing()
			if err != nil {
				if errors.Is(err, errPeerClosing) {
					return
				}
				if errors.Is(err, errWriteTimeout) {
					pc.stateMu.Lock()
					sess := pc.session
					pc.stateMu.Unlock()
					if sess != nil {
						sess.closeBoth(CloseCodePayloadTooLarge, ReasonWriteTimeout, nil)
					} else {
						pc.initiateClose(websocket.CloseGoingAway, ReasonWriteTimeout, false, true, false)
					}
					return
				}
				sess := pc.initiateClose(websocket.CloseAbnormalClosure, ReasonIOError, false, true, false)
				if sess != nil {
					sess.onPeerDisconnected(pc)
				}
				return
			}
		}
	}
}

// readBoundedMessage reads up to limit+1 bytes from reader.
// If the message contains more than limit bytes, tooLarge is true.
func readBoundedMessage(reader io.Reader, limit int64) ([]byte, bool, error) {
	if limit <= 0 {
		data, err := io.ReadAll(reader)
		return data, false, err
	}
	limited := io.LimitReader(reader, limit+1)
	data, err := io.ReadAll(limited)
	if err != nil {
		return nil, false, err
	}
	if int64(len(data)) > limit {
		return nil, true, nil
	}
	return data, false, nil
}

func isWireCloseCode(code int) bool {
	if code >= 3000 && code <= 4999 {
		return true
	}
	switch code {
	case websocket.CloseNormalClosure,
		websocket.CloseGoingAway,
		websocket.CloseProtocolError,
		websocket.CloseUnsupportedData,
		websocket.CloseInvalidFramePayloadData,
		websocket.ClosePolicyViolation,
		websocket.CloseMessageTooBig,
		websocket.CloseMandatoryExtension,
		websocket.CloseInternalServerErr:
		return true
	default:
		return false
	}
}
