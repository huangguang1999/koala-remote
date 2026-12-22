package guards

import (
	"net/url"
	"path"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"testing"
	"unicode/utf8"
)

// Guard i: the App Store text in appstore/ fits App Store Connect and keeps
// out of the trouble earlier submissions ran into (appstore/README.md).
//
//   - appstore/metadata/<locale>/ holds the nine fastlane deliver files for
//     zh-Hans and en-US, each within the App Store Connect limit.
//   - Keywords are a clean comma-separated list of at most 100 bytes.
//   - The name, subtitle and keywords name no Apple product: an app was
//     rejected under guideline 5.2.5 for "Mac" in its subtitle.
//   - The privacy, support and marketing addresses are the website pages in
//     the locale's language, on the placeholder host koala.example.com.
//   - The App Review notes fit their field and hold no email address.

const (
	appStoreMetadataDir = "appstore/metadata"
	appStorePlaceholder = "koala.example.com"
)

// appStoreFields lists every file a locale directory holds, with the App
// Store Connect limit in characters (Unicode code points) and whether the
// value is a single line. Keywords are limited in bytes instead.
var appStoreFields = map[string]struct {
	limit      int
	singleLine bool
}{
	"name.txt":             {30, true},
	"subtitle.txt":         {30, true},
	"keywords.txt":         {0, true},
	"promotional_text.txt": {170, false},
	"description.txt":      {4000, false},
	"release_notes.txt":    {4000, false},
	"privacy_url.txt":      {0, true},
	"support_url.txt":      {0, true},
	"marketing_url.txt":    {0, true},
}

const appStoreKeywordBytes = 100

var (
	appStoreRequiredLocales = []string{"en-US", "zh-Hans"}
	appStoreLocaleRe        = regexp.MustCompile(`^[a-z]{2}(-[A-Za-z]{2,4})?$`)
	emailLikeRe             = regexp.MustCompile(`[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}`)
)

// appStoreValues reads every metadata file: locale -> file -> value, where
// the value is the file without its final newline.
func appStoreValues(t *testing.T, root string) map[string]map[string]string {
	t.Helper()
	values := map[string]map[string]string{}
	files := walkRepoFiles(t, root, appStoreMetadataDir, func(rel string) bool {
		return !strings.HasPrefix(path.Base(rel), ".")
	})
	for _, rel := range files {
		sub := strings.TrimPrefix(rel, appStoreMetadataDir+"/")
		locale, file, ok := strings.Cut(sub, "/")
		if !ok || strings.Contains(file, "/") {
			t.Errorf("%s: metadata files live directly in %s/<locale>/.", rel, appStoreMetadataDir)
			continue
		}
		if !appStoreLocaleRe.MatchString(locale) {
			t.Errorf("%s: %q is not an App Store locale such as zh-Hans or en-US.", rel, locale)
			continue
		}
		if _, known := appStoreFields[file]; !known {
			t.Errorf("%s: unknown file; a locale directory holds only the files listed in appstore/README.md.", rel)
			continue
		}
		if values[locale] == nil {
			values[locale] = map[string]string{}
		}
		values[locale][file] = readRepoFile(t, root, rel)
	}
	return values
}

// TestAppStoreMetadataFitsTheFields checks the locales, the files and the
// length of every value.
func TestAppStoreMetadataFitsTheFields(t *testing.T) {
	root := repoRoot(t)
	values := appStoreValues(t, root)
	for _, locale := range appStoreRequiredLocales {
		if values[locale] == nil {
			t.Errorf("%s/%s/ is missing; the app ships in Simplified Chinese and English.", appStoreMetadataDir, locale)
		}
	}
	locales := make([]string, 0, len(values))
	for locale := range values {
		locales = append(locales, locale)
	}
	sort.Strings(locales)
	files := make([]string, 0, len(appStoreFields))
	for file := range appStoreFields {
		files = append(files, file)
	}
	sort.Strings(files)
	for _, locale := range locales {
		for _, file := range files {
			rel := appStoreMetadataDir + "/" + locale + "/" + file
			raw, ok := values[locale][file]
			if !ok {
				t.Errorf("%s is missing.", rel)
				continue
			}
			field := appStoreFields[file]
			if !strings.HasSuffix(raw, "\n") || strings.HasSuffix(raw, "\n\n") {
				t.Errorf("%s: end the file with exactly one newline.", rel)
			}
			value := strings.TrimSuffix(raw, "\n")
			if strings.TrimSpace(value) == "" {
				t.Errorf("%s is empty.", rel)
				continue
			}
			if strings.TrimSpace(value) != value {
				t.Errorf("%s: the value starts or ends with white space.", rel)
			}
			if field.singleLine && strings.ContainsAny(value, "\r\n") {
				t.Errorf("%s: the value must be one line.", rel)
			}
			if n := utf8.RuneCountInString(value); field.limit > 0 && n > field.limit {
				t.Errorf("%s: %d characters, over the App Store Connect limit of %d.", rel, n, field.limit)
			}
		}
	}
}

// TestAppStoreKeywordsAreWellFormed checks the keyword list of every locale.
func TestAppStoreKeywordsAreWellFormed(t *testing.T) {
	root := repoRoot(t)
	for locale, files := range appStoreValues(t, root) {
		raw, ok := files["keywords.txt"]
		if !ok {
			continue // reported by TestAppStoreMetadataFitsTheFields
		}
		rel := appStoreMetadataDir + "/" + locale + "/keywords.txt"
		for _, problem := range keywordProblems(strings.TrimSuffix(raw, "\n")) {
			t.Errorf("%s: %s", rel, problem)
		}
	}
}

func keywordProblems(value string) []string {
	var problems []string
	if n := len(value); n > appStoreKeywordBytes {
		problems = append(problems, "the list is "+strconv.Itoa(n)+" bytes, over the limit of "+strconv.Itoa(appStoreKeywordBytes)+" bytes (a Chinese character is 3 bytes).")
	}
	if strings.ContainsAny(value, "，、;；") {
		problems = append(problems, "separate keywords with an ASCII comma only.")
	}
	seen := map[string]bool{}
	for _, kw := range strings.Split(value, ",") {
		switch {
		case kw == "":
			problems = append(problems, "an empty keyword (two commas in a row, or a comma at the start or end).")
		case strings.TrimSpace(kw) != kw:
			problems = append(problems, "a space next to a comma in \""+kw+"\"; spaces cost bytes and are not needed.")
		case seen[strings.ToLower(kw)]:
			problems = append(problems, "\""+kw+"\" is listed twice.")
		}
		seen[strings.ToLower(kw)] = true
	}
	return problems
}

// appleTrademarks are Apple product and service names that may not appear in
// the name, subtitle or keywords. ASCII terms match whole words, ignoring
// case; other terms match anywhere.
var appleTrademarks = []string{
	"mac", "macs", "macos", "macbook", "imac", "iphone", "ipad", "ipados", "ios",
	"apple", "airplay", "airdrop", "facetime", "siri", "icloud", "app store",
	"sidecar", "watchos", "tvos", "visionos", "苹果",
}

func isASCIIWordByte(c byte) bool {
	return c == '_' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

// appleTrademarksIn returns the trademarks that text contains.
func appleTrademarksIn(text string) []string {
	lower := strings.ToLower(text)
	var found []string
	for _, term := range appleTrademarks {
		ascii := true
		for i := 0; i < len(term); i++ {
			if term[i] >= 0x80 {
				ascii = false
			}
		}
		for from := 0; from <= len(lower); {
			i := strings.Index(lower[from:], term)
			if i < 0 {
				break
			}
			start, end := from+i, from+i+len(term)
			if !ascii || ((start == 0 || !isASCIIWordByte(lower[start-1])) && (end == len(lower) || !isASCIIWordByte(lower[end]))) {
				found = append(found, term)
				break
			}
			from = start + 1
		}
	}
	return found
}

// TestAppStoreNamesAvoidAppleTrademarks checks the name, subtitle and
// keywords of every locale.
func TestAppStoreNamesAvoidAppleTrademarks(t *testing.T) {
	root := repoRoot(t)
	for locale, files := range appStoreValues(t, root) {
		for _, file := range []string{"name.txt", "subtitle.txt", "keywords.txt"} {
			raw, ok := files[file]
			if !ok {
				continue
			}
			rel := appStoreMetadataDir + "/" + locale + "/" + file
			if found := appleTrademarksIn(raw); len(found) > 0 {
				t.Errorf("%s: contains the Apple trademark(s) %q.\n    fix: describe what the app does without Apple product names; a subtitle with \"Mac\" was rejected under guideline 5.2.5. The description may say \"your Mac\" to state what the app works with.",
					rel, found)
			}
		}
		if name, ok := files["name.txt"]; ok && !strings.Contains(name, "Koala") {
			t.Errorf("%s/%s/name.txt: the store name keeps \"Koala\", the name the app shows on the home screen.", appStoreMetadataDir, locale)
		}
	}
}

// TestAppStoreURLsPointAtTheWebsite checks the three addresses of every
// locale against the website pages.
func TestAppStoreURLsPointAtTheWebsite(t *testing.T) {
	root := repoRoot(t)
	fsys := newCaseExactFS(root)
	for locale, files := range appStoreValues(t, root) {
		prefix := "/en/"
		if strings.HasPrefix(locale, "zh") {
			prefix = "/"
		}
		want := map[string]string{
			"privacy_url.txt":   prefix + "privacy.html",
			"support_url.txt":   prefix + "support.html",
			"marketing_url.txt": prefix,
		}
		for file, wantPath := range want {
			raw, ok := files[file]
			if !ok {
				continue
			}
			rel := appStoreMetadataDir + "/" + locale + "/" + file
			u, err := url.Parse(strings.TrimSuffix(raw, "\n"))
			if err != nil {
				t.Errorf("%s: not an address: %v", rel, err)
				continue
			}
			if u.Scheme != "https" || u.Host != appStorePlaceholder || u.RawQuery != "" || u.Fragment != "" {
				t.Errorf("%s: want https://%s%s; the repository keeps the placeholder host, and the real one is filled in when the text is uploaded.", rel, appStorePlaceholder, wantPath)
				continue
			}
			if u.Path != wantPath {
				t.Errorf("%s: path %q, want %q (the page in the %s language).", rel, u.Path, wantPath, locale)
				continue
			}
			page := "website" + wantPath
			if strings.HasSuffix(page, "/") {
				page += "index.html"
			}
			if exists, isDir := fsys.stat(page); !exists || isDir {
				t.Errorf("%s: %s does not exist.", rel, page)
			}
		}
	}
}

// TestAppStoreReviewNotesFitTheField checks the text between the markers in
// appstore/review-notes.md.
func TestAppStoreReviewNotesFitTheField(t *testing.T) {
	root := repoRoot(t)
	const rel = "appstore/review-notes.md"
	text := readRepoFile(t, root, rel)
	const startMarker, endMarker = "<!-- review-notes:start -->", "<!-- review-notes:end -->"
	start, end := strings.Index(text, startMarker), strings.Index(text, endMarker)
	if start < 0 || end < start {
		t.Fatalf("%s: the notes must sit between %s and %s.", rel, startMarker, endMarker)
	}
	notes := strings.TrimSpace(text[start+len(startMarker) : end])
	if notes == "" {
		t.Errorf("%s: the notes are empty.", rel)
	}
	if n := utf8.RuneCountInString(notes); n > 4000 {
		t.Errorf("%s: the notes are %d characters, over the 4000 of the App Review notes field.", rel, n)
	}
	for _, m := range emailLikeRe.FindAllString(text, -1) {
		t.Errorf("%s: %q looks like an email address; contact details are entered in App Store Connect only.", rel, m)
	}
}

// TestAppStoreCheckSamples covers the trademark matcher and the keyword rules.
func TestAppStoreCheckSamples(t *testing.T) {
	for _, tc := range []struct {
		text string
		want []string
	}{
		{"Remote for Mac", []string{"mac"}},
		{"在手机上控制你的电脑", nil},
		{"machine,radios,applet,imaging", nil},
		{"desktop,iOS,usb", []string{"ios"}},
		{"AirPlay mirror", []string{"airplay"}},
		{"苹果电脑", []string{"苹果"}},
		{"MacBook", []string{"macbook"}},
	} {
		got := appleTrademarksIn(tc.text)
		if strings.Join(got, ",") != strings.Join(tc.want, ",") {
			t.Errorf("appleTrademarksIn(%q) = %q, want %q", tc.text, got, tc.want)
		}
	}
	for _, tc := range []struct {
		value string
		bad   bool
	}{
		{"desktop,remote control,usb", false},
		{"desktop, usb", true},
		{"desktop,,usb", true},
		{"desktop,usb,", true},
		{"usb,USB", true},
		{"远程桌面，文件传输", true},
		{strings.Repeat("远", 34), true},
		{strings.Repeat("远", 33), false},
	} {
		if got := len(keywordProblems(tc.value)) > 0; got != tc.bad {
			t.Errorf("keywordProblems(%q) reports a problem: %v, want %v", tc.value, got, tc.bad)
		}
	}
	if !emailLikeRe.MatchString("someone" + "@" + "example.com") {
		t.Errorf("the email pattern does not match a plain address")
	}
}
