package main

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
)

func TestRunServerVersionFlagPrintsInjectedVersion(t *testing.T) {
	original := version
	t.Cleanup(func() { version = original })
	version = "test-1.2.3"

	var stdout bytes.Buffer
	code := runServer([]string{"-version"}, &stdout)
	if code != 0 {
		t.Fatalf("runServer(-version) exit code = %d, want 0", code)
	}
	if got, want := strings.TrimSpace(stdout.String()), "test-1.2.3"; got != want {
		t.Fatalf("runServer(-version) output = %q, want %q", got, want)
	}
}

func TestDefaultVersionIsDev(t *testing.T) {
	// The package-level default is what a plain `go build` ships; the release
	// build overrides it with -ldflags "-X main.version=...".
	// Tests in this package never assign version except in t.Cleanup-guarded cases.
	if version != "dev" {
		t.Fatalf("default version = %q, want dev", version)
	}
}

func TestRunServerVersionFlagDoesNotStartServer(t *testing.T) {
	var stdout bytes.Buffer
	// A listen address that could never be bound proves -version returns
	// before the server starts.
	code := runServer([]string{"-version", "-listen", "invalid address"}, &stdout)
	if code != 0 {
		t.Fatalf("runServer(-version with bad listen addr) exit code = %d, want 0", code)
	}
}

func TestRunServerRejectsInvalidStartupConfig(t *testing.T) {
	var stdout bytes.Buffer
	code := runServer([]string{"-pair-timeout", "0s"}, &stdout)
	if code != 2 {
		t.Fatalf("runServer(invalid config) exit code = %d, want 2", code)
	}
	var entry SystemLogEntry
	if err := json.Unmarshal(bytes.TrimSpace(stdout.Bytes()), &entry); err != nil {
		t.Fatalf("parse log entry: %v (output %q)", err, stdout.String())
	}
	if entry.Event != "invalid_config" {
		t.Fatalf("event = %q, want invalid_config", entry.Event)
	}
}

func TestSystemLogEntryIncludesVersionWhenSet(t *testing.T) {
	entry := SystemLogEntry{
		Type:    "system",
		Level:   "info",
		Event:   "server_starting",
		Version: "v1.0.0",
	}
	encoded, err := json.Marshal(entry)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	var decoded map[string]any
	if err := json.Unmarshal(encoded, &decoded); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	if decoded["version"] != "v1.0.0" {
		t.Fatalf("version field = %v, want v1.0.0", decoded["version"])
	}

	withoutVersion, err := json.Marshal(SystemLogEntry{Type: "system", Event: "token_reloaded"})
	if err != nil {
		t.Fatalf("marshal without version: %v", err)
	}
	if strings.Contains(string(withoutVersion), `"version"`) {
		t.Fatalf("version must be omitted when empty: %s", withoutVersion)
	}
}
