package guards

import (
	"regexp"
	"sort"
	"strings"
	"testing"
)

// From protocol 9 the Mac sends a ProtocolReason with each of eight result
// messages, and the phone shows the reason in its own language. The text
// field of the payload (message, failureReason or unavailableReason) only
// carries the reason's Chinese text for phones before protocol 9. A result
// built with that text and no reason reaches every phone in Chinese, so
// TestResultMessagesCarryAReason counts, in the Swift files under Sources/,
// the constructions of the eight payloads that pass a text and no reason:
//
//   - result-text-without-reason: a call of AuthenticationResultPayload,
//     MoveWindowResponsePayload, ActivateApplicationResponsePayload,
//     ClipboardPasteResultPayload, UnlockMacResponsePayload,
//     DisplaySourceSelectionResultPayload, FileTransferResultPayload or
//     FileTransferListResultPayload, or a .init(…) written directly inside
//     the message case that carries one (.fileTransferResult(.init(…))), with
//     a message:, failureReason: or unavailableReason: argument and no
//     reason: argument. A text that is a string literal without Chinese and
//     without interpolation ("OK", "") is allowed: it is not a reason.
//     Constructions in the body of a func decode are skipped; they read the
//     fields from the wire.
//
// What the rule does not see: a payload built with .init(…) whose type comes
// from the context (return .init(…), let p: T = .init(…)), and a text field
// assigned after construction (payload.message = …). Neither form exists
// under Sources/ today.

var (
	resultPayloadConstructionRe = regexp.MustCompile(`\b(?:AuthenticationResultPayload|MoveWindowResponsePayload|ActivateApplicationResponsePayload|ClipboardPasteResultPayload|UnlockMacResponsePayload|DisplaySourceSelectionResultPayload|FileTransferResultPayload|FileTransferListResultPayload)\s*\(|\.\s*(?:authenticationResult|moveWindowResponse|activateApplicationResponse|clipboardPasteResult|unlockMacResponse|displaySourceSelectionResult|fileTransferResult|fileTransferListResult)\s*\(\s*\.\s*init\s*\(`)
	decodeFuncRe                = regexp.MustCompile(`\bfunc\s+decode\b[^{]*\{`)
	resultTextLabels            = map[string]bool{"message": true, "failureReason": true, "unavailableReason": true}
)

// splitArguments splits an argument list at the commas that are not inside
// parentheses, brackets or braces. Unlike splitParameters it does not treat
// '<' and '>' as brackets, because an argument may compare values.
func splitArguments(s string) []string {
	var parts []string
	depth, start := 0, 0
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '(', '[', '{':
			depth++
		case ')', ']', '}':
			depth--
		case ',':
			if depth == 0 {
				parts = append(parts, s[start:i])
				start = i + 1
			}
		}
	}
	return append(parts, s[start:])
}

// plainLiteralAt reports whether the code from start to end is exactly one
// string literal with no interpolation and no Chinese text.
func plainLiteralAt(sf *swiftFile, start, end int) bool {
	for _, lit := range sf.Literals {
		if lit.Start == start && lit.End == end {
			return lit.Interpolations == 0 && !hasHan(lit.Text())
		}
	}
	return false
}

// resultTextWithoutReason returns the offsets of the constructions in sf of a
// result payload that pass a text and no reason.
func resultTextWithoutReason(sf *swiftFile) []int {
	code := sf.Code
	type span struct{ start, end int }
	var decodeBodies []span
	for _, m := range decodeFuncRe.FindAllStringIndex(code, -1) {
		decodeBodies = append(decodeBodies, span{m[1] - 1, matchingBrace(code, m[1]-1)})
	}
	var offsets []int
	for _, m := range resultPayloadConstructionRe.FindAllStringIndex(code, -1) {
		inDecode := false
		for _, b := range decodeBodies {
			if m[0] > b.start && m[0] < b.end {
				inDecode = true
			}
		}
		if inDecode {
			continue
		}
		open := m[1] - 1
		closeParen := matchingParen(code, open)
		hasReason, hasText := false, false
		pos := open + 1
		for _, arg := range splitArguments(code[open+1 : closeParen]) {
			argStart := pos
			pos += len(arg) + 1
			trimmed := strings.TrimLeft(arg, " \t\r\n")
			label := argLabelRe.FindStringSubmatch(trimmed)
			if label == nil {
				continue
			}
			switch {
			case label[1] == "reason":
				hasReason = true
			case resultTextLabels[label[1]]:
				valueStart := argStart + (len(arg) - len(trimmed)) + len(label[0])
				valueEnd := argStart + len(strings.TrimRight(arg, " \t\r\n"))
				if !plainLiteralAt(sf, valueStart, valueEnd) {
					hasText = true
				}
			}
		}
		if hasText && !hasReason {
			offsets = append(offsets, m[0])
		}
	}
	return offsets
}

func TestResultMessagesCarryAReason(t *testing.T) {
	root := repoRoot(t)
	files := walkRepoFiles(t, root, "Sources", func(rel string) bool { return strings.HasSuffix(rel, ".swift") })
	sort.Strings(files)
	if len(files) == 0 {
		t.Fatal("no Swift files under Sources/")
	}
	checkRatchet(t, root, "result-reasons.txt", files, []ratchetRule{{
		name: "result-text-without-reason",
		find: resultTextWithoutReason,
		fix:  "build the result with reason: ProtocolReason(.code, …) (Sources/KoalaShared/ProtocolReason.swift); its initializer writes the Chinese text for phones before protocol 9, and a phone from protocol 9 shows the reason in its own language. A new kind of reason needs a new ProtocolReason code with its text in ios/StreamCore/ProtocolReasonText.swift",
	}})
}

func TestResultTextWithoutReasonSamples(t *testing.T) {
	src := strings.Join([]string{
		`let a = MoveWindowResponsePayload(windowIdentifier: 1, succeeded: false, reason: ProtocolReason(.virtualDisplayNotReady))`,
		`let b = MoveWindowResponsePayload(windowIdentifier: 1, succeeded: false, message: "窗口不存在")`,
		`let c = AuthenticationResultPayload(isAuthenticated: true, serverHMAC: hmac, message: "OK")`,
		`let d = AuthenticationResultPayload(isAuthenticated: false, serverHMAC: Data(), message: error.localizedDescription)`,
		`send(.fileTransferResult(.init(transferID: id, reason: reason)))`,
		`send(.fileTransferResult(.init(transferID: id, failureReason: "磁盘已满")))`,
		`send(.fileTransferListResult(.init(requestID: id, entries: entries.filter { $0.size > 0 })))`,
		`let e = UnlockMacResponsePayload(status: .failed, message: "\(detail)")`,
		`let f = ClipboardPasteResultPayload(sequenceNumber: n, succeeded: count > 0, message: "")`,
		`let g = DisplaySourceSelectionResultPayload(requestID: nil, changeID: 1, outcome: .applied, actualTarget: target, message: text)`,
		`static func decode(from decoder: inout BinaryDecoder) throws -> MoveWindowResponsePayload {`,
		`    MoveWindowResponsePayload(windowIdentifier: try decoder.readUInt32(), succeeded: true, message: try decoder.readString())`,
		`}`,
	}, "\n")
	sf := lexSwift("sample.swift", src)
	var got []int
	for _, off := range resultTextWithoutReason(sf) {
		got = append(got, sf.lineAt(off))
	}
	want := []int{2, 4, 6, 8, 10}
	if joinInts(got) != joinInts(want) {
		t.Errorf("resultTextWithoutReason found lines %v, want %v", got, want)
	}
}
