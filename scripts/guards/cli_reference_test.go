package guards

import (
	"path"
	"regexp"
	"sort"
	"strings"
	"testing"
)

// Guard c: every command-line flag is documented.
//
//   - Each "--flag" string literal in the Swift sources under Sources/ (the
//     koala-mac command in Sources/KoalaMacCLI and the serve options it hands
//     to MacServerOptions.parseServeArguments in Sources/KoalaMacKit) appears in
//     docs/reference.md as --flag.
//   - Each flag that relay/main.go defines appears in every relay/README*.md
//     as -name.

var swiftFlagRe = regexp.MustCompile(`^--[a-z0-9][a-z0-9-]*$`)

type flagUse struct {
	name string
	file string
	line int
}

// mentionsFlag reports whether text holds flag as a whole token: not preceded
// or followed by a letter, digit or '-', so --test-window does not count for
// --test-window-min-width and -tls does not count for -tls-cert.
func mentionsFlag(text, flag string) bool {
	re := regexp.MustCompile(`(?:^|[^A-Za-z0-9-])` + regexp.QuoteMeta(flag) + `(?:$|[^A-Za-z0-9-])`)
	return re.MatchString(text)
}

func TestKoalaMacFlagsAreInReference(t *testing.T) {
	root := repoRoot(t)
	reference := readRepoFile(t, root, referenceDoc)
	first := map[string]flagUse{}
	for _, rel := range walkRepoFiles(t, root, "Sources", func(rel string) bool { return strings.HasSuffix(rel, ".swift") }) {
		sf := lexSwift(rel, readRepoFile(t, root, rel))
		for _, lit := range sf.Literals {
			if lit.Interpolations > 0 || lit.Multiline {
				continue
			}
			text := lit.Text()
			if !swiftFlagRe.MatchString(text) {
				continue
			}
			if _, seen := first[text]; !seen {
				first[text] = flagUse{name: text, file: rel, line: sf.lineAt(lit.Start)}
			}
		}
	}
	if len(first) == 0 {
		t.Fatalf("no \"--flag\" string literal found under Sources/; update cli_reference_test.go")
	}
	var flags []string
	for f := range first {
		flags = append(flags, f)
	}
	sort.Strings(flags)
	for _, f := range flags {
		if !mentionsFlag(reference, f) {
			u := first[f]
			t.Errorf("%s:%d: flag %s is not in %s.\n    fix: add it to the options table of its subcommand in %s (default and meaning), or remove the flag.",
				u.file, u.line, f, referenceDoc, referenceDoc)
		}
	}
	t.Logf("checked %d koala-mac flags against %s", len(flags), referenceDoc)
}

var (
	goFlagSetRe = regexp.MustCompile(`\b([A-Za-z_][A-Za-z0-9_]*)\s*:?=\s*flag\.NewFlagSet\(`)
	goStringRe  = regexp.MustCompile("^\\s*(?:\"((?:[^\"\\\\]|\\\\.)*)\"|`([^`]*)`)")
)

// relayFlags returns the flags relay/main.go defines on the flag package or
// on a FlagSet: methods ending in Var (StringVar, DurationVar, TextVar, Var,
// …) take the name as their second argument, the others (String, Bool,
// Duration, Func, BoolFunc, …) as their first.
func relayFlags(t *testing.T, root string) []flagUse {
	t.Helper()
	const rel = "relay/main.go"
	src := readRepoFile(t, root, rel)
	starts := lineStarts(src)
	receivers := []string{"flag"}
	for _, m := range goFlagSetRe.FindAllStringSubmatch(src, -1) {
		receivers = append(receivers, regexp.QuoteMeta(m[1]))
	}
	defineRe := regexp.MustCompile(`\b(?:` + strings.Join(receivers, "|") + `)\.((?:Bool|Int|Int64|Uint|Uint64|String|Float64|Duration|Text)?Var|Bool|Int|Int64|Uint|Uint64|String|Float64|Duration|Func|BoolFunc)\(`)
	var out []flagUse
	for _, m := range defineRe.FindAllStringSubmatchIndex(src, -1) {
		method := src[m[2]:m[3]]
		args := src[m[1]:]
		if strings.HasSuffix(method, "Var") {
			comma := topLevelComma(args)
			if comma < 0 {
				continue
			}
			args = args[comma+1:]
		}
		sm := goStringRe.FindStringSubmatch(args)
		if sm == nil {
			t.Errorf("%s:%d: the name of this flag is not a string literal, so the guard cannot read it.\n    fix: pass the flag name as a literal, or extend relayFlags in cli_reference_test.go.",
				rel, lineAt(starts, m[0]))
			continue
		}
		name := sm[1]
		if name == "" {
			name = sm[2]
		}
		out = append(out, flagUse{name: name, file: rel, line: lineAt(starts, m[0])})
	}
	if len(out) == 0 {
		t.Fatalf("%s: no flag definition found; update cli_reference_test.go", rel)
	}
	return out
}

// topLevelComma returns the index of the first ',' outside brackets and
// strings, or -1.
func topLevelComma(s string) int {
	depth := 0
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '(', '[', '{':
			depth++
		case ')', ']', '}':
			if depth == 0 {
				return -1
			}
			depth--
		case '"':
			for i++; i < len(s) && s[i] != '"'; i++ {
				if s[i] == '\\' {
					i++
				}
			}
		case '`':
			for i++; i < len(s) && s[i] != '`'; i++ {
			}
		case ',':
			if depth == 0 {
				return i
			}
		}
	}
	return -1
}

func TestRelayFlagsAreInReadmes(t *testing.T) {
	root := repoRoot(t)
	readmes := walkRepoFiles(t, root, "relay", func(rel string) bool {
		return path.Dir(rel) == "relay" && strings.HasPrefix(path.Base(rel), "README") && strings.HasSuffix(rel, ".md")
	})
	if len(readmes) == 0 {
		t.Fatalf("no relay/README*.md found")
	}
	flags := relayFlags(t, root)
	for _, readme := range readmes {
		text := readRepoFile(t, root, readme)
		for _, f := range flags {
			if !mentionsFlag(text, "-"+f.name) {
				t.Errorf("%s:%d: relay flag -%s is not in %s.\n    fix: add a row for `-%s` to the flags table of %s (default and meaning).",
					f.file, f.line, f.name, readme, f.name, readme)
			}
		}
	}
	t.Logf("checked %d relay flags against %s", len(flags), strings.Join(readmes, ", "))
}
