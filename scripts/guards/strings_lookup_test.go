package guards

import (
	"regexp"
	"sort"
	"strings"
	"testing"
)

// The checks in strings_catalog_test.go find Chinese text that is not a key of
// the String Catalog. Text that is a key can still reach the screen without a
// lookup: a literal passed to a parameter of type String is shown as written,
// in Chinese on every device, and so is a KoalaShared text that is Chinese on
// purpose because the Mac's logs print it. The two rules here count both, in
// the Swift files of the app targets, against a baseline that only goes down
// (testdata/strings-not-looked-up.txt):
//
//  1. catalog-key-not-looked-up: a string literal whose text is a key of the
//     target's catalog, but that is not in a position where Swift or SwiftUI
//     looks it up. Looked-up positions are the forms of
//     TestChineseUITextIsInStringCatalog; the first argument of a SwiftUI view
//     or modifier that takes a LocalizedStringKey title (swiftUITitleViews,
//     swiftUITitleModifiers); an argument to a parameter of type
//     LocalizedStringKey or LocalizedStringResource of a function or
//     initializer declared in the target; and the value of a constant or
//     variable declared with one of those types. In each case the literal is
//     the whole argument or one branch of a ternary that is.
//  2. chinese-only-shared-text: a call of a KoalaShared API whose text is
//     Chinese on every device (ConnectionErrorFormatter.format and its USB and
//     rejection variants, userFacingMessage, macLogReason, chineseText). The
//     apps use the lookups in ios/StreamCore/SharedErrorText.swift,
//     ios/StreamCore/ProtocolReasonText.swift and
//     Sources/KoalaMacKit/MacAppLocalizedText.swift instead.
//
// What no rule sees: a String that does not start as a literal in the app
// (a value returned by KoalaShared, such as an error's localizedDescription,
// passed to Text(_:) or a String parameter). Finding it needs the type of
// every expression, which a lexer does not have.

// swiftUITitleViews are SwiftUI views whose first unlabeled argument is a
// LocalizedStringKey when it is a string literal.
var swiftUITitleViews = map[string]bool{
	"Toggle": true, "TextField": true, "SecureField": true, "Picker": true, "Section": true, "Menu": true,
	"Link": true, "Stepper": true, "DatePicker": true, "LabeledContent": true, "NavigationLink": true,
	"ProgressView": true, "ShareLink": true, "ColorPicker": true, "GroupBox": true, "DisclosureGroup": true,
	"ControlGroup": true, "ContentUnavailableView": true,
}

// swiftUITitleModifiers are SwiftUI modifiers whose first unlabeled argument
// is a LocalizedStringKey when it is a string literal.
var swiftUITitleModifiers = map[string]bool{
	"navigationTitle": true, "alert": true, "confirmationDialog": true, "accessibilityLabel": true,
	"accessibilityHint": true, "accessibilityValue": true, "help": true, "badge": true,
}

var (
	funcDeclRe           = regexp.MustCompile(`\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>{}()]*>)?\s*\(`)
	initDeclRe           = regexp.MustCompile(`\binit[?!]?\s*(?:<[^>{}()]*>)?\s*\(`)
	typeDeclRe           = regexp.MustCompile(`\b(?:struct|class|enum|actor|extension)\s+([A-Za-z_][A-Za-z0-9_.]*)[^{};]*\{`)
	argLabelRe           = regexp.MustCompile(`^([A-Za-z_][A-Za-z0-9_]*)\s*:\s*`)
	localizedTypeRe      = regexp.MustCompile(`\b(?:LocalizedStringKey|LocalizedStringResource)\b`)
	localizedValueDeclRe = regexp.MustCompile(`:\s*(?:LocalizedStringKey|LocalizedStringResource)\??\s*=\s*$`)
	chineseOnlySharedRe  = regexp.MustCompile(`\bConnectionErrorFormatter\s*\.\s*(?:format|formatUSBListenerError|formatAuthenticationRejection)\s*\(|\.\s*(?:userFacingMessage|macLogReason|chineseText)\b`)
)

// matchingParen returns the offset of the ')' that closes the '(' at open.
func matchingParen(code string, open int) int {
	depth := 0
	for i := open; i < len(code); i++ {
		switch code[i] {
		case '(':
			depth++
		case ')':
			depth--
			if depth == 0 {
				return i
			}
		}
	}
	return len(code)
}

// splitParameters splits a parameter list at the commas that are not inside
// brackets or generic arguments.
func splitParameters(s string) []string {
	var parts []string
	depth, start := 0, 0
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '(', '[', '{', '<':
			depth++
		case ')', ']', '}', '>':
			if i > 0 && s[i] == '>' && s[i-1] == '-' {
				continue // the arrow of a function type
			}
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

// localizedParameters returns "callee|label" for each parameter of type
// LocalizedStringKey or LocalizedStringResource declared in files: a function
// by its name, an initializer by the name of the type around it, and "_" as
// the label of a parameter without one.
func localizedParameters(files []*swiftFile) map[string]bool {
	params := map[string]bool{}
	for _, sf := range files {
		code := sf.Code
		type body struct {
			name       string
			start, end int
		}
		var types []body
		for _, m := range typeDeclRe.FindAllStringSubmatchIndex(code, -1) {
			name := code[m[2]:m[3]]
			if i := strings.LastIndexByte(name, '.'); i >= 0 {
				name = name[i+1:]
			}
			open := m[1] - 1
			types = append(types, body{name, open, matchingBrace(code, open)})
		}
		typeAt := func(off int) string {
			name, size := "", len(code)+1
			for _, b := range types {
				if off > b.start && off < b.end && b.end-b.start < size {
					name, size = b.name, b.end-b.start
				}
			}
			return name
		}
		add := func(callee string, open int) {
			if callee == "" {
				return
			}
			for _, p := range splitParameters(code[open+1 : matchingParen(code, open)]) {
				colon := strings.IndexByte(p, ':')
				if colon < 0 {
					continue
				}
				names := strings.Fields(p[:colon])
				typ := p[colon+1:]
				if eq := strings.IndexByte(typ, '='); eq >= 0 {
					typ = typ[:eq]
				}
				if len(names) == 0 || !localizedTypeRe.MatchString(typ) {
					continue
				}
				params[callee+"|"+names[0]] = true
			}
		}
		for _, m := range funcDeclRe.FindAllStringSubmatchIndex(code, -1) {
			add(code[m[2]:m[3]], m[1]-1)
		}
		for _, m := range initDeclRe.FindAllStringIndex(code, -1) {
			if m[0] > 0 && code[m[0]-1] == '.' {
				continue // a call such as .init(…) or super.init(…)
			}
			add(typeAt(m[0]), m[1]-1)
		}
	}
	return params
}

// calleeName returns the identifier before the '(' at open and whether it is
// a member (preceded by '.', as a modifier is).
func calleeName(code string, open int) (string, bool) {
	j := open
	for j > 0 && isIdentByte(code[j-1]) {
		j--
	}
	k := j
	for k > 0 && (code[k-1] == ' ' || code[k-1] == '\t' || code[k-1] == '\n' || code[k-1] == '\r') {
		k--
	}
	return code[j:open], k > 0 && code[k-1] == '.'
}

// lookedUpArgument reports whether lit is the whole argument (or one branch
// of a ternary that is) of a SwiftUI title, of a parameter in params, or the
// value of a declaration of a localized type.
func lookedUpArgument(sf *swiftFile, lit swiftLiteral, params map[string]bool) bool {
	code := sf.Code
	after := strings.TrimLeft(code[lit.End:], " \t\r\n")
	endsArg := strings.HasPrefix(after, ")") || strings.HasPrefix(after, ",")
	if localizedValueDeclRe.MatchString(code[max(0, lit.Start-200):lit.Start]) {
		return true
	}
	open, _ := enclosingCall(code, lit.Start)
	if open < 0 {
		return false
	}
	argStart, depth := open+1, 0
	for i := open + 1; i < lit.Start; i++ {
		switch code[i] {
		case '(', '[', '{':
			depth++
		case ')', ']', '}':
			depth--
		case ',':
			if depth == 0 {
				argStart = i + 1
			}
		}
	}
	arg := strings.TrimSpace(code[argStart:lit.Start])
	label := "_"
	if m := argLabelRe.FindStringSubmatch(arg); m != nil {
		label = m[1]
		arg = strings.TrimSpace(arg[len(m[0]):])
	}
	whole := (arg == "" && endsArg) ||
		(ternaryFirstRe.MatchString(arg) && strings.HasPrefix(after, ":")) ||
		(ternarySecondRe.MatchString(arg) && endsArg)
	if !whole {
		return false
	}
	name, member := calleeName(code, open)
	if label == "_" && argStart == open+1 {
		if (member && swiftUITitleModifiers[name]) || (!member && swiftUITitleViews[name]) {
			return true
		}
	}
	return params[name+"|"+label]
}

// notLookedUpKeys returns the offsets of the literals in sf whose text is a
// catalog key but that nothing looks up.
func notLookedUpKeys(sf *swiftFile, keys []string, params map[string]bool) []int {
	localized := map[int]bool{}
	for _, ll := range localizedLiterals(sf) {
		localized[ll.lit.Start] = true
	}
	var offsets []int
	for _, lit := range sf.Literals {
		if !hasHan(lit.Text()) || localized[lit.Start] || !isCatalogKey(lit, keys) {
			continue
		}
		if !lookedUpArgument(sf, lit, params) {
			offsets = append(offsets, lit.Start)
		}
	}
	return offsets
}

func TestCatalogKeysAreLookedUp(t *testing.T) {
	root := repoRoot(t)
	keysByFile := map[string][]string{}
	paramsByFile := map[string]map[string]bool{}
	var files []string
	for _, ct := range catalogTargets(t, root) {
		var sources []*swiftFile
		for _, rel := range ct.swift {
			sources = append(sources, lexSwift(rel, readRepoFile(t, root, rel)))
		}
		params := localizedParameters(sources)
		keys := ct.keys()
		for _, rel := range ct.swift {
			if _, seen := keysByFile[rel]; !seen {
				files = append(files, rel)
				paramsByFile[rel] = map[string]bool{}
			}
			keysByFile[rel] = append(keysByFile[rel], keys...)
			for p := range params {
				paramsByFile[rel][p] = true
			}
		}
	}
	sort.Strings(files)
	rules := []ratchetRule{
		{
			name: "catalog-key-not-looked-up",
			find: func(sf *swiftFile) []int {
				return notLookedUpKeys(sf, keysByFile[sf.Path], paramsByFile[sf.Path])
			},
			fix: "the literal is a catalog key, but it is passed as a plain String and shown in Chinese on every device: write String(localized: \"…\"), or declare the parameter as LocalizedStringResource (or LocalizedStringKey for a SwiftUI view)",
		},
		{
			name: "chinese-only-shared-text",
			re:   chineseOnlySharedRe,
			fix:  "this KoalaShared text is Chinese on every device because the Mac's logs print it: on the iPhone use ConnectionErrorFormatter.localizedText, localizedUSBListenerText or the localizedText of the value (ios/StreamCore/SharedErrorText.swift, ProtocolReasonText.swift); in the menu bar app the lookups in Sources/KoalaMacKit/MacAppLocalizedText.swift",
		},
	}
	checkRatchet(t, root, "strings-not-looked-up.txt", files, rules)
}

func TestLookedUpArgumentSamples(t *testing.T) {
	src := strings.Join([]string{
		`struct Tag: View {`,
		`    init(_ key: LocalizedStringKey, tone: Int = 0) {}`,
		`}`,
		`func row(label: LocalizedStringResource, value: String) {}`,
		`func showToast(_ text: String) {}`,
		`func icon(_ name: String, accessibilityLabel: LocalizedStringResource) {}`,
		`let a = Toggle("开关", isOn: $on)`,
		`let b = view.navigationTitle("文件")`,
		`let c = Tag("连接中", tone: 1)`,
		`let d = Tag(ready ? "就绪" : "重试中")`,
		`let e = row(label: "延迟", value: "x")`,
		`let f = icon("xmark", accessibilityLabel: "关闭")`,
		`let g: LocalizedStringResource = "标题"`,
		`showToast("已连接")`,
		`let h = row(label: "延迟" + suffix, value: "x")`,
		`let i = Tag(verbatim: "原样")`,
		`let j = "设置"`,
		`let k = ConnectionErrorFormatter.format(error)`,
		`let l = error.userFacingMessage`,
	}, "\n")
	sf := lexSwift("sample.swift", src)
	params := localizedParameters([]*swiftFile{sf})
	for _, want := range []string{"Tag|_", "row|label", "icon|accessibilityLabel"} {
		if !params[want] {
			t.Errorf("localizedParameters is missing %q; got %v", want, params)
		}
	}
	if params["showToast|_"] || params["row|value"] || params["icon|_"] {
		t.Errorf("localizedParameters has a String parameter: %v", params)
	}
	var keys []string
	for _, lit := range sf.Literals {
		if hasHan(lit.Text()) {
			keys = append(keys, lit.Text())
		}
	}
	var got []string
	for _, off := range notLookedUpKeys(sf, keys, params) {
		for _, lit := range sf.Literals {
			if lit.Start == off {
				got = append(got, lit.Text())
			}
		}
	}
	want := []string{"已连接", "延迟", "原样", "设置"}
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Errorf("notLookedUpKeys = %q, want %q", got, want)
	}
	if n := len(chineseOnlySharedRe.FindAllString(sf.Code, -1)); n != 2 {
		t.Errorf("chineseOnlySharedRe found %d calls, want 2", n)
	}
}
