package guards

import (
	"bytes"
	"encoding/json"
	"fmt"
	"regexp"
	"sort"
	"strings"
	"testing"
	"unicode"
)

// Guard e: the String Catalogs are complete and the Chinese text in the app
// sources goes through them.
//
// Which catalog belongs to which sources is read from project.yml: for every
// target, the .xcstrings files under its source paths are its catalogs and the
// .swift files under the same paths are its sources. Targets without a
// catalog (tests) are skipped.
//
//  1. Every entry whose shouldTranslate is not false has an "en" localization
//     whose state is "translated" (every variation, for plural entries).
//  2. No English value contains Chinese, Japanese or Korean characters.
//  3. A Chinese string literal written as Text("…"), Button("…", Label("…",
//     String(localized: "…"), LocalizedStringKey("…") (the whole first
//     argument, or a branch of a ternary that is: Text(c ? "…" : "…")), or
//     returned from a property or function of type LocalizedStringResource,
//     is a key of the target's catalog. Interpolations \(…) match any
//     format specifier (%@, %lld, %1$@, …) in the key.

type xcTarget struct {
	name    string
	sources []string
}

// projectTargets reads the targets and their source paths from project.yml.
// It understands the subset XcodeGen files here use: a top-level "targets:"
// map, a "sources:" list per target whose items are "- path: <dir>" or
// "- <dir>", or a single "sources: <dir>".
func projectTargets(t *testing.T, root string) []xcTarget {
	t.Helper()
	lines := readLines(readRepoFile(t, root, "project.yml"))
	indentOf := func(s string) int { return len(s) - len(strings.TrimLeft(s, " ")) }
	var targets []xcTarget
	inTargets := false
	targetIndent, sourcesIndent := -1, -1
	for _, raw := range lines {
		line := raw
		if i := strings.Index(line, " #"); i >= 0 {
			line = line[:i]
		}
		if strings.TrimSpace(line) == "" || strings.HasPrefix(strings.TrimSpace(line), "#") {
			continue
		}
		ind := indentOf(line)
		text := strings.TrimSpace(line)
		if ind == 0 {
			inTargets = text == "targets:"
			targetIndent, sourcesIndent = -1, -1
			continue
		}
		if !inTargets {
			continue
		}
		if targetIndent < 0 || ind == targetIndent {
			if strings.HasSuffix(text, ":") && !strings.HasPrefix(text, "-") {
				targetIndent = ind
				targets = append(targets, xcTarget{name: strings.TrimSuffix(text, ":")})
				sourcesIndent = -1
			}
			continue
		}
		cur := &targets[len(targets)-1]
		if sourcesIndent >= 0 && ind <= sourcesIndent && !(ind == sourcesIndent && strings.HasPrefix(text, "-")) {
			sourcesIndent = -1
		}
		if sourcesIndent < 0 {
			if text == "sources:" {
				sourcesIndent = ind
			} else if strings.HasPrefix(text, "sources:") {
				cur.sources = append(cur.sources, unquoteYAML(strings.TrimSpace(strings.TrimPrefix(text, "sources:"))))
			}
			continue
		}
		if strings.HasPrefix(text, "- ") {
			item := strings.TrimSpace(strings.TrimPrefix(text, "- "))
			if strings.HasPrefix(item, "path:") {
				cur.sources = append(cur.sources, unquoteYAML(strings.TrimSpace(strings.TrimPrefix(item, "path:"))))
			} else if !strings.Contains(item, ":") {
				cur.sources = append(cur.sources, unquoteYAML(item))
			}
		} else if strings.HasPrefix(text, "path:") {
			cur.sources = append(cur.sources, unquoteYAML(strings.TrimSpace(strings.TrimPrefix(text, "path:"))))
		}
	}
	if len(targets) == 0 {
		t.Fatalf("project.yml: no targets found; update projectTargets in strings_catalog_test.go")
	}
	return targets
}

func unquoteYAML(s string) string {
	return strings.TrimRight(strings.Trim(s, `"'`), "/")
}

type catalogEntry struct {
	ShouldTranslate *bool                   `json:"shouldTranslate"`
	Localizations   map[string]localization `json:"localizations"`
}

type localization struct {
	StringUnit *struct {
		State string `json:"state"`
		Value string `json:"value"`
	} `json:"stringUnit"`
	Variations map[string]map[string]localization `json:"variations"`
}

type stringCatalog struct {
	rel     string
	text    string
	Strings map[string]catalogEntry `json:"strings"`
}

func loadCatalog(t *testing.T, root, rel string) *stringCatalog {
	t.Helper()
	text := readRepoFile(t, root, rel)
	c := &stringCatalog{rel: rel, text: text}
	if err := json.Unmarshal([]byte(text), c); err != nil {
		t.Fatalf("%s: not valid JSON: %v", rel, err)
	}
	if len(c.Strings) == 0 {
		t.Fatalf("%s: no strings; update strings_catalog_test.go if the format changed", rel)
	}
	return c
}

// keyLine returns the line on which a key starts in the catalog file, or 0.
func (c *stringCatalog) keyLine(key string) int {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(key)
	quoted := strings.TrimSpace(buf.String())
	for i, line := range strings.Split(c.text, "\n") {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, quoted+" :") || strings.HasPrefix(trimmed, quoted+":") {
			return i + 1
		}
	}
	return 0
}

// stringUnits returns every string unit of a localization, including those
// in variations, with a path that names the variation.
func stringUnits(l localization, where string) map[string]*struct {
	State string `json:"state"`
	Value string `json:"value"`
} {
	out := map[string]*struct {
		State string `json:"state"`
		Value string `json:"value"`
	}{}
	if l.StringUnit != nil {
		out[where] = l.StringUnit
	}
	for kind, cases := range l.Variations {
		for name, sub := range cases {
			for k, v := range stringUnits(sub, fmt.Sprintf("%s %s=%s", where, kind, name)) {
				out[k] = v
			}
		}
	}
	return out
}

func isCJK(r rune) bool {
	return unicode.In(r, unicode.Han, unicode.Hiragana, unicode.Katakana, unicode.Hangul)
}

func hasCJK(s string) bool {
	for _, r := range s {
		if isCJK(r) {
			return true
		}
	}
	return false
}

func hasHan(s string) bool {
	for _, r := range s {
		if unicode.Is(unicode.Han, r) {
			return true
		}
	}
	return false
}

type catalogTarget struct {
	name     string
	catalogs []*stringCatalog
	swift    []string
}

func catalogTargets(t *testing.T, root string) []catalogTarget {
	t.Helper()
	var out []catalogTarget
	for _, tg := range projectTargets(t, root) {
		ct := catalogTarget{name: tg.name}
		for _, src := range tg.sources {
			if exists, isDir := newCaseExactFS(root).stat(src); !exists || !isDir {
				continue
			}
			for _, rel := range walkRepoFiles(t, root, src, nil) {
				switch {
				case strings.HasSuffix(rel, ".xcstrings"):
					ct.catalogs = append(ct.catalogs, loadCatalog(t, root, rel))
				case strings.HasSuffix(rel, ".swift"):
					ct.swift = append(ct.swift, rel)
				}
			}
		}
		if len(ct.catalogs) > 0 {
			out = append(out, ct)
		}
	}
	if len(out) == 0 {
		t.Fatalf("no target in project.yml has a .xcstrings catalog; update strings_catalog_test.go")
	}
	return out
}

func TestStringCatalogsHaveEnglish(t *testing.T) {
	root := repoRoot(t)
	allow := loadAllowList(t, root, "strings-english-cjk.txt", 2)
	checked := 0
	seen := map[string]bool{}
	for _, ct := range catalogTargets(t, root) {
		for _, c := range ct.catalogs {
			if seen[c.rel] {
				continue
			}
			seen[c.rel] = true
			var keys []string
			for k := range c.Strings {
				keys = append(keys, k)
			}
			sort.Strings(keys)
			for _, key := range keys {
				e := c.Strings[key]
				if e.ShouldTranslate != nil && !*e.ShouldTranslate {
					continue
				}
				checked++
				line := c.keyLine(key)
				en, ok := e.Localizations["en"]
				units := stringUnits(en, "en")
				if !ok || len(units) == 0 {
					t.Errorf("%s:%d: key %q has no English translation.\n    fix: add an \"en\" localization with state \"translated\" in Xcode, or set \"shouldTranslate\": false if the text is the same in every language.",
						c.rel, line, key)
					continue
				}
				var where []string
				for w := range units {
					where = append(where, w)
				}
				sort.Strings(where)
				for _, w := range where {
					u := units[w]
					if u.State != "translated" {
						t.Errorf("%s:%d: key %q: %s has state %q.\n    fix: finish the English translation and mark it translated (\"state\": \"translated\").",
							c.rel, line, key, w, u.State)
					}
					if hasCJK(u.Value) && !allow.matchExact(c.rel, key) {
						t.Errorf("%s:%d: key %q: the English value %q contains Chinese, Japanese or Korean characters.\n    fix: translate it; if the characters are meant to stay (a name, a symbol), add \"%s | %s | reason\" to scripts/guards/testdata/strings-english-cjk.txt.",
							c.rel, line, key, u.Value, c.rel, key)
					}
				}
			}
		}
	}
	allow.reportUnused(t)
	t.Logf("checked %d catalog entries", checked)
}

var (
	resourceDeclRe = regexp.MustCompile(`(?:\bvar\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*LocalizedStringResource|->\s*LocalizedStringResource)\s*\{`)
	returnLeadRe   = regexp.MustCompile(`(?:\breturn|\bcase\b[^\n:]*:|\bdefault\s*:|\{)\s*$`)
	// The text between the call's '(' and the literal, with string contents
	// blanked: nothing (the literal is the argument), or the condition of a
	// ternary whose first or second branch is the literal.
	ternaryFirstRe  = regexp.MustCompile(`^[^,?:]+\?\s*$`)
	ternarySecondRe = regexp.MustCompile(`^[^,?:]+\?\s*"\s*"\s*:\s*$`)
	formatSpecRe    = `%(?:[0-9]+\$)?(?:ll|l|h|hh|q|z|t|j)?[@dDuUxXoOfeEgGcCsSpaA]`
)

// localizedCallees are the calls whose first argument is looked up in the
// String Catalog when it is a literal.
var localizedCallees = map[string]bool{"Text": true, "Button": true, "Label": true, "LocalizedStringKey": true}

// localizedLiteral is a string literal in one of the forms that SwiftUI or
// Foundation looks up in the String Catalog.
type localizedLiteral struct {
	lit  swiftLiteral
	line int
	form string
}

// enclosingCall returns the offset of the '(' of the innermost call that
// contains off, and the identifier right before it ("" when there is none,
// or when it is a member such as .font). It stops at an unclosed '{' or '['.
func enclosingCall(code string, off int) (int, string) {
	depth := 0
	for i := off - 1; i >= 0 && off-i < 4000; i-- {
		switch code[i] {
		case ')', ']', '}':
			depth++
		case '[', '{':
			if depth == 0 {
				return -1, ""
			}
			depth--
		case '(':
			if depth > 0 {
				depth--
				continue
			}
			j := i
			for j > 0 && (isIdentByte(code[j-1])) {
				j--
			}
			if j == i || (j > 0 && code[j-1] == '.') {
				return i, ""
			}
			return i, code[j:i]
		}
	}
	return -1, ""
}

func isIdentByte(c byte) bool {
	return c == '_' || c >= '0' && c <= '9' || c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z'
}

func localizedLiterals(sf *swiftFile) []localizedLiteral {
	var out []localizedLiteral
	var bodies [][2]int
	for _, m := range resourceDeclRe.FindAllStringIndex(sf.Code, -1) {
		open := m[1] - 1
		bodies = append(bodies, [2]int{open, matchingBrace(sf.Code, open)})
	}
	inResource := func(off int) bool {
		for _, b := range bodies {
			if off > b[0] && off < b[1] {
				return true
			}
		}
		return false
	}
	for _, lit := range sf.Literals {
		after := strings.TrimLeft(sf.Code[lit.End:], " \t\r\n")
		endsArg := strings.HasPrefix(after, ")") || strings.HasPrefix(after, ",")
		if open, name := enclosingCall(sf.Code, lit.Start); open >= 0 {
			prefix := strings.TrimSpace(sf.Code[open+1 : lit.Start])
			form := ""
			switch {
			case localizedCallees[name]:
				form = name
			case name == "String" && strings.HasPrefix(prefix, "localized:"):
				form = "String(localized:)"
				prefix = strings.TrimSpace(strings.TrimPrefix(prefix, "localized:"))
				// A lookup in another table is not in Localizable.xcstrings.
				if strings.Contains(strings.SplitN(after, ")", 2)[0], "table:") {
					form = ""
				}
			}
			if form != "" {
				// Text("a" + b) is not a lookup: the literal must be the whole
				// first argument, or one branch of a ternary that is.
				direct := prefix == "" && endsArg
				ternary := (ternaryFirstRe.MatchString(prefix) && strings.HasPrefix(after, ":")) ||
					(ternarySecondRe.MatchString(prefix) && endsArg)
				if direct || ternary {
					out = append(out, localizedLiteral{lit: lit, line: sf.lineAt(lit.Start), form: form})
				}
				continue
			}
		}
		if inResource(lit.Start) && returnLeadRe.MatchString(sf.Code[max(0, lit.Start-200):lit.Start]) {
			out = append(out, localizedLiteral{lit: lit, line: sf.lineAt(lit.Start), form: "LocalizedStringResource"})
		}
	}
	return out
}

// keyMatcher returns a function that reports whether a catalog key is the
// key of the literal. Without interpolation the key is the text itself; with
// interpolation each \(…) is a format specifier and a literal % is %%.
func keyMatcher(lit swiftLiteral) func(string) bool {
	if lit.Interpolations == 0 {
		text := lit.Text()
		return func(k string) bool { return k == text }
	}
	var b strings.Builder
	b.WriteString("^")
	for i, seg := range lit.Segments {
		if i > 0 {
			b.WriteString(formatSpecRe)
		}
		b.WriteString(strings.ReplaceAll(regexp.QuoteMeta(seg), "%", "%%?"))
	}
	b.WriteString("$")
	re := regexp.MustCompile(b.String())
	return re.MatchString
}

func TestChineseUITextIsInStringCatalog(t *testing.T) {
	root := repoRoot(t)
	allow := loadAllowList(t, root, "strings-not-in-catalog.txt", 2)
	checked := 0
	for _, ct := range catalogTargets(t, root) {
		var keys []string
		var catalogNames []string
		for _, c := range ct.catalogs {
			catalogNames = append(catalogNames, c.rel)
			for k := range c.Strings {
				keys = append(keys, k)
			}
		}
		for _, rel := range ct.swift {
			sf := lexSwift(rel, readRepoFile(t, root, rel))
			for _, ll := range localizedLiterals(sf) {
				if !hasHan(ll.lit.Text()) {
					continue
				}
				checked++
				if ll.lit.Multiline || ll.lit.Raw {
					t.Errorf("%s:%d: a multi-line or raw string literal in %s cannot be matched with a catalog key by this guard.\n    fix: use a one-line literal, or extend keyMatcher in strings_catalog_test.go.", rel, ll.line, ll.form)
					continue
				}
				match := keyMatcher(ll.lit)
				found := false
				for _, k := range keys {
					if match(k) {
						found = true
						break
					}
				}
				if found || allow.matchExact(rel, ll.lit.Source) {
					continue
				}
				t.Errorf("%s:%d: %s(%q) is Chinese text that is not a key of %s.\n    fix: add the key with an English translation in Xcode (the key is the literal, with %%@ or %%lld for each \\(…)); if it stays untranslated for now, add \"%s | %s | reason\" to scripts/guards/testdata/strings-not-in-catalog.txt.",
					rel, ll.line, ll.form, ll.lit.Source, strings.Join(catalogNames, ", "), rel, ll.lit.Source)
			}
		}
	}
	allow.reportUnused(t)
	t.Logf("checked %d Chinese literals in localized positions", checked)
}

// The literal forms and the key matching. Sample text is made up.
func TestLocalizedLiteralSamples(t *testing.T) {
	src := strings.Join([]string{
		`Text("你好")`,
		`Button("确定") { }`,
		`Label("设置", systemImage: "gear")`,
		`Text("拼接" + name)`,
		`Text(flag ? "开" : "关")`,
		`Text(a.font("不是"))`,
		`Text(verbatim: "原样")`,
		`let s = String(localized: "已连接 \(name)")`,
		`// Text("注释")`,
		`var title: LocalizedStringResource {`,
		`    switch self {`,
		`    case .a: return "甲"`,
		`    default: return "乙"`,
		`    }`,
		`}`,
		`let other = "不是查找"`,
	}, "\n")
	sf := lexSwift("sample.swift", src)
	var got []string
	for _, ll := range localizedLiterals(sf) {
		got = append(got, ll.form+":"+ll.lit.Source)
	}
	want := []string{"Text:你好", "Button:确定", "Label:设置", "Text:开", "Text:关", `String(localized:):已连接 \(name)`, "LocalizedStringResource:甲", "LocalizedStringResource:乙"}
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Errorf("localizedLiterals = %q, want %q", got, want)
	}
	var lit swiftLiteral
	for _, l := range sf.Literals {
		if l.Interpolations > 0 {
			lit = l
		}
	}
	if m := keyMatcher(lit); !m("已连接 %@") || !m("已连接 %lld") || m("已连接") {
		t.Errorf("keyMatcher(%q) does not treat \\(…) as a format specifier", lit.Source)
	}
}
