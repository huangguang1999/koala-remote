package guards

import (
	"bytes"
	"encoding/json"
	"fmt"
	"path"
	"regexp"
	"sort"
	"strconv"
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
//  2. No English value contains Chinese, Japanese or Korean characters, and
//     an English value without plural variations has the same format
//     specifiers as its key (%@, %lld, …, in any order and with or without
//     positions such as %1$@), so it takes the same arguments.
//  3. A Chinese string literal written as Text("…"), Button("…", Label("…",
//     String(localized: "…"), LocalizedStringKey("…") (the whole first
//     argument, or a branch of a ternary that is: Text(c ? "…" : "…")), or
//     returned from a property or function of type LocalizedStringResource,
//     is a key of the target's catalog. Interpolations \(…) match any
//     format specifier (%@, %lld, %1$@, …) in the key.
//  4. The number of Chinese string literals in a target's sources that are
//     not a key of its catalog only goes down (testdata/strings-outside-catalog.txt).
//  5. A localized literal (as in 3) in a Swift package product the target
//     depends on is a key of the target's catalog: String(localized:) and
//     SwiftUI look it up in the app's main bundle.
//  6. A value in a catalog's source language is the key itself, so a device
//     set to that language shows the text written in the code.
//  7. Every Info.plist value with Chinese text (info.properties in
//     project.yml) is localized in the target's InfoPlist.xcstrings, whose
//     source-language value is exactly that text.

type xcTarget struct {
	name     string
	sources  []string
	products []string // Swift package products the target depends on
}

// projectTargets reads the targets, their source paths and the package
// products they depend on from project.yml. It understands the subset
// XcodeGen files here use: a top-level "targets:" map, a "sources:" list per
// target whose items are "- path: <dir>" or "- <dir>", or a single
// "sources: <dir>", and "product: <name>" lines under "dependencies:".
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
			if product, ok := strings.CutPrefix(strings.TrimPrefix(text, "- "), "product:"); ok {
				cur.products = append(cur.products, unquoteYAML(strings.TrimSpace(product)))
				continue
			}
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
	rel            string
	text           string
	SourceLanguage string                  `json:"sourceLanguage"`
	Strings        map[string]catalogEntry `json:"strings"`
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
	catalogs []*stringCatalog // Localizable catalogs, whose keys are the texts in the code
	// InfoPlist catalogs (infoPlistCatalogName), whose keys are Info.plist keys
	// or document type names; see TestInfoPlistTextIsInInfoPlistCatalog.
	infoPlist []*stringCatalog
	swift     []string
	products  []string // package products the target depends on, such as KoalaShared
}

// infoPlistCatalogName is the String Catalog Xcode compiles into
// InfoPlist.strings, which localizes the values of the app's Info.plist.
const infoPlistCatalogName = "InfoPlist.xcstrings"

// allCatalogs returns the Localizable and the InfoPlist catalogs.
func (ct catalogTarget) allCatalogs() []*stringCatalog {
	return append(append([]*stringCatalog{}, ct.catalogs...), ct.infoPlist...)
}

func catalogTargets(t *testing.T, root string) []catalogTarget {
	t.Helper()
	var out []catalogTarget
	for _, tg := range projectTargets(t, root) {
		ct := catalogTarget{name: tg.name, products: tg.products}
		for _, src := range tg.sources {
			if exists, isDir := newCaseExactFS(root).stat(src); !exists || !isDir {
				continue
			}
			for _, rel := range walkRepoFiles(t, root, src, nil) {
				switch {
				case strings.HasSuffix(rel, ".xcstrings"):
					if c := loadCatalog(t, root, rel); path.Base(rel) == infoPlistCatalogName {
						ct.infoPlist = append(ct.infoPlist, c)
					} else {
						ct.catalogs = append(ct.catalogs, c)
					}
				case strings.HasSuffix(rel, ".swift"):
					ct.swift = append(ct.swift, rel)
				}
			}
		}
		if len(ct.catalogs) > 0 || len(ct.infoPlist) > 0 {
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
		for _, c := range ct.allCatalogs() {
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
					if len(en.Variations) == 0 && formatSpecifiers(u.Value) != formatSpecifiers(key) {
						t.Errorf("%s:%d: key %q: the English value %q has the format specifiers [%s], the key has [%s].\n    fix: give the English value one specifier of the same kind for each one in the key (%%1$@, %%2$@ … to change their order).",
							c.rel, line, key, u.Value, formatSpecifiers(u.Value), formatSpecifiers(key))
					}
				}
			}
		}
	}
	allow.reportUnused(t)
	t.Logf("checked %d catalog entries", checked)
}

var formatSpecifierRe = regexp.MustCompile(`%(?:[0-9]+\$)?(?:\.[0-9]+)?(?:lld|ld|lu|llu|d|u|f|@|x|X|%)`)

// formatSpecifiers lists the format specifiers of a catalog string without
// their positions, sorted, so a translation that reorders its arguments with
// %1$@, %2$@ … has the same list as its key.
func formatSpecifiers(s string) string {
	var specs []string
	for _, m := range formatSpecifierRe.FindAllString(s, -1) {
		if i := strings.Index(m, "$"); i >= 0 {
			m = "%" + m[i+1:]
		}
		specs = append(specs, m)
	}
	sort.Strings(specs)
	return strings.Join(specs, " ")
}

func TestFormatSpecifierSamples(t *testing.T) {
	samples := []struct{ a, b string }{
		{"窗口 %@ pt，上限 %@ pt", "Window %1$@ pt, limit %2$@ pt"},
		{"枚举 %@ 遇到未知原始值 %@", "Unknown raw value %2$@ for enum %1$@"},
		{"%lld 个文件", "%lld files"},
		{"100%% 完成", "100%% done"},
		{"%.1f 秒", "%.1f s"},
	}
	for _, s := range samples {
		if formatSpecifiers(s.a) != formatSpecifiers(s.b) {
			t.Errorf("formatSpecifiers(%q) = [%s], formatSpecifiers(%q) = [%s]; want the same", s.a, formatSpecifiers(s.a), s.b, formatSpecifiers(s.b))
		}
	}
	mismatches := []struct{ a, b string }{
		{"端口 %@", "Port"},
		{"%@ 与 %@", "%@ and"},
		{"%lld 个", "%@ items"},
	}
	for _, s := range mismatches {
		if formatSpecifiers(s.a) == formatSpecifiers(s.b) {
			t.Errorf("formatSpecifiers(%q) and formatSpecifiers(%q) are both [%s]; want them to differ", s.a, s.b, formatSpecifiers(s.a))
		}
	}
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

func (ct catalogTarget) keys() []string {
	var keys []string
	for _, c := range ct.catalogs {
		for k := range c.Strings {
			keys = append(keys, k)
		}
	}
	return keys
}

func (ct catalogTarget) catalogNames() string {
	var names []string
	for _, c := range ct.catalogs {
		names = append(names, c.rel)
	}
	return strings.Join(names, ", ")
}

func isCatalogKey(lit swiftLiteral, keys []string) bool {
	match := keyMatcher(lit)
	for _, k := range keys {
		if match(k) {
			return true
		}
	}
	return false
}

// TestChineseTextOutsideCatalogOnlyGoesDown counts, in each Swift file of an
// app target, the string literals with Chinese text that are not a key of the
// target's catalog. Such text cannot be shown in English. What is left is
// text nobody sees (log messages) or text matched against another program's
// output; the count may only go down.
func TestChineseTextOutsideCatalogOnlyGoesDown(t *testing.T) {
	root := repoRoot(t)
	keysByFile := map[string][]string{}
	var files []string
	for _, ct := range catalogTargets(t, root) {
		keys := ct.keys()
		for _, rel := range ct.swift {
			if _, seen := keysByFile[rel]; !seen {
				files = append(files, rel)
			}
			keysByFile[rel] = append(keysByFile[rel], keys...)
		}
	}
	sort.Strings(files)
	rule := ratchetRule{
		name: "chinese-not-in-catalog",
		find: func(sf *swiftFile) []int {
			var offsets []int
			for _, lit := range sf.Literals {
				if hasHan(lit.Text()) && !isCatalogKey(lit, keysByFile[sf.Path]) {
					offsets = append(offsets, lit.Start)
				}
			}
			return offsets
		},
		fix: "text people see goes through the String Catalog: write it as Text(\"…\"), String(localized: \"…\") or a LocalizedStringResource, and add the key with an English translation in Xcode",
	}
	checkRatchet(t, root, "strings-outside-catalog.txt", files, []ratchetRule{rule})
}

// TestPackageTextIsInAppCatalogs checks the localized literals in the Swift
// package products an app target depends on. A package has no String Catalog
// of its own; String(localized:) and SwiftUI look the text up in the app's
// main bundle, so the key belongs in the app's catalog. (koala-mac has no
// catalog, so the same lookup returns the Chinese key there.)
func TestPackageTextIsInAppCatalogs(t *testing.T) {
	root := repoRoot(t)
	checked, products := 0, 0
	for _, ct := range catalogTargets(t, root) {
		keys := ct.keys()
		for _, product := range ct.products {
			products++
			dir := "Sources/" + product
			if exists, isDir := newCaseExactFS(root).stat(dir); !exists || !isDir {
				t.Errorf("project.yml: %s depends on the package product %s, but %s is not a directory.\n    fix: map the product to its source directory in TestPackageTextIsInAppCatalogs (strings_catalog_test.go).",
					ct.name, product, dir)
				continue
			}
			for _, rel := range walkRepoFiles(t, root, dir, nil) {
				if !strings.HasSuffix(rel, ".swift") {
					continue
				}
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
					if !isCatalogKey(ll.lit, keys) {
						t.Errorf("%s:%d: %s(%q) is looked up in the main bundle of %s, but it is not a key of %s.\n    fix: add the key with an English translation to %s.",
							rel, ll.line, ll.form, ll.lit.Source, ct.name, ct.catalogNames(), ct.catalogNames())
					}
				}
			}
		}
	}
	if products == 0 {
		t.Fatalf("project.yml: no app target with a catalog depends on a package product; update projectTargets in strings_catalog_test.go")
	}
	t.Logf("checked %d Chinese literals in localized positions in package products", checked)
}

var positionalArgumentRe = regexp.MustCompile(`%([0-9]+)\$`)

// sourceValueMismatch returns why a value in the catalog's source language is
// not its key, or "" when it is. Positional arguments (%1$@, %2$lld) in
// ascending order are the same text.
func sourceValueMismatch(key, value string) string {
	for i, m := range positionalArgumentRe.FindAllStringSubmatch(value, -1) {
		if m[1] != strconv.Itoa(i+1) {
			return "its arguments are in a different order"
		}
	}
	if positionalArgumentRe.ReplaceAllString(value, "%") != key {
		return "its text differs from the key"
	}
	return ""
}

func TestSourceLanguageValuesAreTheirKeys(t *testing.T) {
	root := repoRoot(t)
	checked := 0
	seen := map[string]bool{}
	for _, ct := range catalogTargets(t, root) {
		for _, c := range ct.catalogs {
			if seen[c.rel] {
				continue
			}
			seen[c.rel] = true
			if c.SourceLanguage == "" {
				t.Errorf("%s: no sourceLanguage; update strings_catalog_test.go if the format changed", c.rel)
				continue
			}
			var keys []string
			for k := range c.Strings {
				keys = append(keys, k)
			}
			sort.Strings(keys)
			for _, key := range keys {
				l, ok := c.Strings[key].Localizations[c.SourceLanguage]
				if !ok {
					continue
				}
				units := stringUnits(l, c.SourceLanguage)
				var where []string
				for w := range units {
					where = append(where, w)
				}
				sort.Strings(where)
				for _, w := range where {
					checked++
					if why := sourceValueMismatch(key, units[w].Value); why != "" {
						t.Errorf("%s:%d: key %q: the %s value %q is not the key (%s), so a device set to %s does not show the text written in the code.\n    fix: delete the %s localization of this key, or make its value the key (positional arguments such as %%1$@ in order are fine).",
							c.rel, c.keyLine(key), key, w, units[w].Value, why, c.SourceLanguage, c.SourceLanguage)
					}
				}
			}
		}
	}
	t.Logf("checked %d source-language values", checked)
}

// Sample values for sourceValueMismatch. Sample text is made up.
func TestSourceValueSamples(t *testing.T) {
	cases := []struct {
		key, value string
		same       bool
	}{
		{"你好", "你好", true},
		{"第 %@ 步：%@", "第 %1$@ 步：%2$@", true},
		{"%lld 个", "%1$lld 个", true},
		{"第 %@ 步：%@", "第 %2$@ 步：%1$@", false},
		{"你好", "您好", false},
	}
	for _, c := range cases {
		if got := sourceValueMismatch(c.key, c.value) == ""; got != c.same {
			t.Errorf("sourceValueMismatch(%q, %q) same = %v, want %v", c.key, c.value, got, c.same)
		}
	}
}

// infoProperty is a string value under info.properties of a target in
// project.yml, at any depth (CFBundleDocumentTypes items included).
type infoProperty struct {
	key, value string
	line       int
}

// infoPlistValueKeyed are the Info.plist keys whose InfoPlist.strings entry
// is keyed by the value itself rather than by the Info.plist key.
var infoPlistValueKeyed = map[string]bool{"CFBundleTypeName": true, "UTTypeDescription": true}

var infoPropertyRe = regexp.MustCompile(`^(?:-\s+)?([A-Za-z_][A-Za-z0-9_]*):\s*(\S.*)$`)

// parseInfoProperties reads the string values under "info:" → "properties:"
// of each target in project.yml. Values that are a list or a map (nothing
// after the colon) are descended into; YAML flow syntax and multi-line
// scalars are not used in this file and are not understood.
func parseInfoProperties(lines []string) map[string][]infoProperty {
	indentOf := func(s string) int { return len(s) - len(strings.TrimLeft(s, " ")) }
	out := map[string][]infoProperty{}
	inTargets := false
	targetIndent, infoIndent, propertiesIndent := -1, -1, -1
	target := ""
	for i, line := range lines {
		text := strings.TrimSpace(line)
		if text == "" || strings.HasPrefix(text, "#") {
			continue
		}
		ind := indentOf(line)
		if ind == 0 {
			inTargets = text == "targets:"
			targetIndent, infoIndent, propertiesIndent, target = -1, -1, -1, ""
			continue
		}
		if !inTargets {
			continue
		}
		if targetIndent < 0 || ind <= targetIndent {
			if strings.HasSuffix(text, ":") && !strings.HasPrefix(text, "-") {
				targetIndent, infoIndent, propertiesIndent = ind, -1, -1
				target = strings.TrimSuffix(text, ":")
			}
			continue
		}
		if propertiesIndent >= 0 && ind <= propertiesIndent {
			propertiesIndent = -1
		}
		if infoIndent >= 0 && ind <= infoIndent {
			infoIndent = -1
		}
		switch {
		case propertiesIndent >= 0:
			m := infoPropertyRe.FindStringSubmatch(text)
			if m == nil {
				continue
			}
			value := m[2]
			if q := value[0]; q == '"' || q == '\'' {
				if end := strings.LastIndexByte(value, q); end > 0 {
					value = value[1:end]
				}
			} else if c := strings.Index(value, " #"); c >= 0 {
				value = strings.TrimSpace(value[:c])
			}
			out[target] = append(out[target], infoProperty{key: m[1], value: value, line: i + 1})
		case infoIndent >= 0 && text == "properties:":
			propertiesIndent = ind
		case text == "info:":
			infoIndent = ind
		}
	}
	return out
}

// TestInfoPlistTextIsInInfoPlistCatalog checks the texts the system shows
// from an app's Info.plist (permission prompts, document type names). Their
// Simplified Chinese text is written in project.yml, which XcodeGen copies
// into the Info.plist; InfoPlist.xcstrings next to the target's Localizable
// catalog gives every other language. Each such value has an entry there,
// under the Info.plist key (under the value itself for a document type name),
// whose source-language value is exactly the text in project.yml; the
// catalog has no other entries.
func TestInfoPlistTextIsInInfoPlistCatalog(t *testing.T) {
	root := repoRoot(t)
	props := parseInfoProperties(readLines(readRepoFile(t, root, "project.yml")))
	if len(props) == 0 {
		t.Fatalf("project.yml: no info.properties found; update parseInfoProperties in strings_catalog_test.go")
	}
	byTarget := map[string]catalogTarget{}
	for _, ct := range catalogTargets(t, root) {
		byTarget[ct.name] = ct
	}
	var targets []string
	for name := range props {
		targets = append(targets, name)
	}
	sort.Strings(targets)
	checked := 0
	for _, name := range targets {
		expected := map[string]infoProperty{}
		var order []string
		for _, p := range props[name] {
			if !hasHan(p.value) {
				continue
			}
			key := p.key
			if infoPlistValueKeyed[p.key] {
				key = p.value
			}
			expected[key] = p
			order = append(order, key)
		}
		catalogs := byTarget[name].infoPlist
		found := map[string]bool{}
		for _, c := range catalogs {
			var keys []string
			for k := range c.Strings {
				keys = append(keys, k)
			}
			sort.Strings(keys)
			for _, key := range keys {
				p, ok := expected[key]
				if !ok {
					t.Errorf("%s:%d: key %q is not a text of the %s Info.plist in project.yml.\n    fix: delete the entry, or add the Info.plist value to info.properties of %s in project.yml.",
						c.rel, c.keyLine(key), key, name, name)
					continue
				}
				found[key] = true
				checked++
				var value string
				if l, ok := c.Strings[key].Localizations[c.SourceLanguage]; ok && l.StringUnit != nil {
					value = l.StringUnit.Value
				}
				if value != p.value {
					t.Errorf("%s:%d: key %q: the %s value %q is not the Info.plist text %q (project.yml:%d), so a device set to %s shows different text.\n    fix: make the %s value exactly the text in project.yml.",
						c.rel, c.keyLine(key), key, c.SourceLanguage, value, p.value, p.line, c.SourceLanguage, c.SourceLanguage)
				}
			}
		}
		for _, key := range order {
			if found[key] {
				continue
			}
			p := expected[key]
			where := "ios/Resources/" + infoPlistCatalogName
			if len(catalogs) > 0 {
				where = catalogs[0].rel
			} else if ct, ok := byTarget[name]; ok && len(ct.catalogs) > 0 {
				where = path.Join(path.Dir(ct.catalogs[0].rel), infoPlistCatalogName)
			}
			t.Errorf("project.yml:%d: %s %s is Chinese text the system shows, but %s has no entry %q for it.\n    fix: add the entry with the project.yml text as its zh-Hans value and an English translation.",
				p.line, name, p.key, where, key)
		}
	}
	t.Logf("checked %d Info.plist texts", checked)
}

// Sample project.yml for parseInfoProperties. Sample text is made up.
func TestInfoPropertySamples(t *testing.T) {
	src := strings.Join([]string{
		`name: Sample`,
		`targets:`,
		`  App:`,
		`    info:`,
		`      path: app/Info.plist`,
		`      properties:`,
		`        CFBundleDisplayName: "Sample"`,
		`        NSCameraUsageDescription: "用于扫码"`,
		`        CFBundleDocumentTypes:`,
		`          - CFBundleTypeName: '文档'`,
		`            LSItemContentTypes:`,
		`              - "public.item"`,
		`        UILaunchScreen: {}`,
		`    settings:`,
		`      base:`,
		`        PRODUCT_NAME: App # comment`,
		`  Tests:`,
		`    type: bundle.unit-test`,
		`schemes:`,
		`  App:`,
		`    info: not a target`,
	}, "\n")
	got := parseInfoProperties(strings.Split(src, "\n"))
	var pairs []string
	for _, p := range got["App"] {
		pairs = append(pairs, fmt.Sprintf("%s=%s@%d", p.key, p.value, p.line))
	}
	want := []string{"CFBundleDisplayName=Sample@7", "NSCameraUsageDescription=用于扫码@8", "CFBundleTypeName=文档@10", "UILaunchScreen={}@13"}
	if strings.Join(pairs, "|") != strings.Join(want, "|") || len(got) != 1 {
		t.Errorf("parseInfoProperties = %v (targets %d), want App: %v", pairs, len(got), want)
	}
}
