package guards

import (
	"fmt"
	"net/netip"
	"path"
	"regexp"
	"sort"
	"strings"
	"testing"
)

// Guard d: tests use only addresses and names that cannot reach or reveal a
// real machine.
//
// Files: everything under Tests/ and ios/Tests/, and relay/*_test.go.
//
// Allowed:
//   - loopback: 127.0.0.0/8, ::1, localhost and names under .localhost
//     (RFC 6761 reserves them for loopback);
//   - unspecified: 0.0.0.0 and ::;
//   - documentation ranges: 192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24
//     (RFC 5737) and 2001:db8::/32 (RFC 3849);
//   - example.com, example.net, example.org and their subdomains (RFC 2606).
//
// What is read:
//   - IPv4 literals: four dot-separated numbers 0-255 without leading zeros,
//     not touching a letter, digit or dot on either side, so version numbers
//     such as v1.2.3.4 and longer dotted runs are not read as addresses;
//   - IPv6 literals: a run of hex digits and colons with "::" or seven colons
//     that net/netip parses as an IPv6 address;
//   - host names: the host of an http, https, ws or wss URL (and of any other
//     URL whose authority contains a dot, colon or bracket), a host= or
//     hostname= query value, a string assigned to or passed as a *host* field
//     or argument, a "name:port" string, and the strings of an array assigned
//     to a *hosts variable. A value counts as a host name only when it has a
//     domain: two or more DNS labels (letters, digits and '-'), the last with
//     a letter. A single label such as "bad" cannot be resolved on the
//     internet and an identifier such as "macSwitcher_203.0.113.1" is not a
//     name, so neither is read; the address inside the latter still is.

var (
	ipv4Re = regexp.MustCompile(`\d{1,3}(?:\.\d{1,3}){3}`)
	ipv6Re = regexp.MustCompile(`[0-9A-Fa-f:]*:[0-9A-Fa-f:]*:[0-9A-Fa-f:]*(?:\d{1,3}(?:\.\d{1,3}){3})?`)
	urlRe  = regexp.MustCompile(`\b([A-Za-z][A-Za-z0-9+.-]*)://`)
	// A query value named host or hostname.
	hostQueryRe = regexp.MustCompile(`[?&](?:host|hostname)=([^&"'\s#\\]+)`)
	// A string assigned to, or passed as, a name that contains "host".
	hostFieldRe = regexp.MustCompile(`(?i)\b[A-Za-z_]*host(?:name)?\b\s*[:=]\s*"((?:[^"\\]|\\.)*)"`)
	// An array literal assigned to a name ending in "hosts".
	hostArrayRe = regexp.MustCompile(`(?i)\b[A-Za-z_]*hosts\b\s*(?::\s*\[[A-Za-z0-9_]+\]\s*)?:?=\s*(?:\[\]string\s*\{|\[)`)
	// A whole string that is "name:port" or "[v6]:port".
	hostPortRe = regexp.MustCompile(`^(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?\.?):\d{1,5}$`)
	quotedRe   = regexp.MustCompile(`"((?:[^"\\\n]|\\.)*)"`)
	// A DNS host name with at least two labels whose last label has a letter.
	hostNameRe = regexp.MustCompile(`^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z0-9-]*[a-z][a-z0-9-]*$`)
)

var allowedPrefixes = []netip.Prefix{
	netip.MustParsePrefix("127.0.0.0/8"),
	netip.MustParsePrefix("192.0.2.0/24"),
	netip.MustParsePrefix("198.51.100.0/24"),
	netip.MustParsePrefix("203.0.113.0/24"),
	netip.MustParsePrefix("2001:db8::/32"),
}

// allowedAddr reports whether an address is loopback, unspecified or in a
// documentation range.
func allowedAddr(a netip.Addr) bool {
	a = a.Unmap()
	if a.IsLoopback() || a.IsUnspecified() {
		return true
	}
	for _, p := range allowedPrefixes {
		if p.Contains(a) {
			return true
		}
	}
	return false
}

// allowedHostName reports whether a lower-case host name without a trailing
// dot is localhost, under .localhost, or example.com/.net/.org.
func allowedHostName(h string) bool {
	if h == "localhost" || strings.HasSuffix(h, ".localhost") {
		return true
	}
	for _, d := range []string{"example.com", "example.net", "example.org"} {
		if h == d || strings.HasSuffix(h, "."+d) {
			return true
		}
	}
	return false
}

type hostFinding struct {
	line  int
	value string // normalised: an address in netip form, or a lower-case host name
	kind  string // "address" or "host name"
}

// isAddrBoundary reports whether the byte next to a candidate address may
// border it: anything but a letter, digit or dot.
func isAddrBoundary(c byte) bool {
	return !(c == '.' || c >= '0' && c <= '9' || c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z')
}

func addressesInLine(line string) []netip.Addr {
	var out []netip.Addr
	for _, loc := range ipv4Re.FindAllStringIndex(line, -1) {
		if loc[0] > 0 && !isAddrBoundary(line[loc[0]-1]) {
			continue
		}
		if loc[1] < len(line) && !isAddrBoundary(line[loc[1]]) {
			continue
		}
		if a, err := netip.ParseAddr(line[loc[0]:loc[1]]); err == nil && a.Is4() {
			out = append(out, a)
		}
	}
	for _, loc := range ipv6Re.FindAllStringIndex(line, -1) {
		cand := line[loc[0]:loc[1]]
		if !strings.Contains(cand, "::") && strings.Count(cand, ":") != 7 {
			continue
		}
		if loc[0] > 0 {
			c := line[loc[0]-1]
			if c == '_' || c >= '0' && c <= '9' || c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' {
				continue
			}
		}
		if loc[1] < len(line) {
			c := line[loc[1]]
			if c == '_' || c == '.' || c >= '0' && c <= '9' || c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' {
				continue
			}
		}
		if a, err := netip.ParseAddr(cand); err == nil && a.Is6() {
			out = append(out, a)
		}
	}
	return out
}

// hostFromAuthority returns the host part of a URL authority.
func hostFromAuthority(auth string) string {
	if i := strings.LastIndexByte(auth, '@'); i >= 0 {
		auth = auth[i+1:]
	}
	if strings.HasPrefix(auth, "[") {
		if i := strings.IndexByte(auth, ']'); i > 0 {
			return auth[1:i]
		}
		return ""
	}
	if i := strings.LastIndexByte(auth, ':'); i >= 0 {
		if strings.Trim(auth[i+1:], "0123456789") == "" {
			auth = auth[:i]
		}
	}
	return auth
}

// hostsInFile returns the host names (strings, not yet classified) found in
// a test file, with their lines.
func hostsInFile(src string) []hostFinding {
	starts := lineStarts(src)
	var out []hostFinding
	add := func(off int, raw string) {
		out = append(out, hostFinding{line: lineAt(starts, off), value: raw})
	}
	// URLs.
	for _, m := range urlRe.FindAllStringSubmatchIndex(src, -1) {
		scheme := strings.ToLower(src[m[2]:m[3]])
		end := m[1]
		for end < len(src) && !strings.ContainsRune("/?#\"'\\ \t\n)>,`", rune(src[end])) {
			end++
		}
		auth := src[m[1]:end]
		if auth == "" || strings.ContainsAny(auth, "%{$(") {
			continue
		}
		switch scheme {
		case "http", "https", "ws", "wss":
		default:
			if !strings.ContainsAny(auth, ".:[") {
				continue
			}
		}
		add(m[0], hostFromAuthority(auth))
	}
	for _, m := range hostQueryRe.FindAllStringSubmatchIndex(src, -1) {
		add(m[2], src[m[2]:m[3]])
	}
	for _, m := range hostFieldRe.FindAllStringSubmatchIndex(src, -1) {
		add(m[2], src[m[2]:m[3]])
	}
	for _, m := range quotedRe.FindAllStringSubmatchIndex(src, -1) {
		if hm := hostPortRe.FindStringSubmatch(src[m[2]:m[3]]); hm != nil {
			add(m[2], strings.Trim(hm[1], "[]"))
		}
	}
	for _, m := range hostArrayRe.FindAllStringIndex(src, -1) {
		open := m[1] - 1
		closer := byte(']')
		if src[open] == '{' {
			closer = '}'
		}
		depth := 0
		end := open
		for i := open; i < len(src); i++ {
			if src[i] == '"' {
				q := quotedRe.FindStringIndex(src[i:])
				if q != nil && q[0] == 0 {
					i += q[1] - 1
					continue
				}
			}
			if src[i] == src[open] {
				depth++
			} else if src[i] == closer {
				depth--
				if depth == 0 {
					end = i
					break
				}
			}
		}
		for _, q := range quotedRe.FindAllStringSubmatchIndex(src[open:end], -1) {
			add(open+q[2], src[open+q[2]:open+q[3]])
		}
	}
	return out
}

// testHostFiles lists the files guard d reads.
func testHostFiles(t *testing.T, root string) []string {
	t.Helper()
	var files []string
	files = append(files, walkRepoFiles(t, root, "Tests", nil)...)
	files = append(files, walkRepoFiles(t, root, "ios/Tests", nil)...)
	files = append(files, walkRepoFiles(t, root, "relay", func(rel string) bool {
		return path.Dir(rel) == "relay" && strings.HasSuffix(rel, "_test.go")
	})...)
	return files
}

// classifyHosts returns the findings of one file that are not allowed, before
// the allow list is applied.
func classifyHosts(src string) []hostFinding {
	seen := map[string]bool{}
	var bad []hostFinding
	report := func(line int, value, kind string) {
		key := fmt.Sprintf("%d %s", line, value)
		if seen[key] {
			return
		}
		seen[key] = true
		bad = append(bad, hostFinding{line: line, value: value, kind: kind})
	}
	for i, line := range strings.Split(src, "\n") {
		for _, a := range addressesInLine(line) {
			if !allowedAddr(a) {
				report(i+1, a.String(), "address")
			}
		}
	}
	for _, h := range hostsInFile(src) {
		v := strings.TrimSpace(h.value)
		if strings.Contains(v, `\(`) {
			continue // an interpolated Swift string; its parts are checked where they are written
		}
		v = strings.TrimSuffix(strings.ToLower(strings.Trim(v, "[]")), ".")
		if v == "" {
			continue
		}
		if a, err := netip.ParseAddr(v); err == nil {
			if !allowedAddr(a) {
				report(h.line, a.String(), "address")
			}
			continue
		}
		if v != "localhost" && !hostNameRe.MatchString(v) {
			// Not a host name with a domain: a single label (it cannot be
			// resolved on the internet), an identifier with '_', spaces, or
			// a run of numbers.
			continue
		}
		if !allowedHostName(v) {
			report(h.line, v, "host name")
		}
	}
	sort.Slice(bad, func(i, j int) bool {
		if bad[i].line != bad[j].line {
			return bad[i].line < bad[j].line
		}
		return bad[i].value < bad[j].value
	})
	return bad
}

// allowedByEntry reports whether an allow entry value covers a finding: the
// same host name or address, or a prefix (CIDR) that contains the address.
func allowedByEntry(entry, value string) bool {
	if entry == value {
		return true
	}
	if p, err := netip.ParsePrefix(entry); err == nil {
		if a, err := netip.ParseAddr(value); err == nil {
			return p.Contains(a.Unmap())
		}
	}
	return false
}

func TestTestsUseOnlyReservedHosts(t *testing.T) {
	root := repoRoot(t)
	allow := loadAllowList(t, root, "test-hosts.txt", 2)
	files := testHostFiles(t, root)
	for _, rel := range files {
		for _, f := range classifyHosts(readRepoFile(t, root, rel)) {
			if allow.match(func(fields []string) bool { return fields[0] == rel && allowedByEntry(fields[1], f.value) }) {
				continue
			}
			t.Errorf("%s:%d: %s %s is not reserved for tests.\n    fix: use a loopback address, 192.0.2.0/24, 198.51.100.0/24, 203.0.113.0/24, 2001:db8::/32, localhost or a name under example.com, example.net or example.org; if this exact value is the point of the test, add \"%s | %s | reason\" to scripts/guards/testdata/test-hosts.txt.",
				rel, f.line, f.kind, f.value, rel, f.value)
		}
	}
	allow.reportUnused(t)
	t.Logf("checked %d test files", len(files))
}

// The classifier itself. Sample values are assembled from parts so that this
// file holds no address outside the reserved ranges.
func TestHostClassifierSamples(t *testing.T) {
	private := strings.Join([]string{"10", "1", "2", "3"}, ".")
	shared := strings.Join([]string{"100", "64", "0", "1"}, ".")
	realName := "sample-box." + "intranet"
	cases := []struct {
		src  string
		want []string
	}{
		{`let a = "127.0.0.1:47800"`, nil},
		{`let a = "ws://[::1]:9000/x"`, nil},
		{`let a = "ws://relay.example.com/x"`, nil},
		{`let a = "http://sub.localhost:80/"`, nil},
		{`let v = "1.2.3.4.5"; let w = "v1.2.3.4"`, nil},
		{`let ok = "198.51.100.7"; let ok6 = "2001:db8::7"`, nil},
		{`let ts = "12:30:45"; let mac = "aa:bb:cc:dd:ee:ff"`, nil},
		{`let a = "` + private + `"`, []string{private}},
		{`host: "` + shared + `"`, []string{shared}},
		{`let u = "wss://` + realName + `/relay"`, []string{realName}},
		{`let u = "` + realName + `:47800"`, []string{realName}},
		{"let nonLoopbackHosts = [\n  \"" + realName + "\",\n  \"localhost\"\n]", []string{realName}},
		{`let u = "koala://pair?host=` + private + `&port=1"`, []string{private}},
	}
	for _, tc := range cases {
		var got []string
		for _, f := range classifyHosts(tc.src) {
			got = append(got, f.value)
		}
		if strings.Join(got, ",") != strings.Join(tc.want, ",") {
			t.Errorf("classifyHosts(%q) = %v, want %v", tc.src, got, tc.want)
		}
	}
}
