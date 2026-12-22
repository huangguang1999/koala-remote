package guards

import (
	"fmt"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"testing"
)

// Guard a: what the documents name exists.
//
//  1. A path in backticks that starts with a top-level entry of the
//     repository exists, with exactly this spelling.
//  2. A test name in a document is the full name of a test function.
//  3. Every file under docs/images/ is used by some document.
//  4. The target of a relative Markdown link, src= or srcset= exists.

// scannedDocs returns the documents the guards read: the top-level guides,
// docs/**/*.md, the relay READMEs, this directory's README and the Markdown
// files at the top of website/ and appstore/. Files that the public export
// drops are skipped.
func scannedDocs(t *testing.T, root string) []string {
	t.Helper()
	ex := loadExportExcludes(t, root)
	var docs []string
	entries, err := os.ReadDir(root)
	if err != nil {
		t.Fatalf("cannot list the repository root: %v", err)
	}
	topLevel := map[string]bool{
		"AGENTS.md": true, "CONTRIBUTING.md": true, "SECURITY.md": true, "LESSONS.md": true,
		"DESIGN.md": true, "CHANGELOG.md": true,
	}
	for _, e := range entries {
		name := e.Name()
		if e.Type().IsRegular() && (topLevel[name] || (strings.HasPrefix(name, "README") && strings.HasSuffix(name, ".md"))) {
			docs = append(docs, name)
		}
	}
	docs = append(docs, walkRepoFiles(t, root, "docs", func(rel string) bool { return strings.HasSuffix(rel, ".md") })...)
	docs = append(docs, walkRepoFiles(t, root, "relay", func(rel string) bool {
		return path.Dir(rel) == "relay" && strings.HasPrefix(path.Base(rel), "README") && strings.HasSuffix(rel, ".md")
	})...)
	if isRegularFile(filepath.Join(root, "scripts", "guards", "README.md")) {
		docs = append(docs, "scripts/guards/README.md")
	}
	for _, dir := range []string{"website", "appstore"} {
		if _, err := os.Stat(filepath.Join(root, dir)); err == nil {
			docs = append(docs, walkRepoFiles(t, root, dir, func(rel string) bool {
				return path.Dir(rel) == dir && strings.HasSuffix(rel, ".md")
			})...)
		}
	}
	var kept []string
	for _, d := range docs {
		if !ex.excluded(d) {
			kept = append(kept, d)
		}
	}
	sort.Strings(kept)
	return kept
}

// mdDoc is one Markdown document split into prose, fenced code and inline
// code spans. All strings keep the length and the newlines of the original, so
// an offset in any of them is an offset in the file.
type mdDoc struct {
	rel    string
	text   string
	starts []int
	prose  string   // fenced blocks blanked out
	fenced string   // only the content of fenced blocks
	noCode string   // prose with inline code spans blanked out
	spans  []mdSpan // inline code spans in prose
}

type mdSpan struct {
	off     int // offset of the opening backtick
	content string
}

func (d *mdDoc) line(off int) int { return lineAt(d.starts, off) }

var fenceRe = regexp.MustCompile("^\\s*(`{3,}|~{3,})")

func parseMarkdown(rel, text string) *mdDoc {
	d := &mdDoc{rel: rel, text: text, starts: lineStarts(text)}
	prose := []byte(text)
	fenced := []byte(text)
	blank(fenced, 0, len(fenced))
	var fence string
	for i, start := range d.starts {
		end := len(text)
		if i+1 < len(d.starts) {
			end = d.starts[i+1]
		}
		line := text[start:end]
		if fence == "" {
			if m := fenceRe.FindStringSubmatch(line); m != nil {
				fence = m[1]
				blank(prose, start, end)
			}
			continue
		}
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, fence[:3]) && strings.Trim(trimmed, fence[:1]) == "" && len(trimmed) >= len(fence) {
			fence = ""
			blank(prose, start, end)
			continue
		}
		blank(prose, start, end)
		copy(fenced[start:end], line)
	}
	d.prose = string(prose)
	d.fenced = string(fenced)
	d.spans = inlineCodeSpans(d.prose)
	noCode := []byte(d.prose)
	for _, s := range d.spans {
		blank(noCode, s.off, s.off+len(s.content)+2)
	}
	d.noCode = string(noCode)
	return d
}

// nextLineIsBlank reports whether the line after the newline at k holds only
// spaces and tabs, which ends a paragraph.
func nextLineIsBlank(text string, k int) bool {
	m := k + 1
	for m < len(text) && (text[m] == ' ' || text[m] == '\t') {
		m++
	}
	return m >= len(text) || text[m] == '\n'
}

// inlineCodeSpans finds CommonMark code spans: a run of n backticks closed by
// the next run of exactly n backticks in the same paragraph.
func inlineCodeSpans(text string) []mdSpan {
	var spans []mdSpan
	n := len(text)
	for i := 0; i < n; {
		if text[i] != '`' {
			i++
			continue
		}
		j := i
		for j < n && text[j] == '`' {
			j++
		}
		width := j - i
		closeAt := -1
		for k := j; k < n; {
			if text[k] != '`' {
				if text[k] == '\n' && nextLineIsBlank(text, k) {
					break
				}
				k++
				continue
			}
			m := k
			for m < n && text[m] == '`' {
				m++
			}
			if m-k == width {
				closeAt = k
				break
			}
			k = m
		}
		if closeAt < 0 {
			i = j
			continue
		}
		content := text[j:closeAt]
		// Keep the span aligned with the file: off is the first backtick,
		// content excludes the delimiters (width may be above one).
		spans = append(spans, mdSpan{off: i + width - 1, content: content})
		i = closeAt + width
	}
	return spans
}

// topLevelEntries lists the names in the repository root, except .git, keyed
// by their lower-case form so that a path whose first component has the wrong
// case (sources/ for Sources/) is still recognised and then reported.
func topLevelEntries(t *testing.T, root string) map[string]string {
	t.Helper()
	entries, err := os.ReadDir(root)
	if err != nil {
		t.Fatalf("cannot list the repository root: %v", err)
	}
	names := map[string]string{}
	for _, e := range entries {
		if e.Name() != ".git" {
			names[strings.ToLower(e.Name())] = e.Name()
		}
	}
	return names
}

// publishedPaths lists every published file and directory, relative to the
// root.
func publishedPaths(t *testing.T, root string) []string {
	t.Helper()
	seen := map[string]bool{}
	var out []string
	for _, f := range walkRepoFiles(t, root, ".", nil) {
		for p := f; p != "."; p = path.Dir(p) {
			if seen[p] {
				break
			}
			seen[p] = true
			out = append(out, p)
		}
	}
	sort.Strings(out)
	return out
}

// pathsEndingWith returns the published paths that end with "/"+suffix.
func pathsEndingWith(all []string, suffix string) []string {
	var out []string
	for _, p := range all {
		if strings.HasSuffix(p, "/"+suffix) {
			out = append(out, p)
		}
	}
	if len(out) > 3 {
		out = append(out[:3], "…")
	}
	return out
}

var (
	lineSuffixRe = regexp.MustCompile(`:\d+(?:[-–]\d+)?(?::\d+)?$`)
	pathTokenRe  = regexp.MustCompile(`^[\p{L}\p{N}_.+@-]+(?:/[\p{L}\p{N}_.+@-]+)*/?$`)
)

// docPathCandidates splits a code span into the tokens that could be a path
// written from the repository root.
func docPathCandidates(content string) []string {
	var out []string
	for _, tok := range strings.Fields(content) {
		tok = strings.TrimLeft(tok, "(\"'")
		tok = strings.TrimRight(tok, ",;)\"'")
		if tok == "" || strings.ContainsAny(tok, "*<{$=\\") || strings.Contains(tok, "://") {
			continue
		}
		if strings.HasPrefix(tok, "/") || strings.HasPrefix(tok, "~") || strings.HasPrefix(tok, "./") || strings.HasPrefix(tok, "../") || strings.HasPrefix(tok, "-") {
			continue
		}
		if i := strings.IndexByte(tok, '#'); i >= 0 {
			tok = tok[:i]
		}
		tok = lineSuffixRe.ReplaceAllString(tok, "")
		if tok == "" || !pathTokenRe.MatchString(tok) {
			continue
		}
		out = append(out, tok)
	}
	return out
}

func TestDocsBacktickPathsExist(t *testing.T) {
	root := repoRoot(t)
	allow := loadAllowList(t, root, "docs-path-prefixes.txt", 1)
	top := topLevelEntries(t, root)
	fsx := newCaseExactFS(root)
	docs := scannedDocs(t, root)
	ex := loadExportExcludes(t, root)
	all := publishedPaths(t, root)
	checked := 0
	for _, rel := range docs {
		d := parseMarkdown(rel, readRepoFile(t, root, rel))
		for _, span := range d.spans {
			for _, tok := range docPathCandidates(span.content) {
				if allow.match(func(f []string) bool { return strings.HasPrefix(tok, f[0]) }) {
					continue
				}
				// A bare name (no '/') is a word as often as a path, and a
				// top-level name without a directory exists by definition.
				if !strings.Contains(tok, "/") {
					continue
				}
				first := strings.SplitN(tok, "/", 2)[0]
				if _, ok := top[strings.ToLower(first)]; !ok {
					if full := pathsEndingWith(all, strings.TrimSuffix(tok, "/")); len(full) > 0 {
						t.Errorf("%s:%d: `%s` is not written from the repository root; it matches %s.\n    fix: write the full path from the repository root (docs/subsystems/README.md, \"Maintain a page\"), or a bare file name in a table or section whose heading names the directory.",
							rel, d.line(span.off), tok, strings.Join(full, ", "))
					}
					continue
				}
				checked++
				exists, isDir := fsx.stat(strings.TrimSuffix(tok, "/"))
				switch {
				case exists && ex.excluded(strings.TrimSuffix(tok, "/")):
					t.Errorf("%s:%d: `%s` exists here but scripts/public-export.exclude keeps it out of the public snapshot, so the public repository names a path it does not have.\n    fix: do not name private files in published documents.",
						rel, d.line(span.off), tok)
				case !exists:
					t.Errorf("%s:%d: `%s` names a path that does not exist (checked with exact case, as on Linux).\n    fix: correct the path, written from the repository root (docs/subsystems/README.md, \"Maintain a page\"); if it is a build output that only exists after a build, add its prefix to scripts/guards/testdata/docs-path-prefixes.txt with a reason.",
						rel, d.line(span.off), tok)
				case strings.HasSuffix(tok, "/") && !isDir:
					t.Errorf("%s:%d: `%s` ends with / but is a file.\n    fix: drop the trailing / or name the directory.", rel, d.line(span.off), tok)
				}
			}
		}
	}
	allow.reportUnused(t)
	t.Logf("checked %d backticked repository paths in %d documents", checked, len(docs))
}

// Test names. A lower-case test… word is an XCTest method and is checked
// wherever it appears. An upper-case Test… word is a Go test and is checked
// only inside code (backticks or a fenced block); in prose it is ordinary
// text, such as the name of Apple's TestFlight service. Either is skipped when
// it is a placeholder in angle brackets (<TestName>) or when the sources
// declare it as something other than a function, such as the Swift class
// TestPatternWindowController.
var (
	swiftTestNameRe = regexp.MustCompile(`\btest[A-Z][A-Za-z0-9_]*\b`)
	goTestNameRe    = regexp.MustCompile(`\bTest[A-Z][A-Za-z0-9_]*\b`)
	funcDefRe       = regexp.MustCompile(`\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*[(<]`)
	nonFuncDeclRe   = regexp.MustCompile(`\b(?:class|struct|enum|protocol|actor|typealias|extension|var|let|case|type|const)\s+([A-Za-z_][A-Za-z0-9_]*)`)
)

// testFunctionNames returns every function name defined in the test trees:
// Tests/, ios/Tests/, relay/ and scripts/guards/. Names are matched whole, so
// a shortened test name in a document does not pass.
func testFunctionNames(t *testing.T, root string) map[string]bool {
	t.Helper()
	names := map[string]bool{}
	for _, dir := range []string{"Tests", "ios/Tests", "relay", "scripts/guards"} {
		for _, rel := range walkRepoFiles(t, root, dir, func(rel string) bool { return hasAnySuffix(rel, ".swift", ".go") }) {
			code := readRepoFile(t, root, rel)
			if strings.HasSuffix(rel, ".swift") {
				code = lexSwift(rel, code).Code
			}
			for _, m := range funcDefRe.FindAllStringSubmatch(code, -1) {
				names[m[1]] = true
			}
		}
	}
	return names
}

// declaredNonFunctionNames returns names the sources declare as a type,
// variable, constant or enum case.
func declaredNonFunctionNames(t *testing.T, root string) map[string]bool {
	t.Helper()
	names := map[string]bool{}
	for _, dir := range []string{"Sources", "ios", "mac", "Tests", "relay"} {
		for _, rel := range walkRepoFiles(t, root, dir, func(rel string) bool { return hasAnySuffix(rel, ".swift", ".go") }) {
			code := readRepoFile(t, root, rel)
			if strings.HasSuffix(rel, ".swift") {
				code = lexSwift(rel, code).Code
			}
			for _, m := range nonFuncDeclRe.FindAllStringSubmatch(code, -1) {
				names[m[1]] = true
			}
		}
	}
	return names
}

func TestDocsTestNamesExist(t *testing.T) {
	root := repoRoot(t)
	funcs := testFunctionNames(t, root)
	others := declaredNonFunctionNames(t, root)
	for _, rel := range scannedDocs(t, root) {
		d := parseMarkdown(rel, readRepoFile(t, root, rel))
		seen := map[string]bool{}
		check := func(name string, off int, text string) {
			if off > 0 && text[off-1] == '<' {
				return
			}
			if funcs[name] || others[name] {
				return
			}
			key := fmt.Sprintf("%s@%d", name, d.line(off))
			if seen[key] {
				return
			}
			seen[key] = true
			t.Errorf("%s:%d: test %s has no function with exactly this name in Tests/, ios/Tests/, relay/ or scripts/guards/.\n    fix: write the full current name of the test (a shortened or renamed name does not count), or remove the reference.",
				rel, d.line(off), name)
		}
		for _, loc := range swiftTestNameRe.FindAllStringIndex(d.text, -1) {
			check(d.text[loc[0]:loc[1]], loc[0], d.text)
		}
		for _, loc := range goTestNameRe.FindAllStringIndex(d.fenced, -1) {
			check(d.fenced[loc[0]:loc[1]], loc[0], d.fenced)
		}
		for _, span := range d.spans {
			for _, loc := range goTestNameRe.FindAllStringIndex(span.content, -1) {
				off := span.off + 1 + loc[0]
				check(span.content[loc[0]:loc[1]], off, d.text)
			}
		}
	}
}

// Links: [text](target), [label]: target, src="…", href="…" and srcset="…".
var (
	inlineLinkRe = regexp.MustCompile(`\]\(\s*(<[^>]*>|[^)\s]+)(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)`)
	refLinkRe    = regexp.MustCompile(`(?m)^[ \t]{0,3}\[[^\]]+\]:[ \t]*(<[^>]*>|\S+)`)
	htmlAttrRe   = regexp.MustCompile(`\b(src|href|srcset)\s*=\s*(?:"([^"]*)"|'([^']*)')`)
	schemeRe     = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9+.-]*:`)
)

type mdLink struct {
	off    int
	target string
}

func markdownLinks(d *mdDoc) []mdLink {
	var links []mdLink
	for _, m := range inlineLinkRe.FindAllStringSubmatchIndex(d.noCode, -1) {
		links = append(links, mdLink{m[2], strings.Trim(d.noCode[m[2]:m[3]], "<>")})
	}
	for _, m := range refLinkRe.FindAllStringSubmatchIndex(d.noCode, -1) {
		links = append(links, mdLink{m[2], strings.Trim(d.noCode[m[2]:m[3]], "<>")})
	}
	for _, m := range htmlAttrRe.FindAllStringSubmatchIndex(d.noCode, -1) {
		valStart, valEnd := m[4], m[5]
		if valStart < 0 {
			valStart, valEnd = m[6], m[7]
		}
		val := d.noCode[valStart:valEnd]
		if d.noCode[m[2]:m[3]] == "srcset" {
			for _, cand := range strings.Split(val, ",") {
				if f := strings.Fields(cand); len(f) > 0 {
					links = append(links, mdLink{valStart, f[0]})
				}
			}
			continue
		}
		links = append(links, mdLink{valStart, val})
	}
	return links
}

// resolveLink returns the repository path a relative link points to, or ""
// when the link is not a relative file link (a URL, mailto: or an anchor).
func resolveLink(docRel, target string) (string, bool) {
	if target == "" || strings.HasPrefix(target, "#") || strings.HasPrefix(target, "//") || schemeRe.MatchString(target) {
		return "", false
	}
	if i := strings.IndexAny(target, "#?"); i >= 0 {
		target = target[:i]
	}
	if target == "" {
		return "", false
	}
	if unescaped, err := url.PathUnescape(target); err == nil {
		target = unescaped
	}
	var p string
	if strings.HasPrefix(target, "/") {
		p = path.Clean(strings.TrimPrefix(target, "/"))
	} else {
		p = path.Clean(path.Join(path.Dir(docRel), target))
	}
	return p, true
}

func TestDocsRelativeLinksResolve(t *testing.T) {
	root := repoRoot(t)
	fsx := newCaseExactFS(root)
	ex := loadExportExcludes(t, root)
	for _, rel := range scannedDocs(t, root) {
		d := parseMarkdown(rel, readRepoFile(t, root, rel))
		for _, l := range markdownLinks(d) {
			p, ok := resolveLink(rel, l.target)
			if !ok {
				continue
			}
			if p == ".." || strings.HasPrefix(p, "../") {
				t.Errorf("%s:%d: link %q points outside the repository.\n    fix: link inside the repository or use a full URL.", rel, d.line(l.off), l.target)
				continue
			}
			if exists, _ := fsx.stat(p); exists && ex.excluded(p) {
				t.Errorf("%s:%d: link %q points to %s, which scripts/public-export.exclude keeps out of the public snapshot, so the link is broken in the public repository.\n    fix: do not link private files from published documents.",
					rel, d.line(l.off), l.target, p)
			} else if !exists {
				t.Errorf("%s:%d: link %q points to %s, which does not exist (checked with exact case, as on Linux).\n    fix: correct the link relative to %s, or remove it.",
					rel, d.line(l.off), l.target, p, path.Dir(rel))
			}
		}
	}
}

func TestDocsImagesAreReferenced(t *testing.T) {
	root := repoRoot(t)
	if exists, isDir := newCaseExactFS(root).stat("docs/images"); !exists || !isDir {
		t.Skip("docs/images does not exist")
	}
	used := map[string]bool{}
	for _, rel := range scannedDocs(t, root) {
		d := parseMarkdown(rel, readRepoFile(t, root, rel))
		for _, l := range markdownLinks(d) {
			if p, ok := resolveLink(rel, l.target); ok {
				used[p] = true
			}
		}
	}
	for _, img := range walkRepoFiles(t, root, "docs/images", nil) {
		if !used[img] {
			t.Errorf("%s: no document links to this file (Markdown image, link, src= or srcset=).\n    fix: reference it from the document that shows it, or delete the file.", img)
		}
	}
}
