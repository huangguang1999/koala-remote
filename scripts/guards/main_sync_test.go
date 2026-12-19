package guards

import (
	"regexp"
	"strings"
	"testing"
)

// Guard g (ratchet): DispatchQueue.main.sync blocks the calling thread until
// the main queue runs the block. Called while holding a lock or from a serial
// queue that the main thread waits on, it deadlocks; stopping the server and
// reconnecting in the background have each deadlocked the main thread this
// way (docs/code-standards.md, Concurrency). Each Swift file under Sources/,
// ios/ and mac/ may call it at most as often as testdata/main-sync.txt
// records; the counts only go down.
//
// Comments and the contents of string literals are not counted.
var mainSyncRules = []ratchetRule{
	{
		name: "main-sync",
		re:   regexp.MustCompile(`\bDispatchQueue\s*\.\s*main\s*\.\s*sync\b`),
		fix:  "hop to the main actor asynchronously (Task { @MainActor in … } or DispatchQueue.main.async) and wait for the result without blocking; if a synchronous wait is unavoidable, add a comment that says why it cannot deadlock (docs/code-standards.md, Concurrency).",
	},
}

func TestMainQueueSyncCallsOnlyGoDown(t *testing.T) {
	root := repoRoot(t)
	var files []string
	for _, dir := range []string{"Sources", "ios", "mac"} {
		files = append(files, walkRepoFiles(t, root, dir, func(rel string) bool { return strings.HasSuffix(rel, ".swift") })...)
	}
	checkRatchet(t, root, "main-sync.txt", files, mainSyncRules)
}

func TestMainSyncRuleSamples(t *testing.T) {
	cases := map[string]bool{
		`DispatchQueue.main.sync { work() }`:          true,
		`DispatchQueue.main.sync(execute: work)`:      true,
		`DispatchQueue.main.async { work() }`:         false,
		`DispatchQueue.main.asyncAndWait { work() }`:  false,
		`queue.sync { DispatchQueue.main.async {} }`:  false,
		`// DispatchQueue.main.sync is not used here`: false,
		`log("DispatchQueue.main.sync")`:              false,
	}
	for src, want := range cases {
		if got := mainSyncRules[0].re.MatchString(lexSwift("sample.swift", src).Code); got != want {
			t.Errorf("%q: matched = %v, want %v", src, got, want)
		}
	}
}
