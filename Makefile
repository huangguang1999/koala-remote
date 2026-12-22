# Directory guard: every recipe below uses paths relative to the repository
# root, so refuse to run anywhere else. `make -C <repository>` still works
# because make sets CURDIR to that directory. The root is recognised by
# Package.swift and relay/go.mod both being present.
ifeq ($(wildcard Package.swift),)
  $(error Run make from the repository root (or use make -C <repository>); current directory: $(CURDIR))
else ifeq ($(wildcard relay/go.mod),)
  $(error Run make from the repository root (or use make -C <repository>); current directory: $(CURDIR))
endif

# Tools are looked up on PATH; no Homebrew path is hard-coded.
SWIFT      ?= swift
XCODEBUILD ?= xcodebuild
XCODEGEN   ?= xcodegen
GO         ?= go

# iOS simulator for test-ios, by name (not UDID), for example
# `make test-ios IOS_SIMULATOR="iPhone 17"`. Empty means pick one
# automatically, see IOS_SIMULATOR_PICK.
IOS_SIMULATOR ?=

# jq programs that read `xcrun simctl list devices available -j` and print
# "<udid> <name>" for one simulator, or nothing. test-ios passes the UDID to
# xcodebuild: a destination given only by name means the newest iOS version,
# so a simulator on an older runtime would not be found, and a name that
# exists on several runtimes would be ambiguous.
#
# ios_ver turns a runtime identifier into a version list for sorting, newest
# runtime first; a part that is not a number counts as 0.
IOS_JQ_VER := def ios_ver: sub(".*SimRuntime\\.iOS-"; "") | split("-") | map(tonumber? // 0);

# Automatic pick: the first available simulator whose name starts with
# "iPhone", on plain iOS runtimes, newest first. Device-specific runtimes,
# whose identifier ends in a device name, are skipped. Simulators with a
# custom name are left alone because they are usually set up for other work.
IOS_SIMULATOR_PICK := $(IOS_JQ_VER) .devices | to_entries \
	| map(select(.key | test("SimRuntime\\.iOS-[0-9]+(-[0-9]+)*$$"))) \
	| sort_by(.key | ios_ver) | reverse \
	| map(.value[] | select(.isAvailable and (.name | startswith("iPhone")))) \
	| first // empty \
	| "\(.udid) \(.name)"

# Lookup of IOS_SIMULATOR (passed as $$name): the available simulator with
# exactly that name, on the newest iOS runtime that has one.
IOS_SIMULATOR_FIND := $(IOS_JQ_VER) .devices | to_entries \
	| map(select(.key | test("SimRuntime\\.iOS-"))) \
	| sort_by(.key | ios_ver) | reverse \
	| map(.value[] | select(.isAvailable and .name == $$name)) \
	| first // empty \
	| "\(.udid) \(.name)"

# Build products go to a directory ignored by .gitignore, or outside the
# repository.
BUILD_DIR   := build
DERIVED_DIR := $(BUILD_DIR)/ios-derived
# test-ios writes its result bundle here; CI uploads it when tests fail.
IOS_RESULT_BUNDLE ?= $(BUILD_DIR)/ios-tests.xcresult
# build.sh resolves a relative OUT_DIR against the caller's directory; an
# absolute path keeps that obvious.
RELAY_OUT   := $(CURDIR)/relay/dist

# Repetitions for stress-mac and stress-relay.
N ?= 30

# Check that a tool is on PATH; if not, print a clear hint and exit non-zero.
#   $(1) tool, $(2) target, $(3) hint
define require_tool
	@command -v $(1) >/dev/null 2>&1 || { \
		echo "error: tool '$(1)' not found (target $(2))." >&2; \
		echo "hint: $(3)" >&2; \
		exit 1; \
	}
endef

# Check that N is a positive integer.
define require_count
	@case '$(N)' in \
		''|*[!0-9]*|0) echo "error: N must be a positive integer, got '$(N)'." >&2; exit 2 ;; \
	esac
endef

.DEFAULT_GOAL := help
.PHONY: help generate build-mac test-mac build-ios test-ios test-relay build-relay \
	test-scripts guards leak-scan stress-mac stress-relay check check-all clean

help:
	@echo "Koala development targets (run make from the repository root):"
	@echo ""
	@echo "  make help            Show this help (default target)"
	@echo "  make generate        Generate Koala.xcodeproj with xcodegen generate"
	@echo "  make build-mac       swift build (Mac SwiftPM package)"
	@echo "  make test-mac        swift test (Mac SwiftPM tests)"
	@echo "  make build-ios       Generate the project, then build the iOS app (unsigned, generic device)"
	@echo "  make test-ios        Generate the project, then run the iOS tests on a simulator;"
	@echo "                       IOS_SIMULATOR=<name> picks it, otherwise the first available"
	@echo "                       simulator named iPhone* on the newest iOS runtime is used"
	@echo "  make test-relay      Relay checks: gofmt -l, go vet for linux and darwin, go test -race"
	@echo "  make build-relay     Cross-compile the relay with relay/build.sh into relay/dist/,"
	@echo "                       including SHA256SUMS"
	@echo "  make test-scripts    Run the tests of the repository scripts (leak scanner, website build,"
	@echo "                       Mac release script dry runs; the last on macOS only)"
	@echo "  make guards          Source guard tests in scripts/guards: gofmt -l, go vet, go test"
	@echo "  make leak-scan       Export the committed HEAD to $(BUILD_DIR)/ and scan it for leaks;"
	@echo "                       uses the private denylist when present, generic rules otherwise"
	@echo "  make stress-mac      Repeat swift test --filter FILTER up to N times, stop at the first failure"
	@echo "  make stress-relay    go test -race -count=N -run RUN in relay/"
	@echo "  make check           build-mac, test-mac, build-ios, test-relay, test-scripts, guards"
	@echo "  make check-all       check, then test-ios"
	@echo "  make clean           Remove build products in $(BUILD_DIR)/ and relay/dist/"
	@echo ""
	@echo "Variables: IOS_SIMULATOR=<simulator name> (empty: automatic), VERSION=<relay version>,"
	@echo "           FILTER=<swift test filter>, RUN=<go test -run pattern>, N=<repetitions, default $(N)>"

generate:
	$(call require_tool,$(XCODEGEN),generate,install XcodeGen (brew install xcodegen) and make sure it is on PATH)
	$(XCODEGEN) generate

build-mac:
	$(call require_tool,$(SWIFT),build-mac,install Xcode or the Command Line Tools and make sure swift is on PATH)
	$(SWIFT) build

test-mac:
	$(call require_tool,$(SWIFT),test-mac,install Xcode or the Command Line Tools and make sure swift is on PATH)
	$(SWIFT) test

build-ios: generate
	$(call require_tool,$(XCODEBUILD),build-ios,install Xcode and make sure xcodebuild is on PATH)
	$(XCODEBUILD) build \
		-project Koala.xcodeproj \
		-scheme KoalaiOS \
		-destination 'generic/platform=iOS' \
		-derivedDataPath $(DERIVED_DIR) \
		CODE_SIGNING_ALLOWED=NO

# The simulator is resolved to a UDID first, see IOS_SIMULATOR_FIND. Without
# a usable simulator the target fails before building: for the automatic
# pick it lists the installed runtimes, because a missing iOS runtime is the
# usual cause.
test-ios: generate
	$(call require_tool,$(XCODEBUILD),test-ios,install Xcode and make sure xcodebuild is on PATH)
	$(call require_tool,jq,test-ios,install jq (brew install jq); macOS 15 and later include /usr/bin/jq)
	@set -e; \
	devices=$$(xcrun simctl list devices available -j); \
	if [ -n '$(IOS_SIMULATOR)' ]; then \
		picked=$$(printf '%s' "$$devices" | jq -r --arg name '$(IOS_SIMULATOR)' '$(IOS_SIMULATOR_FIND)'); \
		how='from IOS_SIMULATOR'; \
		if [ -z "$$picked" ]; then \
			echo "error: no available iOS simulator is named '$(IOS_SIMULATOR)'. Available simulators:" >&2; \
			xcrun simctl list devices available >&2 || true; \
			exit 1; \
		fi; \
	else \
		picked=$$(printf '%s' "$$devices" | jq -r '$(IOS_SIMULATOR_PICK)'); \
		how='picked automatically; pass IOS_SIMULATOR=<name> to choose'; \
		if [ -z "$$picked" ]; then \
			echo "error: no available iPhone simulator found. Installed simulator runtimes:" >&2; \
			xcrun simctl list runtimes >&2 || true; \
			echo "hint: install an iOS runtime (xcodebuild -downloadPlatform iOS), create an iPhone simulator, or pass IOS_SIMULATOR=<name>." >&2; \
			exit 1; \
		fi; \
	fi; \
	echo "test-ios: simulator '$${picked#* }' ($$how)"; \
	rm -rf '$(IOS_RESULT_BUNDLE)'; \
	$(XCODEBUILD) test \
		-project Koala.xcodeproj \
		-scheme KoalaiOS \
		-destination "platform=iOS Simulator,id=$${picked%% *}" \
		-derivedDataPath $(DERIVED_DIR) \
		-resultBundlePath '$(IOS_RESULT_BUNDLE)' \
		CODE_SIGNING_ALLOWED=NO

# Same checks as the linux-relay CI job. gofmt comes from the toolchain that
# `go` belongs to, so local and CI agree on the format. go vet runs for both
# deployment targets because files with build constraints (sockbuf_*_test.go)
# are only checked for the system they build on.
test-relay:
	$(call require_tool,$(GO),test-relay,install Go (version in relay/go.mod) and make sure go is on PATH)
	@set -e; cd relay; \
	gofmt_bin="$$($(GO) env GOROOT)/bin/gofmt"; \
	unformatted=$$("$$gofmt_bin" -l .); \
	if [ -n "$$unformatted" ]; then \
		echo "error: these relay files are not gofmt-formatted (run gofmt -w on them):" >&2; \
		echo "$$unformatted" >&2; \
		exit 1; \
	fi; \
	echo "gofmt -l: no unformatted files in relay/"
	cd relay && GOOS=linux $(GO) vet ./...
	cd relay && GOOS=darwin $(GO) vet ./...
	cd relay && $(GO) test -race ./...

build-relay:
	$(call require_tool,$(GO),build-relay,install Go (version in relay/go.mod) and make sure go is on PATH)
	OUT_DIR='$(RELAY_OUT)' GO_BIN='$(GO)' VERSION='$(VERSION)' ./relay/build.sh

test-scripts:
	bash scripts/tests/test-leak-scan.sh
	bash scripts/tests/test-website-build.sh
	bash scripts/tests/test-release-koala-mac-app.sh

# Source guard tests (scripts/guards/README.md): documents name files and
# tests that exist, the protocol and CLI references match the source, tests
# use reserved addresses only, the String Catalogs are complete and looked
# up, the iPhone privacy manifest matches the code, the website and the App
# Store text keep their rules, and the ratchets. Same checks as the guards CI
# job. -count=1 turns off the go test cache: it only notices changes to files
# inside the scripts/guards module, so after an edit elsewhere in the
# repository it would report an old pass.
guards:
	$(call require_tool,$(GO),guards,install Go (version in scripts/guards/go.mod) and make sure go is on PATH)
	@set -e; cd scripts/guards; \
	gofmt_bin="$$($(GO) env GOROOT)/bin/gofmt"; \
	unformatted=$$("$$gofmt_bin" -l .); \
	if [ -n "$$unformatted" ]; then \
	    echo "error: these guard files are not gofmt-formatted (run gofmt -w on them):" >&2; \
	    echo "$$unformatted" >&2; \
	    exit 1; \
	fi; \
	echo "gofmt -l: no unformatted files in scripts/guards/"
	cd scripts/guards && $(GO) vet ./...
	cd scripts/guards && $(GO) test -count=1 ./...

# Scans what would be published: the committed HEAD exported through
# scripts/export-public.sh, so uncommitted changes are not included. The
# private denylist (KOALA_LEAK_DENYLIST, default
# ~/.config/koala/leak-denylist.txt) is used when it is readable; it is never
# printed. The export is removed after a clean scan and kept for inspection
# after a failed one.
leak-scan:
	@set -e; \
	mkdir -p $(BUILD_DIR); \
	out=$$(mktemp -d "$(BUILD_DIR)/leak-scan.XXXXXX"); \
	denylist="$${KOALA_LEAK_DENYLIST:-$$HOME/.config/koala/leak-denylist.txt}"; \
	if [ -r "$$denylist" ]; then \
		flag=; \
		echo "leak-scan: private denylist found; running all rules on the committed HEAD"; \
	else \
		flag=--allow-missing-denylist; \
		echo "leak-scan: private denylist not found; generic rules only, on the committed HEAD"; \
	fi; \
	if scripts/export-public.sh $$flag "$$out" HEAD; then \
		rm -rf "$$out"; \
	else \
		status=$$?; \
		echo "leak-scan: export kept for inspection: $$out" >&2; \
		exit $$status; \
	fi

# Use these before calling a test flaky, and after fixing one: a test that
# passes N runs in a row is stable at the rate it was checked at.
# swift test exits 0 when the filter matches nothing, so the filter is checked
# against `swift test list` first (ios/Tests is not part of swift test).
stress-mac:
	$(call require_tool,$(SWIFT),stress-mac,install Xcode or the Command Line Tools and make sure swift is on PATH)
	@if [ -z '$(FILTER)' ]; then \
		echo "error: set FILTER, for example: make stress-mac FILTER=DisplaySourceSwitchTests N=30" >&2; exit 2; fi
	$(require_count)
	@if ! $(SWIFT) test list 2>/dev/null | grep -Eq -- '$(FILTER)'; then \
		echo "error: FILTER='$(FILTER)' matches no test in swift test list (iOS tests run with make test-ios)." >&2; exit 2; fi
	@i=1; \
	while [ $$i -le $(N) ]; do \
		echo "stress-mac: run $$i/$(N): swift test --filter '$(FILTER)'"; \
		if ! $(SWIFT) test --filter '$(FILTER)'; then \
			echo "stress-mac: failed on run $$i/$(N)" >&2; \
			exit 1; \
		fi; \
		i=$$((i + 1)); \
	done; \
	echo "stress-mac: passed $(N)/$(N) runs"

# go test exits 0 when -run matches nothing, so the pattern is checked with
# go test -list first.
stress-relay:
	$(call require_tool,$(GO),stress-relay,install Go (version in relay/go.mod) and make sure go is on PATH)
	@if [ -z '$(RUN)' ]; then \
		echo "error: set RUN, for example: make stress-relay RUN=TestStalledReceiverDoesNotGrowRelayBufferAndTimesOutWith4413 N=20" >&2; exit 2; fi
	$(require_count)
	@cd relay && if ! $(GO) test -list '$(RUN)' . | grep -Eq '^(Test|Example|Fuzz)'; then \
		echo "error: RUN='$(RUN)' matches no relay test." >&2; exit 2; fi
	cd relay && $(GO) test -race -count=$(N) -run '$(RUN)' ./...

check: build-mac test-mac build-ios test-relay test-scripts guards

check-all: check test-ios

clean:
	rm -rf $(BUILD_DIR) $(RELAY_OUT)
