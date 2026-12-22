package guards

import (
	"regexp"
	"sort"
	"strconv"
	"strings"
	"testing"
)

// Guard b: docs/reference.md lists every protocol message and every
// *MinimumProtocolVersion constant with the values the source uses.

const (
	protocolMessagesFile = "Sources/KoalaShared/ProtocolMessages.swift"
	referenceDoc         = "docs/reference.md"
)

type messageCase struct {
	name string
	code int
	line int
}

var messageCaseRe = regexp.MustCompile(`(?m)^[ \t]*case[ \t]+([A-Za-z_][A-Za-z0-9_]*)[ \t]*=[ \t]*(0[xX][0-9A-Fa-f]+|[0-9]+)[ \t]*$`)

// protocolMessageCases parses `enum ProtocolMessageType` and returns its
// cases with their raw values, in source order.
func protocolMessageCases(t *testing.T, root string) []messageCase {
	t.Helper()
	sf := lexSwift(protocolMessagesFile, readRepoFile(t, root, protocolMessagesFile))
	start := regexp.MustCompile(`\benum\s+ProtocolMessageType\b[^{]*\{`).FindStringIndex(sf.Code)
	if start == nil {
		t.Fatalf("%s: enum ProtocolMessageType not found; update protocol_reference_test.go if it moved", protocolMessagesFile)
	}
	open := start[1] - 1
	end := matchingBrace(sf.Code, open)
	body := sf.Code[open+1 : end]
	var cases []messageCase
	for _, m := range messageCaseRe.FindAllStringSubmatchIndex(body, -1) {
		name := body[m[2]:m[3]]
		code, err := strconv.ParseInt(body[m[4]:m[5]], 0, 64)
		if err != nil {
			t.Fatalf("%s: cannot read the raw value of case %s", protocolMessagesFile, name)
		}
		cases = append(cases, messageCase{name: name, code: int(code), line: sf.lineAt(open + 1 + m[0])})
	}
	if len(cases) == 0 {
		t.Fatalf("%s: no `case name = 0x..` found in ProtocolMessageType; update protocol_reference_test.go", protocolMessagesFile)
	}
	return cases
}

// matchingBrace returns the offset of the '}' that closes the '{' at open, in
// code whose comments and strings are blanked out.
func matchingBrace(code string, open int) int {
	depth := 0
	for i := open; i < len(code); i++ {
		switch code[i] {
		case '{':
			depth++
		case '}':
			depth--
			if depth == 0 {
				return i
			}
		}
	}
	return len(code)
}

type tableRow struct {
	cells []string
	line  int
}

// markdownTableRows returns the rows of every Markdown table in text, outside
// fenced code blocks, with cells trimmed. Escaped pipes (\|) stay in a cell.
func markdownTableRows(rel, text string) []tableRow {
	d := parseMarkdown(rel, text)
	var rows []tableRow
	for i, line := range strings.Split(d.prose, "\n") {
		trimmed := strings.TrimSpace(line)
		if !strings.HasPrefix(trimmed, "|") {
			continue
		}
		trimmed = strings.ReplaceAll(trimmed, `\|`, "\x00")
		parts := strings.Split(strings.Trim(trimmed, "|"), "|")
		for j := range parts {
			parts[j] = strings.TrimSpace(strings.ReplaceAll(parts[j], "\x00", `\|`))
		}
		rows = append(rows, tableRow{cells: parts, line: i + 1})
	}
	return rows
}

var (
	codeCellRe = regexp.MustCompile("^`(0[xX][0-9A-Fa-f]{2})`$")
	nameCellRe = regexp.MustCompile("^`([A-Za-z_][A-Za-z0-9_]*)`$")
	backtickRe = regexp.MustCompile("`([A-Za-z_][A-Za-z0-9_]*\\*?)`")
)

type documentedMessage struct {
	code       int
	minVersion string
	line       int
}

func TestProtocolMessagesAreInReference(t *testing.T) {
	root := repoRoot(t)
	cases := protocolMessageCases(t, root)
	rows := markdownTableRows(referenceDoc, readRepoFile(t, root, referenceDoc))

	documented := map[string]documentedMessage{}
	for _, r := range rows {
		if len(r.cells) < 2 {
			continue
		}
		cm := codeCellRe.FindStringSubmatch(r.cells[0])
		if cm == nil {
			continue
		}
		nm := nameCellRe.FindStringSubmatch(r.cells[1])
		if nm == nil {
			t.Errorf("%s:%d: a message row must name the message in backticks in its second cell, got %q.\n    fix: write the case name of ProtocolMessageType, for example `hello`.",
				referenceDoc, r.line, r.cells[1])
			continue
		}
		code, _ := strconv.ParseInt(cm[1], 0, 64)
		if prev, dup := documented[nm[1]]; dup {
			t.Errorf("%s:%d: message `%s` is listed twice (also on line %d).\n    fix: keep one row.", referenceDoc, r.line, nm[1], prev.line)
		}
		minVersion := ""
		if len(r.cells) >= 5 {
			minVersion = r.cells[4]
		}
		documented[nm[1]] = documentedMessage{code: int(code), minVersion: minVersion, line: r.line}
	}

	known := map[string]bool{}
	for _, c := range cases {
		known[c.name] = true
		doc, ok := documented[c.name]
		switch {
		case !ok:
			t.Errorf("%s:%d: message %s (0x%02X) is not in the message table of %s.\n    fix: add a row \"| `0x%02X` | `%s` | direction | payload | min. version | purpose |\" to the \"Message types\" table.",
				protocolMessagesFile, c.line, c.name, c.code, referenceDoc, c.code, c.name)
		case doc.code != c.code:
			t.Errorf("%s:%d: message `%s` has type code 0x%02X here, but ProtocolMessageType says 0x%02X (%s:%d).\n    fix: correct the code in the table; the source is right.",
				referenceDoc, doc.line, c.name, doc.code, c.code, protocolMessagesFile, c.line)
		}
	}
	var names []string
	for name := range documented {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		if !known[name] {
			t.Errorf("%s:%d: message `%s` is not a case of ProtocolMessageType in %s.\n    fix: remove the row or rename it to the current case name.",
				referenceDoc, documented[name].line, name, protocolMessagesFile)
		}
	}
	t.Logf("compared %d ProtocolMessageType cases with %d rows of %s", len(cases), len(documented), referenceDoc)
}

type versionConstant struct {
	name  string
	value int
	file  string
	line  int
}

var minVersionConstRe = regexp.MustCompile(`\bstatic\s+let\s+([A-Za-z_][A-Za-z0-9_]*MinimumProtocolVersion)\s*:\s*[A-Za-z0-9_]+\s*=\s*([0-9]+)\b`)

// minimumVersionConstants finds every `static let …MinimumProtocolVersion`
// in Sources/.
func minimumVersionConstants(t *testing.T, root string) []versionConstant {
	t.Helper()
	var out []versionConstant
	for _, rel := range walkRepoFiles(t, root, "Sources", func(rel string) bool { return strings.HasSuffix(rel, ".swift") }) {
		sf := lexSwift(rel, readRepoFile(t, root, rel))
		for _, m := range minVersionConstRe.FindAllStringSubmatchIndex(sf.Code, -1) {
			v, _ := strconv.Atoi(sf.Code[m[4]:m[5]])
			out = append(out, versionConstant{name: sf.Code[m[2]:m[3]], value: v, file: rel, line: sf.lineAt(m[0])})
		}
	}
	if len(out) == 0 {
		t.Fatalf("no `static let …MinimumProtocolVersion` found under Sources/; update protocol_reference_test.go")
	}
	return out
}

func TestMinimumProtocolVersionsAreInReference(t *testing.T) {
	root := repoRoot(t)
	allow := loadAllowList(t, root, "protocol-ungated-messages.txt", 2)
	constants := minimumVersionConstants(t, root)
	rows := markdownTableRows(referenceDoc, readRepoFile(t, root, referenceDoc))

	type constRow struct {
		value string
		gates []string
		line  int
	}
	documented := map[string]constRow{}
	messages := map[string]documentedMessage{}
	for _, r := range rows {
		if len(r.cells) >= 2 {
			if nm := nameCellRe.FindStringSubmatch(r.cells[0]); nm != nil && strings.HasSuffix(nm[1], "MinimumProtocolVersion") {
				var gates []string
				if len(r.cells) >= 3 {
					for _, g := range backtickRe.FindAllStringSubmatch(r.cells[2], -1) {
						gates = append(gates, g[1])
					}
				}
				documented[nm[1]] = constRow{value: r.cells[1], gates: gates, line: r.line}
			}
		}
		if len(r.cells) >= 5 && codeCellRe.MatchString(r.cells[0]) {
			if nm := nameCellRe.FindStringSubmatch(r.cells[1]); nm != nil {
				messages[nm[1]] = documentedMessage{minVersion: r.cells[4], line: r.line}
			}
		}
	}

	byName := map[string]versionConstant{}
	for _, c := range constants {
		byName[c.name] = c
		row, ok := documented[c.name]
		switch {
		case !ok:
			t.Errorf("%s:%d: %s = %d is not in the version table of %s.\n    fix: add a row \"| `%s` | %d | the messages or fields it gates |\" under \"Versions\".",
				c.file, c.line, c.name, c.value, referenceDoc, c.name, c.value)
		case row.value != strconv.Itoa(c.value):
			t.Errorf("%s:%d: `%s` is documented as %q, but %s:%d sets it to %d.\n    fix: write %d in the table; the source is right.",
				referenceDoc, row.line, c.name, row.value, c.file, c.line, c.value, c.value)
		}
	}
	for name, row := range documented {
		if _, ok := byName[name]; !ok {
			t.Errorf("%s:%d: `%s` is not defined under Sources/.\n    fix: remove the row or rename it to the current constant.", referenceDoc, row.line, name)
		}
	}

	// A message with a numeric minimum version must be gated by a constant
	// with that value whose "Gates" cell names it (exactly, or by a prefix
	// written as `prefix*`). The exceptions are listed with a reason.
	var names []string
	for name := range messages {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		msg := messages[name]
		if _, err := strconv.Atoi(msg.minVersion); err != nil {
			continue
		}
		gated := false
		for cname, row := range documented {
			c, ok := byName[cname]
			if !ok || strconv.Itoa(c.value) != msg.minVersion {
				continue
			}
			for _, g := range row.gates {
				if g == name || (strings.HasSuffix(g, "*") && strings.HasPrefix(name, strings.TrimSuffix(g, "*"))) {
					gated = true
				}
			}
		}
		if gated || allow.matchExact(name, msg.minVersion) {
			continue
		}
		t.Errorf("%s:%d: message `%s` has minimum version %s, but no *MinimumProtocolVersion constant with value %s names it in its \"Gates\" cell.\n    fix: correct the version, name the message in the Gates cell of its constant, or, when the gate has no named constant, add \"%s | %s | reason\" to scripts/guards/testdata/protocol-ungated-messages.txt.",
			referenceDoc, msg.line, name, msg.minVersion, msg.minVersion, name, msg.minVersion)
	}
	allow.reportUnused(t)
	t.Logf("compared %d *MinimumProtocolVersion constants with %s", len(constants), referenceDoc)
}

// Documents state the protocol version in two ways: a backticked constant
// followed by its value, such as `ProtocolConstants.protocolVersion` (8) or
// `fileTransferMinimumProtocolVersion` (6, …), and the sentence "current
// (protocol) version (is) N", or in Chinese 「协议版本现为 N」 or
// 「当前协议版本为 N」. All must match the source. CHANGELOG.md is skipped
// because it records the versions of earlier releases.
var (
	protocolIntConstRe = regexp.MustCompile(`\bstatic\s+let\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*U?Int(?:8|16|32|64)?\s*=\s*([0-9]+)\s*$`)
	docConstValueRe    = regexp.MustCompile("`(?:ProtocolConstants\\.)?([A-Za-z_][A-Za-z0-9_]*)`\\s*\\(([0-9]+)[,)]")
	currentVersionRe   = regexp.MustCompile(`(?i)\bcurrent (?:protocol )?version (?:is )?(?:` + "`[^`]*`" + ` )?\(?([0-9]+)\b`)
	currentVersionZhRe = regexp.MustCompile(`(?:协议版本(?:现为|现在是|当前为|当前是)|当前(?:的)?协议版本(?:为|是))\s*v?([0-9]+)`)
)

func TestDocumentedProtocolVersionsMatchSource(t *testing.T) {
	root := repoRoot(t)
	values := map[string]int{}
	for _, c := range minimumVersionConstants(t, root) {
		values[c.name] = c.value
	}
	sf := lexSwift(protocolMessagesFile, readRepoFile(t, root, protocolMessagesFile))
	for _, line := range strings.Split(sf.Code, "\n") {
		if m := protocolIntConstRe.FindStringSubmatch(strings.TrimSpace(line)); m != nil && strings.HasSuffix(strings.ToLower(m[1]), "protocolversion") {
			v, _ := strconv.Atoi(m[2])
			values[m[1]] = v
		}
	}
	current, ok := values["protocolVersion"]
	if !ok {
		t.Fatalf("%s: ProtocolConstants.protocolVersion not found; update protocol_reference_test.go", protocolMessagesFile)
	}
	checked := 0
	for _, rel := range scannedDocs(t, root) {
		if rel == "CHANGELOG.md" {
			continue
		}
		d := parseMarkdown(rel, readRepoFile(t, root, rel))
		for _, m := range docConstValueRe.FindAllStringSubmatchIndex(d.prose, -1) {
			name := d.prose[m[2]:m[3]]
			want, known := values[name]
			if !known {
				continue
			}
			checked++
			if got, _ := strconv.Atoi(d.prose[m[4]:m[5]]); got != want {
				t.Errorf("%s:%d: `%s` is given as %d, but the source sets it to %d.\n    fix: write %d.", rel, d.line(m[0]), name, got, want, want)
			}
		}
		matches := currentVersionRe.FindAllStringSubmatchIndex(d.prose, -1)
		matches = append(matches, currentVersionZhRe.FindAllStringSubmatchIndex(d.prose, -1)...)
		for _, m := range matches {
			checked++
			if got, _ := strconv.Atoi(d.prose[m[2]:m[3]]); got != current {
				t.Errorf("%s:%d: the document says the current protocol version is %d, but ProtocolConstants.protocolVersion is %d.\n    fix: write %d.", rel, d.line(m[0]), got, current, current)
			}
		}
	}
	t.Logf("checked %d stated protocol versions", checked)
}

func TestCurrentVersionSentenceSamples(t *testing.T) {
	for _, c := range []struct {
		text string
		want string
	}{
		{"The current protocol version is 10.", "10"},
		{"current version (9)", "9"},
		{"协议版本现为 8（最低仍支持 1）", "8"},
		{"当前协议版本为 v10。", "10"},
		{"当前的协议版本是 7", "7"},
		{"核对活动会话 UUID 和当前协议版本，旧会话直接丢弃。", ""},
		{"协议 8 在认证挑战末尾追加 8 字节", ""},
	} {
		got := ""
		if m := currentVersionRe.FindStringSubmatch(c.text); m != nil {
			got = m[1]
		} else if m := currentVersionZhRe.FindStringSubmatch(c.text); m != nil {
			got = m[1]
		}
		if got != c.want {
			t.Errorf("%q: got version %q, want %q", c.text, got, c.want)
		}
	}
}
