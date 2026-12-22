package guards

import (
	"bytes"
	"fmt"
	"math"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
)

// Guard h: the website in website/ keeps the promises its privacy policy
// makes and stays readable (website/README.md).
//
//   - It loads nothing from another site and runs no script: no <script>,
//     <style>, style= or on…= attribute, no embedded frames or forms, no
//     external URL in src, srcset or a <link>, no CSS @import or external
//     url(). An <a href> may leave the site only for an address listed in
//     testdata/website-external-links.txt.
//   - Every link inside the site resolves, with exact case, to a file under
//     website/, and every #fragment to an id on the target page.
//   - Every page has a lang, a title and a viewport, exists in both
//     languages (Chinese at the root, English under en/) and links to its
//     other language with hreflang.
//   - Every <img> has alt text; an empty alt needs aria-hidden="true".
//   - Text colors in assets/site.css reach 4.5:1 against the backgrounds
//     they are drawn on, in the light and the dark palette, and rules use
//     only the checked custom properties for color and background.
//   - The diagrams in website/assets/ are byte-identical to docs/images/.
//
// Tags are read with a small lexer that understands quoted attribute values
// (a placeholder such as <owner>/<repo> may appear inside one). Tags inside
// comments are read too, so the commented-out templates that build.sh turns
// on are checked like live markup.

const websiteRoot = "website"

type htmlAttr struct {
	name, value string
	hasValue    bool
}

type htmlTag struct {
	name  string
	attrs []htmlAttr
	line  int
}

func (t htmlTag) attr(name string) (string, bool) {
	for _, a := range t.attrs {
		if a.name == name {
			return a.value, true
		}
	}
	return "", false
}

// lexHTMLTags returns the start tags of src in order. Text, end tags,
// comment delimiters and doctype are skipped.
func lexHTMLTags(src string) []htmlTag {
	starts := lineStarts(src)
	var tags []htmlTag
	isNameChar := func(c byte) bool {
		return c == '-' || c == ':' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
	}
	isSpace := func(c byte) bool { return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' }
	for i := 0; i < len(src); i++ {
		if src[i] != '<' || i+1 >= len(src) {
			continue
		}
		c := src[i+1]
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) {
			continue
		}
		j := i + 1
		for j < len(src) && isNameChar(src[j]) {
			j++
		}
		tag := htmlTag{name: strings.ToLower(src[i+1 : j]), line: lineAt(starts, i)}
		for j < len(src) {
			for j < len(src) && isSpace(src[j]) {
				j++
			}
			if j >= len(src) {
				break
			}
			if src[j] == '>' {
				break
			}
			if src[j] == '/' {
				j++
				continue
			}
			k := j
			for k < len(src) && !isSpace(src[k]) && src[k] != '=' && src[k] != '>' && src[k] != '/' {
				k++
			}
			attr := htmlAttr{name: strings.ToLower(src[j:k])}
			j = k
			for j < len(src) && isSpace(src[j]) {
				j++
			}
			if j < len(src) && src[j] == '=' {
				j++
				for j < len(src) && isSpace(src[j]) {
					j++
				}
				attr.hasValue = true
				if j < len(src) && (src[j] == '"' || src[j] == '\'') {
					q := src[j]
					end := strings.IndexByte(src[j+1:], q)
					if end < 0 {
						end = len(src) - j - 1
					}
					attr.value = src[j+1 : j+1+end]
					j = j + 1 + end + 1
				} else {
					k = j
					for k < len(src) && !isSpace(src[k]) && src[k] != '>' {
						k++
					}
					attr.value = src[j:k]
					j = k
				}
			}
			if attr.name != "" {
				tag.attrs = append(tag.attrs, attr)
			}
		}
		tags = append(tags, tag)
		i = j
	}
	return tags
}

type websitePage struct {
	rel  string // relative to the repository root, e.g. website/en/index.html
	site string // relative to website/, e.g. en/index.html
	src  string
	tags []htmlTag
	ids  map[string]bool
}

func loadWebsitePages(t *testing.T, root string) []*websitePage {
	t.Helper()
	files := walkRepoFiles(t, root, websiteRoot, func(rel string) bool { return strings.HasSuffix(rel, ".html") })
	if len(files) == 0 {
		t.Fatalf("no .html files under %s/", websiteRoot)
	}
	var pages []*websitePage
	for _, rel := range files {
		src := readRepoFile(t, root, rel)
		p := &websitePage{rel: rel, site: strings.TrimPrefix(rel, websiteRoot+"/"), src: src, tags: lexHTMLTags(src), ids: map[string]bool{}}
		for _, tag := range p.tags {
			if id, ok := tag.attr("id"); ok {
				p.ids[id] = true
			}
		}
		pages = append(pages, p)
	}
	return pages
}

// The site's own placeholder for the public repository; build.sh replaces it.
const websiteRepoPlaceholder = "<owner>/<repo>"

var (
	urlSchemeRe     = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9+.-]*:`)
	inlineHandlerRe = regexp.MustCompile(`^on[a-z]+$`)
	cssImportRe     = regexp.MustCompile(`(?i)@import`)
	cssURLRe        = regexp.MustCompile(`(?i)url\(\s*['"]?([^'")\s]*)`)
	buildTokenRe    = regexp.MustCompile(`^\{\{KOALA_[A-Z_]+\}\}$`)
)

func isExternalURL(v string) bool {
	return strings.HasPrefix(v, "//") || urlSchemeRe.MatchString(v)
}

// externalLinkAllowed reports whether an entry of
// testdata/website-external-links.txt allows url: an entry that ends in "/"
// allows that address and everything below it, any other entry only itself.
func externalLinkAllowed(entry, url string) bool {
	if strings.HasSuffix(entry, "/") {
		return strings.HasPrefix(url, entry)
	}
	return url == entry
}

// TestWebsiteLoadsNothingFromOtherSites checks scripts, inline styles,
// embedded content and every URL the pages and the stylesheet name.
func TestWebsiteLoadsNothingFromOtherSites(t *testing.T) {
	root := repoRoot(t)
	pages := loadWebsitePages(t, root)
	allow := loadAllowList(t, root, "website-external-links.txt", 1)
	banned := map[string]string{
		"script": "the site runs no JavaScript",
		"style":  "styles live in assets/site.css; the Content Security Policy allows no inline style",
		"iframe": "the site embeds nothing", "frame": "the site embeds nothing", "object": "the site embeds nothing",
		"embed": "the site embeds nothing", "video": "the site embeds no video", "audio": "the site embeds no audio",
		"form": "the site sends nothing anywhere", "base": "a <base> would change where relative links go",
	}
	for _, p := range pages {
		for _, tag := range p.tags {
			if why, ok := banned[tag.name]; ok {
				t.Errorf("%s:%d: <%s> is not allowed: %s.", p.rel, tag.line, tag.name, why)
			}
			if tag.name == "meta" {
				if v, _ := tag.attr("http-equiv"); strings.EqualFold(v, "refresh") {
					t.Errorf("%s:%d: <meta http-equiv=\"refresh\"> is not allowed; link to the page instead.", p.rel, tag.line)
				}
			}
			for _, a := range tag.attrs {
				switch {
				case a.name == "style":
					t.Errorf("%s:%d: style= on <%s>: put the rule in assets/site.css; the Content Security Policy allows no inline style.", p.rel, tag.line, tag.name)
				case inlineHandlerRe.MatchString(a.name):
					t.Errorf("%s:%d: %s= on <%s>: the site runs no JavaScript.", p.rel, tag.line, a.name, tag.name)
				}
			}
			for _, u := range tagURLs(tag) {
				if !isExternalURL(u.value) && !buildTokenRe.MatchString(u.value) {
					continue
				}
				navigation := tag.name == "a" && u.attr == "href"
				if !navigation {
					t.Errorf("%s:%d: <%s %s=%q> loads from outside the site.\n    fix: copy the file into website/assets/ and use a relative path; the site loads nothing from other sites.",
						p.rel, tag.line, tag.name, u.attr, u.value)
					continue
				}
				if buildTokenRe.MatchString(u.value) {
					continue // filled in by build.sh, which validates the value
				}
				matched := allow.match(func(fields []string) bool { return externalLinkAllowed(fields[0], u.value) })
				if !matched {
					t.Errorf("%s:%d: link to %q is not in scripts/guards/testdata/website-external-links.txt.\n    fix: link inside the site, or add the address prefix to that list with a reason.",
						p.rel, tag.line, u.value)
				}
			}
		}
	}
	for _, rel := range walkRepoFiles(t, root, websiteRoot, func(rel string) bool { return strings.HasSuffix(rel, ".css") }) {
		css := readRepoFile(t, root, rel)
		starts := lineStarts(css)
		for _, m := range cssImportRe.FindAllStringIndex(css, -1) {
			t.Errorf("%s:%d: @import is not allowed; keep all rules in one stylesheet.", rel, lineAt(starts, m[0]))
		}
		for _, m := range cssURLRe.FindAllStringSubmatchIndex(css, -1) {
			v := css[m[2]:m[3]]
			if isExternalURL(v) {
				t.Errorf("%s:%d: url(%s) loads from outside the site; use a file under website/assets/.", rel, lineAt(starts, m[0]), v)
			}
		}
	}
	allow.reportUnused(t)
}

type tagURL struct{ attr, value string }

// tagURLs lists the URLs a tag names: href, src, srcset candidates, action,
// poster, data, formaction and cite.
func tagURLs(tag htmlTag) []tagURL {
	var out []tagURL
	for _, a := range tag.attrs {
		switch a.name {
		case "href", "src", "action", "poster", "data", "formaction", "cite":
			out = append(out, tagURL{a.name, strings.TrimSpace(a.value)})
		case "srcset":
			for _, cand := range strings.Split(a.value, ",") {
				f := strings.Fields(cand)
				if len(f) > 0 {
					out = append(out, tagURL{a.name, f[0]})
				}
			}
		}
	}
	return out
}

// resolveSitePath turns a link on page (relative to website/) into a path
// relative to website/, and reports whether it stays inside the site.
func resolveSitePath(page, link string) (string, bool) {
	var p string
	if strings.HasPrefix(link, "/") {
		p = path.Clean("." + link)
	} else {
		p = path.Clean(path.Join(path.Dir(page), link))
	}
	if p == ".." || strings.HasPrefix(p, "../") {
		return p, false
	}
	return p, true
}

// TestWebsiteLinksResolve checks every link inside the site, including the
// #fragment.
func TestWebsiteLinksResolve(t *testing.T) {
	root := repoRoot(t)
	pages := loadWebsitePages(t, root)
	byPath := map[string]*websitePage{}
	for _, p := range pages {
		byPath[p.site] = p
	}
	fsys := newCaseExactFS(filepath.Join(root, websiteRoot))
	for _, p := range pages {
		for _, tag := range p.tags {
			for _, u := range tagURLs(tag) {
				v := u.value
				if v == "" {
					t.Errorf("%s:%d: empty %s= on <%s>.", p.rel, tag.line, u.attr, tag.name)
					continue
				}
				if isExternalURL(v) || buildTokenRe.MatchString(v) {
					continue
				}
				link, fragment, _ := strings.Cut(v, "#")
				link, _, _ = strings.Cut(link, "?")
				target := p
				if link != "" {
					sitePath, inside := resolveSitePath(p.site, link)
					if !inside {
						t.Errorf("%s:%d: %q leaves website/; the built site holds only what is under website/.", p.rel, tag.line, v)
						continue
					}
					exists, isDir := fsys.stat(sitePath)
					if exists && isDir {
						sitePath = path.Join(sitePath, "index.html")
						exists, isDir = fsys.stat(sitePath)
					}
					if !exists || isDir {
						t.Errorf("%s:%d: %q does not resolve to a file under website/ (checked with exact case).", p.rel, tag.line, v)
						continue
					}
					target = byPath[sitePath]
				}
				if fragment != "" {
					if target == nil {
						t.Errorf("%s:%d: %q has a fragment but does not point to a page.", p.rel, tag.line, v)
					} else if !target.ids[fragment] {
						t.Errorf("%s:%d: %q: no id=%q on %s.", p.rel, tag.line, v, fragment, target.rel)
					}
				}
			}
		}
	}
}

// TestWebsitePagesHaveLanguageAndCounterpart checks lang, title, viewport,
// the pairing of Chinese and English pages and the language switch.
func TestWebsitePagesHaveLanguageAndCounterpart(t *testing.T) {
	root := repoRoot(t)
	pages := loadWebsitePages(t, root)
	byPath := map[string]*websitePage{}
	for _, p := range pages {
		byPath[p.site] = p
	}
	for _, p := range pages {
		wantLang, otherLang, counterpart := "zh-Hans", "en", "en/"+p.site
		if strings.HasPrefix(p.site, "en/") {
			wantLang, otherLang, counterpart = "en", "zh-Hans", strings.TrimPrefix(p.site, "en/")
		} else if strings.Contains(p.site, "/") {
			t.Errorf("%s: pages live at the root (Chinese) or under en/ (English) only.", p.rel)
			continue
		}
		var htmlTag0 *htmlTag
		hasTitle, hasViewport, switches := false, false, false
		for i, tag := range p.tags {
			switch tag.name {
			case "html":
				if htmlTag0 == nil {
					htmlTag0 = &p.tags[i]
				}
			case "title":
				hasTitle = true
			case "meta":
				if v, _ := tag.attr("name"); v == "viewport" {
					hasViewport = true
				}
			case "a":
				lang, _ := tag.attr("hreflang")
				href, _ := tag.attr("href")
				if lang != otherLang || href == "" || isExternalURL(href) {
					continue
				}
				link, _, _ := strings.Cut(href, "#")
				target, inside := resolveSitePath(p.site, link)
				if !inside {
					continue
				}
				if !strings.HasSuffix(target, ".html") {
					target = path.Join(target, "index.html")
				}
				if target == counterpart {
					switches = true
				}
			}
		}
		if htmlTag0 == nil {
			t.Errorf("%s: no <html> element.", p.rel)
		} else if lang, _ := htmlTag0.attr("lang"); lang != wantLang {
			t.Errorf("%s:%d: <html lang=%q>, want %q (Chinese pages at the root, English under en/).", p.rel, htmlTag0.line, lang, wantLang)
		}
		if !hasTitle {
			t.Errorf("%s: no <title>.", p.rel)
		}
		if !hasViewport {
			t.Errorf("%s: no <meta name=\"viewport\">; the page would not lay out on a phone.", p.rel)
		}
		if byPath[counterpart] == nil {
			t.Errorf("%s: the other language is missing: website/%s.", p.rel, counterpart)
		} else if !switches {
			t.Errorf("%s: no <a hreflang=%q> link to %s; every page links to its other language.", p.rel, otherLang, counterpart)
		}
	}
}

// TestWebsiteImagesHaveAltText checks alt on every <img>.
func TestWebsiteImagesHaveAltText(t *testing.T) {
	root := repoRoot(t)
	for _, p := range loadWebsitePages(t, root) {
		for _, tag := range p.tags {
			if tag.name != "img" {
				continue
			}
			alt, ok := tag.attr("alt")
			if !ok {
				t.Errorf("%s:%d: <img> without alt.", p.rel, tag.line)
				continue
			}
			if strings.TrimSpace(alt) == "" {
				if hidden, _ := tag.attr("aria-hidden"); hidden != "true" {
					t.Errorf("%s:%d: <img alt=\"\"> without aria-hidden=\"true\"; describe the image, or mark it decorative with both.", p.rel, tag.line)
				}
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Contrast.

// websiteTextPairs are the foreground and background custom properties that
// the stylesheet draws text with. Each pair needs 4.5:1 in both palettes.
var websiteTextPairs = [][2]string{
	{"text", "page"}, {"text", "card"}, {"text", "code-bg"},
	{"text-secondary", "page"}, {"text-secondary", "card"},
	{"text-tertiary", "page"}, {"text-tertiary", "card"},
	{"accent", "page"}, {"accent", "card"},
	{"accent-text", "accent"},
	{"relay", "page"}, {"relay", "card"},
}

var (
	cssCustomPropRe = regexp.MustCompile(`--([a-z0-9-]+)\s*:\s*([^;]+);`)
	cssHexRe        = regexp.MustCompile(`^#([0-9a-fA-F]{6})$`)
	cssColorDeclRe  = regexp.MustCompile(`(?m)(?:^|[;{\s])(color|background|background-color)\s*:\s*([^;]+);`)
	cssVarRe        = regexp.MustCompile(`^var\(--([a-z0-9-]+)\)$`)
)

// cssRootBlocks returns the body of the first top-level :root block (light)
// and of the :root block inside @media (prefers-color-scheme: dark), with
// the stylesheet outside both blocks.
func cssRootBlocks(css string) (light, dark, rest string, err error) {
	block := func(s string, from int) (start, end int, ok bool) {
		open := strings.Index(s[from:], "{")
		if open < 0 {
			return 0, 0, false
		}
		depth := 0
		for i := from + open; i < len(s); i++ {
			switch s[i] {
			case '{':
				depth++
			case '}':
				depth--
				if depth == 0 {
					return from + open + 1, i, true
				}
			}
		}
		return 0, 0, false
	}
	li := strings.Index(css, ":root")
	if li < 0 {
		return "", "", "", fmt.Errorf("no :root block")
	}
	ls, le, ok := block(css, li)
	if !ok {
		return "", "", "", fmt.Errorf("unterminated :root block")
	}
	mi := strings.Index(css, "@media (prefers-color-scheme: dark)")
	if mi < 0 {
		return "", "", "", fmt.Errorf("no @media (prefers-color-scheme: dark) block")
	}
	ms, me, ok := block(css, mi)
	if !ok {
		return "", "", "", fmt.Errorf("unterminated dark block")
	}
	inner := css[ms:me]
	ri := strings.Index(inner, ":root")
	if ri < 0 {
		return "", "", "", fmt.Errorf("no :root inside the dark block")
	}
	ds, de, ok := block(inner, ri)
	if !ok {
		return "", "", "", fmt.Errorf("unterminated :root inside the dark block")
	}
	rest = css[:li] + css[le+1:mi] + css[me+1:]
	return css[ls:le], inner[ds:de], rest, nil
}

func parseCustomProps(block string) map[string]string {
	props := map[string]string{}
	for _, m := range cssCustomPropRe.FindAllStringSubmatch(block, -1) {
		props[m[1]] = strings.TrimSpace(m[2])
	}
	return props
}

func hexLuminance(hex string) (float64, error) {
	m := cssHexRe.FindStringSubmatch(hex)
	if m == nil {
		return 0, fmt.Errorf("%q is not an opaque #rrggbb color", hex)
	}
	v, _ := strconv.ParseUint(m[1], 16, 32)
	channel := func(c uint64) float64 {
		s := float64(c) / 255
		if s <= 0.03928 {
			return s / 12.92
		}
		return math.Pow((s+0.055)/1.055, 2.4)
	}
	r, g, b := channel(v>>16&0xff), channel(v>>8&0xff), channel(v&0xff)
	return 0.2126*r + 0.7152*g + 0.0722*b, nil
}

func contrastRatio(a, b string) (float64, error) {
	la, err := hexLuminance(a)
	if err != nil {
		return 0, err
	}
	lb, err := hexLuminance(b)
	if err != nil {
		return 0, err
	}
	if la < lb {
		la, lb = lb, la
	}
	return (la + 0.05) / (lb + 0.05), nil
}

// TestWebsiteTextContrast checks the text color pairs of both palettes and
// that rules outside the palettes use only the checked properties.
func TestWebsiteTextContrast(t *testing.T) {
	root := repoRoot(t)
	const rel = "website/assets/site.css"
	css := readRepoFile(t, root, rel)
	light, dark, rest, err := cssRootBlocks(css)
	if err != nil {
		t.Fatalf("%s: %v", rel, err)
	}
	palettes := []struct {
		name  string
		props map[string]string
	}{{"light", parseCustomProps(light)}, {"dark", parseCustomProps(dark)}}
	for _, pal := range palettes {
		for _, pair := range websiteTextPairs {
			fg, okF := pal.props[pair[0]]
			bg, okB := pal.props[pair[1]]
			if !okF || !okB {
				t.Errorf("%s: the %s palette does not define --%s and --%s.", rel, pal.name, pair[0], pair[1])
				continue
			}
			ratio, err := contrastRatio(fg, bg)
			if err != nil {
				t.Errorf("%s: %s palette, --%s on --%s: %v.", rel, pal.name, pair[0], pair[1], err)
				continue
			}
			if ratio < 4.5 {
				t.Errorf("%s: %s palette, --%s (%s) on --%s (%s) is %.2f:1, below 4.5:1.", rel, pal.name, pair[0], fg, pair[1], bg, ratio)
			}
		}
	}
	foregrounds, backgrounds := map[string]bool{}, map[string]bool{}
	for _, pair := range websiteTextPairs {
		foregrounds[pair[0]] = true
		backgrounds[pair[1]] = true
	}
	for _, m := range cssColorDeclRe.FindAllStringSubmatch(rest, -1) {
		prop, value := m[1], strings.TrimSpace(m[2])
		if value == "transparent" || value == "inherit" || value == "currentColor" || value == "none" {
			continue
		}
		vm := cssVarRe.FindStringSubmatch(value)
		switch {
		case vm == nil:
			t.Errorf("%s: %s: %s; use a custom property from the palette so its contrast is checked.", rel, prop, value)
		case prop == "color" && !foregrounds[vm[1]]:
			t.Errorf("%s: color: %s is not a checked text color; add its pairs to websiteTextPairs in scripts/guards/website_test.go.", rel, value)
		case prop != "color" && !backgrounds[vm[1]]:
			t.Errorf("%s: %s: %s is not a checked background; add its pairs to websiteTextPairs in scripts/guards/website_test.go.", rel, prop, value)
		}
	}
}

// TestWebsiteDiagramsMatchDocs checks that the copies of the architecture
// diagrams have not drifted from docs/images/.
func TestWebsiteDiagramsMatchDocs(t *testing.T) {
	root := repoRoot(t)
	copies := walkRepoFiles(t, root, websiteRoot+"/assets", func(rel string) bool {
		return strings.HasPrefix(path.Base(rel), "architecture") && strings.HasSuffix(rel, ".svg")
	})
	if len(copies) == 0 {
		t.Fatalf("no architecture*.svg under %s/assets/", websiteRoot)
	}
	for _, rel := range copies {
		orig := "docs/images/" + path.Base(rel)
		a, errA := os.ReadFile(filepath.Join(root, filepath.FromSlash(rel)))
		b, errB := os.ReadFile(filepath.Join(root, filepath.FromSlash(orig)))
		if errA != nil || errB != nil {
			t.Errorf("%s: cannot compare with %s: %v %v", rel, orig, errA, errB)
			continue
		}
		if !bytes.Equal(a, b) {
			t.Errorf("%s differs from %s.\n    fix: copy %s over it (cp %s %s).", rel, orig, orig, orig, rel)
		}
	}
}

// TestWebsiteLexerSamples covers the parts of the tag lexer the checks rely on.
func TestWebsiteLexerSamples(t *testing.T) {
	src := "<!doctype html>\n<a class=\"x\" href=\"https://github.com/" + websiteRepoPlaceholder + "/issues\">x</a>\n" +
		"<!-- koala:sample\n<img src='a.png' alt=\"\" aria-hidden=true>\nkoala:sample -->\n<p data-x=1 hidden>t</p>"
	tags := lexHTMLTags(src)
	if len(tags) != 3 {
		t.Fatalf("got %d tags, want 3: %+v", len(tags), tags)
	}
	if v, _ := tags[0].attr("href"); v != "https://github.com/"+websiteRepoPlaceholder+"/issues" || tags[0].line != 2 {
		t.Errorf("a quoted value with < and > inside was not read whole: %q (line %d)", v, tags[0].line)
	}
	if v, _ := tags[1].attr("aria-hidden"); tags[1].name != "img" || v != "true" || tags[1].line != 4 {
		t.Errorf("a tag inside a comment or an unquoted value was not read: %+v", tags[1])
	}
	if _, ok := tags[2].attr("hidden"); !ok {
		t.Errorf("an attribute without a value was lost: %+v", tags[2])
	}
	for _, tc := range []struct {
		page, link, want string
		inside           bool
	}{
		{"index.html", "en/index.html", "en/index.html", true},
		{"en/privacy.html", "../assets/site.css", "assets/site.css", true},
		{"en/404.html", "/en/", "en", true},
		{"index.html", "../docs/images/architecture.svg", "../docs/images/architecture.svg", false},
	} {
		got, inside := resolveSitePath(tc.page, tc.link)
		if got != tc.want || inside != tc.inside {
			t.Errorf("resolveSitePath(%q, %q) = %q, %v; want %q, %v", tc.page, tc.link, got, inside, tc.want, tc.inside)
		}
	}
	if r, _ := contrastRatio("#000000", "#ffffff"); math.Abs(r-21) > 0.01 {
		t.Errorf("black on white is %.2f:1, want 21:1", r)
	}
	if r, _ := contrastRatio("#6e6e73", "#f4f4f6"); math.Abs(r-4.62) > 0.01 {
		t.Errorf("tertiary text on the light page is %.2f:1, want 4.62:1 as in docs/design-system.md", r)
	}
}
