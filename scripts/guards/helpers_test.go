package guards

import (
	"bufio"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"testing"
)

// rootOverrideEnv names a directory to check instead of the repository this
// package lives in. It must hold AGENTS.md and Package.swift. It is meant for
// "break it on purpose" runs against a modified copy of the tree.
const rootOverrideEnv = "KOALA_GUARDS_ROOT"

var (
	rootOnce sync.Once
	rootDir  string
	rootErr  error
)

// repoRoot returns the repository root: starting at this package's directory
// (go test runs a test binary in its package directory) and walking up, the
// first directory that holds both AGENTS.md and Package.swift. No git command
// is used, so an exported snapshot without .git works the same way.
func repoRoot(t *testing.T) string {
	t.Helper()
	rootOnce.Do(func() { rootDir, rootErr = findRepoRoot() })
	if rootErr != nil {
		t.Fatalf("cannot find the repository root: %v", rootErr)
	}
	return rootDir
}

func isRepoRoot(dir string) bool {
	return isRegularFile(filepath.Join(dir, "AGENTS.md")) && isRegularFile(filepath.Join(dir, "Package.swift"))
}

func isRegularFile(p string) bool {
	info, err := os.Stat(p)
	return err == nil && info.Mode().IsRegular()
}

func findRepoRoot() (string, error) {
	if override := os.Getenv(rootOverrideEnv); override != "" {
		abs, err := filepath.Abs(override)
		if err != nil {
			return "", err
		}
		if !isRepoRoot(abs) {
			return "", fmt.Errorf("%s=%s does not contain both AGENTS.md and Package.swift", rootOverrideEnv, override)
		}
		return abs, nil
	}
	wd, err := os.Getwd()
	if err != nil {
		return "", err
	}
	for dir := wd; ; {
		if isRepoRoot(dir) {
			return dir, nil
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return "", fmt.Errorf("no directory above %s holds both AGENTS.md and Package.swift", wd)
		}
		dir = parent
	}
}

// readRepoFile returns the content of a file given relative to the root.
func readRepoFile(t *testing.T, root, rel string) string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(root, filepath.FromSlash(rel)))
	if err != nil {
		t.Fatalf("cannot read %s: %v", rel, err)
	}
	return string(data)
}

// lineStarts returns the byte offset at which each line of text begins.
func lineStarts(text string) []int {
	starts := []int{0}
	for i := 0; i < len(text); i++ {
		if text[i] == '\n' {
			starts = append(starts, i+1)
		}
	}
	return starts
}

// lineAt returns the 1-based line that holds byte offset off.
func lineAt(starts []int, off int) int {
	return sort.Search(len(starts), func(i int) bool { return starts[i] > off })
}

// ---------------------------------------------------------------------------
// Files that are published.

// exportExcludes reads scripts/public-export.exclude and reports whether a
// path (relative to the root, with forward slashes) is removed from the public
// snapshot. The matching mirrors scripts/export-public.sh: a pattern with *, ?
// or [ is a shell pattern in which * also matches '/', and it matches the path
// itself, anything under it, and for a pattern without '/' the base name; any
// other pattern matches that path and everything under it.
type exportExcludes struct {
	globs []*regexp.Regexp
	base  []*regexp.Regexp
	exact []string
}

var (
	excludesOnce sync.Map // root -> *exportExcludes
)

func loadExportExcludes(t *testing.T, root string) *exportExcludes {
	t.Helper()
	if cached, ok := excludesOnce.Load(root); ok {
		return cached.(*exportExcludes)
	}
	ex := &exportExcludes{}
	text := readRepoFile(t, root, "scripts/public-export.exclude")
	for _, raw := range strings.Split(text, "\n") {
		pat := strings.TrimSpace(strings.TrimSuffix(raw, "\r"))
		if pat == "" || strings.HasPrefix(pat, "#") {
			continue
		}
		pat = strings.TrimPrefix(pat, "./")
		pat = strings.TrimRight(pat, "/")
		if pat == "" {
			continue
		}
		if strings.ContainsAny(pat, "*?[") {
			re := shellPatternRegexp(pat)
			ex.globs = append(ex.globs, regexp.MustCompile(`^`+re+`(?:/.*)?$`))
			if !strings.Contains(pat, "/") {
				ex.base = append(ex.base, regexp.MustCompile(`^`+re+`$`))
			}
		} else {
			ex.exact = append(ex.exact, pat)
		}
	}
	excludesOnce.Store(root, ex)
	return ex
}

// shellPatternRegexp turns a shell case pattern into a regular expression in
// which * and ? also match '/', as they do in a shell `case`.
func shellPatternRegexp(pat string) string {
	var b strings.Builder
	for i := 0; i < len(pat); i++ {
		switch c := pat[i]; c {
		case '*':
			b.WriteString(`.*`)
		case '?':
			b.WriteString(`.`)
		case '[':
			end := strings.IndexByte(pat[i+1:], ']')
			if end < 0 {
				b.WriteString(`\[`)
				continue
			}
			class := pat[i+1 : i+1+end]
			if strings.HasPrefix(class, "!") {
				class = "^" + class[1:]
			}
			b.WriteString("[" + class + "]")
			i += end + 1
		default:
			b.WriteString(regexp.QuoteMeta(string(c)))
		}
	}
	return b.String()
}

func (ex *exportExcludes) excluded(rel string) bool {
	for _, p := range ex.exact {
		if rel == p || strings.HasPrefix(rel, p+"/") {
			return true
		}
	}
	for _, re := range ex.globs {
		if re.MatchString(rel) {
			return true
		}
	}
	base := path.Base(rel)
	for _, re := range ex.base {
		if re.MatchString(base) {
			return true
		}
	}
	return false
}

// ignoredDirs reads the directory rules of the .gitignore in relDir: lines
// that end in '/' and contain no wildcard, such as build/ or /dist/. It
// returns the names ignored anywhere below relDir and the paths (relative to
// the root) ignored exactly. Build output is not published and changes with
// every build, so the walkers below never enter it. File rules and wildcard
// rules are not needed for that and are not read.
func ignoredDirs(root, relDir string) (names map[string]bool, paths map[string]bool) {
	names, paths = map[string]bool{}, map[string]bool{}
	data, err := os.ReadFile(filepath.Join(root, filepath.FromSlash(relDir), ".gitignore"))
	if err != nil {
		return names, paths
	}
	for _, raw := range strings.Split(string(data), "\n") {
		line := strings.TrimSpace(strings.TrimSuffix(raw, "\r"))
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, "!") ||
			!strings.HasSuffix(line, "/") || strings.ContainsAny(line, "*?[\\") {
			continue
		}
		pat := strings.TrimSuffix(line, "/")
		if strings.Contains(strings.TrimPrefix(pat, "/"), "/") || strings.HasPrefix(pat, "/") {
			paths[path.Clean(path.Join(relDir, strings.TrimPrefix(pat, "/")))] = true
		} else {
			names[pat] = true
		}
	}
	return names, paths
}

// walkRepoFiles returns the published regular files under relDir (relative to
// the root, forward slashes), sorted, for which keep returns true. Files that
// scripts/public-export.exclude removes from the public snapshot are left out,
// so the private and the public repository are checked alike.
func walkRepoFiles(t *testing.T, root, relDir string, keep func(rel string) bool) []string {
	t.Helper()
	ex := loadExportExcludes(t, root)
	start := filepath.Join(root, filepath.FromSlash(relDir))
	if _, err := os.Stat(start); err != nil {
		t.Fatalf("cannot read %s: %v", relDir, err)
	}
	// Directory rules of every .gitignore from the root down to relDir, and
	// of those found while walking. A name rule from a nested .gitignore
	// then applies to the rest of the walk, which is broader than git but
	// can only skip more build output.
	ignoredNames := map[string]bool{".git": true}
	ignoredPaths := map[string]bool{}
	addIgnores := func(dir string) {
		names, paths := ignoredDirs(root, dir)
		for n := range names {
			ignoredNames[n] = true
		}
		for p := range paths {
			ignoredPaths[p] = true
		}
	}
	for dir := path.Clean(relDir); ; dir = path.Dir(dir) {
		addIgnores(dir)
		if dir == "." {
			break
		}
	}
	var out []string
	err := filepath.WalkDir(start, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(root, p)
		if err != nil {
			return err
		}
		rel = filepath.ToSlash(rel)
		if d.IsDir() {
			if p != start && (ignoredNames[d.Name()] || ignoredPaths[rel] || ex.excluded(rel)) {
				return filepath.SkipDir
			}
			if p != start {
				addIgnores(rel)
			}
			return nil
		}
		if !d.Type().IsRegular() || ex.excluded(rel) {
			return nil
		}
		if keep == nil || keep(rel) {
			out = append(out, rel)
		}
		return nil
	})
	if err != nil {
		t.Fatalf("cannot walk %s: %v", relDir, err)
	}
	sort.Strings(out)
	return out
}

func hasAnySuffix(s string, suffixes ...string) bool {
	for _, suf := range suffixes {
		if strings.HasSuffix(s, suf) {
			return true
		}
	}
	return false
}

// ---------------------------------------------------------------------------
// Exact-case existence. macOS file systems ignore case by default and Linux
// does not, so a path is only accepted when every component matches a
// directory entry exactly, as it would on the Linux CI runner.

type caseExactFS struct {
	root string
	mu   sync.Mutex
	dirs map[string]map[string]bool // rel dir -> entry name -> is dir
}

func newCaseExactFS(root string) *caseExactFS {
	return &caseExactFS{root: root, dirs: map[string]map[string]bool{}}
}

func (c *caseExactFS) entries(relDir string) map[string]bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if m, ok := c.dirs[relDir]; ok {
		return m
	}
	m := map[string]bool{}
	list, err := os.ReadDir(filepath.Join(c.root, filepath.FromSlash(relDir)))
	if err == nil {
		for _, e := range list {
			isDir := e.IsDir()
			if e.Type()&fs.ModeSymlink != 0 {
				if info, err := os.Stat(filepath.Join(c.root, filepath.FromSlash(relDir), e.Name())); err == nil {
					isDir = info.IsDir()
				}
			}
			m[e.Name()] = isDir
		}
	}
	c.dirs[relDir] = m
	return m
}

// stat reports whether rel (cleaned, relative to the root) exists with exactly
// this spelling, and whether it is a directory.
func (c *caseExactFS) stat(rel string) (exists, isDir bool) {
	rel = path.Clean(rel)
	if rel == "." {
		return true, true
	}
	dir := "."
	parts := strings.Split(rel, "/")
	for i, part := range parts {
		entries := c.entries(dir)
		d, ok := entries[part]
		if !ok {
			return false, false
		}
		if i == len(parts)-1 {
			return true, d
		}
		if !d {
			return false, false
		}
		if dir == "." {
			dir = part
		} else {
			dir = dir + "/" + part
		}
	}
	return false, false
}

// ---------------------------------------------------------------------------
// Allow lists in testdata/.
//
// One entry per line, fields separated by " | ". The last field is the reason
// and must not be empty. Lines starting with # and blank lines are ignored.
// An entry that no longer matches anything fails the test, so the list only
// holds exceptions that still exist.

type allowEntry struct {
	fields []string
	reason string
	line   int
	used   bool
}

type allowList struct {
	file    string
	entries []*allowEntry
}

func loadAllowList(t *testing.T, root, name string, keyFields int) *allowList {
	t.Helper()
	rel := "scripts/guards/testdata/" + name
	text := readRepoFile(t, root, rel)
	al := &allowList{file: rel}
	for i, raw := range strings.Split(text, "\n") {
		line := strings.TrimSpace(strings.TrimSuffix(raw, "\r"))
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		parts := strings.Split(line, " | ")
		for j := range parts {
			parts[j] = strings.TrimSpace(parts[j])
		}
		if len(parts) != keyFields+1 || parts[len(parts)-1] == "" {
			t.Errorf("%s:%d: an entry needs %d field(s) and a reason, separated by \" | \"; got %q",
				rel, i+1, keyFields, line)
			continue
		}
		al.entries = append(al.entries, &allowEntry{fields: parts[:keyFields], reason: parts[keyFields], line: i + 1})
	}
	return al
}

// match reports whether an entry matches; matching marks the entry as used.
func (al *allowList) match(pred func(fields []string) bool) bool {
	found := false
	for _, e := range al.entries {
		if pred(e.fields) {
			e.used = true
			found = true
		}
	}
	return found
}

func (al *allowList) matchExact(keys ...string) bool {
	return al.match(func(fields []string) bool {
		if len(fields) != len(keys) {
			return false
		}
		for i := range keys {
			if fields[i] != keys[i] {
				return false
			}
		}
		return true
	})
}

func (al *allowList) reportUnused(t *testing.T) {
	t.Helper()
	for _, e := range al.entries {
		if !e.used {
			t.Errorf("%s:%d: allow entry %q no longer matches anything.\n    fix: delete this line; the exception it describes is gone.",
				al.file, e.line, strings.Join(e.fields, " | "))
		}
	}
}

// ---------------------------------------------------------------------------
// Ratchet baselines in testdata/: "<path> <rule> <count>" per line.

type baselineKey struct{ path, rule string }

func loadBaseline(t *testing.T, root, name string) (map[baselineKey]int, map[baselineKey]int) {
	t.Helper()
	rel := "scripts/guards/testdata/" + name
	text := readRepoFile(t, root, rel)
	counts := map[baselineKey]int{}
	lines := map[baselineKey]int{}
	for i, raw := range strings.Split(text, "\n") {
		line := strings.TrimSpace(strings.TrimSuffix(raw, "\r"))
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		f := strings.Fields(line)
		n, err := strconv.Atoi(valueAt(f, 2))
		if len(f) != 3 || err != nil || n <= 0 {
			t.Errorf("%s:%d: expected \"<path> <rule> <count>\" with a positive count, got %q", rel, i+1, line)
			continue
		}
		k := baselineKey{f[0], f[1]}
		if _, dup := counts[k]; dup {
			t.Errorf("%s:%d: %s %s is listed twice; keep one line", rel, i+1, f[0], f[1])
		}
		counts[k] = n
		lines[k] = i + 1
	}
	return counts, lines
}

func valueAt(f []string, i int) string {
	if i < len(f) {
		return f[i]
	}
	return ""
}

// ratchetRule describes one counted pattern for checkRatchet: a regular
// expression matched against the code with comments and string contents
// blanked out, or, when find is set, a function that returns the offsets of
// the occurrences in a file.
type ratchetRule struct {
	name string
	re   *regexp.Regexp
	find func(sf *swiftFile) []int
	fix  string // how to remove an occurrence
}

// checkRatchet counts each rule in each file (on code with comments and
// string contents blanked out) and compares the counts with a baseline that
// may only go down. A count above the baseline fails with the lines found; a
// count below it fails too, so the baseline is lowered in the same change.
func checkRatchet(t *testing.T, root, baselineName string, files []string, rules []ratchetRule) {
	t.Helper()
	baseline, baselineLines := loadBaseline(t, root, baselineName)
	baselineRel := "scripts/guards/testdata/" + baselineName
	found := map[baselineKey][]int{}
	for _, rel := range files {
		sf := lexSwift(rel, readRepoFile(t, root, rel))
		for _, r := range rules {
			var offsets []int
			if r.find != nil {
				offsets = r.find(sf)
			} else {
				for _, loc := range r.re.FindAllStringIndex(sf.Code, -1) {
					offsets = append(offsets, loc[0])
				}
			}
			for _, off := range offsets {
				k := baselineKey{rel, r.name}
				found[k] = append(found[k], sf.lineAt(off))
			}
		}
	}
	ruleFix := map[string]string{}
	for _, r := range rules {
		ruleFix[r.name] = r.fix
	}
	keys := map[baselineKey]bool{}
	for k := range found {
		keys[k] = true
	}
	for k := range baseline {
		keys[k] = true
	}
	var sorted []baselineKey
	for k := range keys {
		sorted = append(sorted, k)
	}
	sort.Slice(sorted, func(i, j int) bool {
		if sorted[i].path != sorted[j].path {
			return sorted[i].path < sorted[j].path
		}
		return sorted[i].rule < sorted[j].rule
	})
	for _, k := range sorted {
		lines := found[k]
		have, want := len(lines), baseline[k]
		if _, known := ruleFix[k.rule]; !known {
			t.Errorf("%s:%d: unknown rule %q; known rules are listed in scripts/guards/README.md",
				baselineRel, baselineLines[k], k.rule)
			continue
		}
		switch {
		case have > want:
			t.Errorf("%s:%s: %s: %d occurrence(s), the baseline in %s allows %d.\n    fix: %s\n    If this one cannot be avoided, raise the count in %s in the same change and say why in the pull request.",
				k.path, joinInts(lines), k.rule, have, baselineRel, want, ruleFix[k.rule], baselineRel)
		case have < want:
			if have == 0 {
				t.Errorf("%s:%d: %s %s: no occurrence is left (baseline %d).\n    fix: delete this line from the baseline; it only goes down.",
					baselineRel, baselineLines[k], k.path, k.rule, want)
			} else {
				t.Errorf("%s:%d: %s %s: %d occurrence(s) now (lines %s), baseline %d.\n    fix: lower the count in this line to %d; the baseline only goes down.",
					baselineRel, baselineLines[k], k.path, k.rule, have, joinInts(lines), want, have)
			}
		}
	}
}

func joinInts(v []int) string {
	s := make([]string, len(v))
	for i, n := range v {
		s[i] = strconv.Itoa(n)
	}
	return strings.Join(s, ",")
}

// ---------------------------------------------------------------------------
// A small Swift lexer: enough to tell code from comments and string literals.

type swiftLiteral struct {
	Start, End     int      // byte offsets: first '#' or '"', and just after the closing delimiter
	Segments       []string // decoded text between interpolations; len = Interpolations+1
	Source         string   // the literal's content as written, without delimiters
	Interpolations int
	Multiline      bool
	Raw            bool
	Terminated     bool
}

// Text returns the decoded text of the literal with every interpolation
// removed.
func (l swiftLiteral) Text() string { return strings.Join(l.Segments, "") }

type swiftFile struct {
	Path     string
	Src      string
	Code     string // Src with comments and string contents replaced by spaces; newlines kept
	Literals []swiftLiteral
	starts   []int
}

func (f *swiftFile) lineAt(off int) int { return lineAt(f.starts, off) }

func lexSwift(path, src string) *swiftFile {
	code := []byte(src)
	f := &swiftFile{Path: path, Src: src, starts: lineStarts(src)}
	n := len(src)
	for i := 0; i < n; {
		c := src[i]
		switch {
		case c == '/' && i+1 < n && src[i+1] == '/':
			end := strings.IndexByte(src[i:], '\n')
			if end < 0 {
				end = n
			} else {
				end += i
			}
			blank(code, i, end)
			i = end
		case c == '/' && i+1 < n && src[i+1] == '*':
			end := skipBlockComment(src, i)
			blank(code, i, end)
			i = end
		case c == '"' || (c == '#' && rawStringStart(src, i)):
			lit := parseSwiftString(src, i)
			f.Literals = append(f.Literals, lit)
			blank(code, i+1, lit.End-1)
			i = lit.End
		default:
			i++
		}
	}
	f.Code = string(code)
	return f
}

func blank(b []byte, from, to int) {
	for i := from; i < to && i < len(b); i++ {
		if b[i] != '\n' {
			b[i] = ' '
		}
	}
}

func rawStringStart(src string, i int) bool {
	j := i
	for j < len(src) && src[j] == '#' {
		j++
	}
	return j > i && j < len(src) && src[j] == '"'
}

// skipBlockComment returns the offset just after the block comment at i;
// Swift block comments nest.
func skipBlockComment(src string, i int) int {
	depth := 0
	for j := i; j+1 < len(src); j++ {
		switch {
		case src[j] == '/' && src[j+1] == '*':
			depth++
			j++
		case src[j] == '*' && src[j+1] == '/':
			depth--
			j++
			if depth == 0 {
				return j + 1
			}
		}
	}
	return len(src)
}

func parseSwiftString(src string, i int) swiftLiteral {
	n := len(src)
	hashes := 0
	for i+hashes < n && src[i+hashes] == '#' {
		hashes++
	}
	j := i + hashes
	lit := swiftLiteral{Start: i, Raw: hashes > 0}
	if strings.HasPrefix(src[j:], `"""`) {
		lit.Multiline = true
		j += 3
	} else {
		j++
	}
	contentStart := j
	closer := `"` + strings.Repeat("#", hashes)
	if lit.Multiline {
		closer = `"""` + strings.Repeat("#", hashes)
	}
	escape := `\` + strings.Repeat("#", hashes)
	var seg strings.Builder
	contentEnd := n
	for j < n {
		if strings.HasPrefix(src[j:], closer) {
			lit.Terminated = true
			contentEnd = j
			j += len(closer)
			break
		}
		if !lit.Multiline && src[j] == '\n' {
			contentEnd = j
			break
		}
		if strings.HasPrefix(src[j:], escape) && j+len(escape) < n {
			k := j + len(escape)
			if src[k] == '(' {
				lit.Segments = append(lit.Segments, seg.String())
				seg.Reset()
				lit.Interpolations++
				j = skipBalancedParens(src, k)
				continue
			}
			switch src[k] {
			case 'n':
				seg.WriteByte('\n')
			case 't':
				seg.WriteByte('\t')
			case 'r':
				seg.WriteByte('\r')
			case '0':
				seg.WriteByte(0)
			case 'u':
				if k+1 < n && src[k+1] == '{' {
					if end := strings.IndexByte(src[k:], '}'); end > 0 {
						if v, err := strconv.ParseUint(src[k+2:k+end], 16, 32); err == nil {
							seg.WriteRune(rune(v))
							j = k + end + 1
							continue
						}
					}
				}
				seg.WriteByte('u')
			case '\n':
				// Line continuation in a multi-line literal.
			default:
				seg.WriteByte(src[k])
			}
			j = k + 1
			continue
		}
		seg.WriteByte(src[j])
		j++
	}
	if j > n {
		j = n
	}
	lit.Segments = append(lit.Segments, seg.String())
	lit.Source = src[contentStart:contentEnd]
	lit.End = j
	return lit
}

// skipBalancedParens returns the offset just after the ')' that closes the
// '(' at k, skipping nested string literals.
func skipBalancedParens(src string, k int) int {
	depth := 0
	for j := k; j < len(src); {
		c := src[j]
		switch {
		case c == '(':
			depth++
		case c == ')':
			depth--
			if depth == 0 {
				return j + 1
			}
		case c == '"' || (c == '#' && rawStringStart(src, j)):
			j = parseSwiftString(src, j).End
			continue
		case c == '\n':
			// An unterminated interpolation ends the literal's line.
			return j
		}
		j++
	}
	return len(src)
}

// readLines splits text into lines without the trailing newline.
func readLines(text string) []string {
	var out []string
	sc := bufio.NewScanner(strings.NewReader(text))
	sc.Buffer(make([]byte, 1024*1024), 16*1024*1024)
	for sc.Scan() {
		out = append(out, sc.Text())
	}
	return out
}
