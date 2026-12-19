package main

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Logger writes one JSON object per line in a concurrency-safe manner.
// It never logs bearer tokens, full room identifiers, or forwarded payloads.
type Logger struct {
	mu     sync.Mutex
	writer io.Writer
}

func NewLogger(writer io.Writer) *Logger {
	return &Logger{writer: writer}
}

func (l *Logger) writeEntry(entry any) {
	if l == nil || l.writer == nil {
		return
	}
	encoded, err := json.Marshal(entry)
	if err != nil {
		return
	}
	encoded = append(encoded, '\n')
	l.mu.Lock()
	_, _ = l.writer.Write(encoded)
	l.mu.Unlock()
}

// SystemLogEntry records server lifecycle and operational warnings/errors.
type SystemLogEntry struct {
	Type    string `json:"type"`
	Level   string `json:"level"`
	Time    string `json:"time"`
	Event   string `json:"event"`
	Message string `json:"message,omitempty"`
	Listen  string `json:"listen,omitempty"`
	Prefix  string `json:"path_prefix,omitempty"`
	Tokens  int    `json:"token_count,omitempty"`
	Version string `json:"version,omitempty"`
}

func (l *Logger) LogSystem(level, event, message string) {
	l.writeEntry(SystemLogEntry{
		Type:    "system",
		Level:   level,
		Time:    time.Now().UTC().Format(time.RFC3339),
		Event:   event,
		Message: message,
	})
}

func (l *Logger) LogEntry(entry any) {
	l.writeEntry(entry)
}

// ConnectionLogEntry records metadata for a completed WebSocket connection.
// Only the first 8 characters of the room identifier are recorded.
type ConnectionLogEntry struct {
	Type        string `json:"type"`
	Room        string `json:"room"`
	Role        string `json:"role"`
	RemoteIP    string `json:"remote_ip"`
	StartTime   string `json:"start_time"`
	EndTime     string `json:"end_time"`
	BytesIn     int64  `json:"bytes_in"`
	BytesOut    int64  `json:"bytes_out"`
	CloseCode   int    `json:"close_code"`
	CloseReason string `json:"close_reason"`
}

func (l *Logger) LogConnection(
	roomID string,
	role string,
	remoteIP string,
	startTime time.Time,
	endTime time.Time,
	bytesIn int64,
	bytesOut int64,
	closeCode int,
	closeReason string,
) {
	roomPrefix := roomID
	if len(roomPrefix) > 8 {
		roomPrefix = roomPrefix[:8]
	}
	l.writeEntry(ConnectionLogEntry{
		Type:        "connection",
		Room:        roomPrefix,
		Role:        role,
		RemoteIP:    remoteIP,
		StartTime:   startTime.UTC().Format(time.RFC3339),
		EndTime:     endTime.UTC().Format(time.RFC3339),
		BytesIn:     bytesIn,
		BytesOut:    bytesOut,
		CloseCode:   closeCode,
		CloseReason: closeReason,
	})
}

// StatsLogEntry records periodic traffic and pairing totals.
type StatsLogEntry struct {
	Type                 string `json:"type"`
	Time                 string `json:"time"`
	WindowSeconds        int64  `json:"window_seconds"`
	PairedCount          int64  `json:"paired_count"`
	MacToPhoneBytes      int64  `json:"mac_to_phone_bytes"`
	PhoneToMacBytes      int64  `json:"phone_to_mac_bytes"`
	TotalBytes           int64  `json:"total_bytes"`
	CumulativePairs      int64  `json:"cumulative_pairs"`
	CumulativeTotalBytes int64  `json:"cumulative_total_bytes"`
	ActivePairs          int64  `json:"active_pairs"`
}

// StatsCollector aggregates pairing counts and forwarded payload byte totals.
type StatsCollector struct {
	intervalPairs           atomic.Int64
	intervalMacToPhoneBytes atomic.Int64
	intervalPhoneToMacBytes atomic.Int64

	cumulativePairs atomic.Int64
	cumulativeBytes atomic.Int64
}

func NewStatsCollector() *StatsCollector {
	return &StatsCollector{}
}

func (s *StatsCollector) RecordPairStarted() {
	s.intervalPairs.Add(1)
	s.cumulativePairs.Add(1)
}

// RecordForwardedBytes records payload bytes delivered to destinationRole.
func (s *StatsCollector) RecordForwardedBytes(destinationRole string, count int64) {
	if count <= 0 {
		return
	}
	if destinationRole == RolePhone {
		s.intervalMacToPhoneBytes.Add(count)
	} else {
		s.intervalPhoneToMacBytes.Add(count)
	}
	s.cumulativeBytes.Add(count)
}

func (s *StatsCollector) FlushSnapshot(window time.Duration, activePairs int64) StatsLogEntry {
	pairs := s.intervalPairs.Swap(0)
	macToPhone := s.intervalMacToPhoneBytes.Swap(0)
	phoneToMac := s.intervalPhoneToMacBytes.Swap(0)
	return StatsLogEntry{
		Type:                 "stats",
		Time:                 time.Now().UTC().Format(time.RFC3339),
		WindowSeconds:        int64(window.Seconds()),
		PairedCount:          pairs,
		MacToPhoneBytes:      macToPhone,
		PhoneToMacBytes:      phoneToMac,
		TotalBytes:           macToPhone + phoneToMac,
		CumulativePairs:      s.cumulativePairs.Load(),
		CumulativeTotalBytes: s.cumulativeBytes.Load(),
		ActivePairs:          activePairs,
	}
}

func (s *StatsCollector) RunLoop(
	ctx context.Context,
	interval time.Duration,
	logger *Logger,
	activePairsFn func() int64,
) {
	if interval <= 0 {
		return
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			var active int64
			if activePairsFn != nil {
				active = activePairsFn()
			}
			snapshot := s.FlushSnapshot(interval, active)
			logger.LogEntry(snapshot)
		}
	}
}

// extractClientIP returns the peer IP address.
// X-Forwarded-For is trusted (taking its first comma-separated IP) ONLY when
// the direct TCP request originates from 127.0.0.1.
func extractClientIP(request *http.Request) string {
	directHost := strings.TrimSpace(request.RemoteAddr)
	if host, _, err := net.SplitHostPort(directHost); err == nil {
		directHost = host
	}

	if directHost == "127.0.0.1" {
		forwarded := request.Header.Get("X-Forwarded-For")
		if forwarded != "" {
			firstPart, _, _ := strings.Cut(forwarded, ",")
			candidate := strings.TrimSpace(firstPart)
			if parsed := net.ParseIP(candidate); parsed != nil {
				return parsed.String()
			}
			if host, _, err := net.SplitHostPort(candidate); err == nil {
				if parsed := net.ParseIP(host); parsed != nil {
					return parsed.String()
				}
			}
		}
	}

	if parsed := net.ParseIP(directHost); parsed != nil {
		return parsed.String()
	}
	return directHost
}
