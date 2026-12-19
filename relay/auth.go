package main

import (
	"bufio"
	"crypto/sha256"
	"crypto/subtle"
	"fmt"
	"net/http"
	"os"
	"strings"
	"sync/atomic"
)

type tokenSnapshot struct {
	enabled bool
	digests [][sha256.Size]byte
}

// TokenStore manages bearer token verification and SIGHUP file reloading.
// Only SHA-256 digests of configured tokens are retained in memory.
type TokenStore struct {
	filePath string
	current  atomic.Pointer[tokenSnapshot]
}

// NewTokenStore creates a TokenStore. When filePath is empty, authentication
// is disabled (open relay mode). When filePath is non-empty, tokens are loaded
// immediately from disk (one token per line; empty lines and '#' comments ignored).
func NewTokenStore(filePath string) (*TokenStore, int, error) {
	store := &TokenStore{
		filePath: strings.TrimSpace(filePath),
	}
	if store.filePath == "" {
		store.current.Store(&tokenSnapshot{enabled: false})
		return store, 0, nil
	}
	count, err := store.Reload()
	if err != nil {
		return nil, 0, err
	}
	return store, count, nil
}

func (s *TokenStore) Enabled() bool {
	if s == nil {
		return false
	}
	snap := s.current.Load()
	return snap != nil && snap.enabled
}

// Reload re-reads the configured token file and atomically swaps the active
// token list. If reading fails, the previous snapshot remains active.
func (s *TokenStore) Reload() (int, error) {
	if s == nil || s.filePath == "" {
		return 0, nil
	}

	file, err := os.Open(s.filePath)
	if err != nil {
		return 0, fmt.Errorf("open token file: %w", err)
	}
	defer file.Close()

	var digests [][sha256.Size]byte
	scanner := bufio.NewScanner(file)
	// Support long token lines up to 64 KiB without failing unnecessarily.
	scanner.Buffer(make([]byte, 0, 4096), 64*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		digests = append(digests, sha256.Sum256([]byte(line)))
	}
	if err := scanner.Err(); err != nil {
		return 0, fmt.Errorf("read token file: %w", err)
	}

	s.current.Store(&tokenSnapshot{
		enabled: true,
		digests: digests,
	})
	return len(digests), nil
}

// VerifyToken checks a bearer token in constant time across all configured tokens.
func (s *TokenStore) VerifyToken(candidate string) bool {
	if s == nil {
		return true
	}
	snap := s.current.Load()
	if snap == nil || !snap.enabled {
		return true
	}
	if candidate == "" || len(snap.digests) == 0 {
		return false
	}

	candidateDigest := sha256.Sum256([]byte(candidate))
	matched := 0
	for i := range snap.digests {
		matched |= subtle.ConstantTimeCompare(candidateDigest[:], snap.digests[i][:])
	}
	return matched == 1
}

// VerifyRequest validates the HTTP Authorization: Bearer <token> header.
func (s *TokenStore) VerifyRequest(request *http.Request) bool {
	if !s.Enabled() {
		return true
	}
	header := strings.TrimSpace(request.Header.Get("Authorization"))
	if header == "" {
		return false
	}
	scheme, credentials, found := strings.Cut(header, " ")
	if !found || !strings.EqualFold(scheme, "Bearer") {
		return false
	}
	token := strings.TrimSpace(credentials)
	if token == "" {
		return false
	}
	return s.VerifyToken(token)
}
