package guards

import (
	"bytes"
	"encoding/xml"
	"fmt"
	"path"
	"regexp"
	"sort"
	"strings"
	"testing"
)

// Guard h: the iPhone app's privacy manifest matches its code.
//
// App Store Connect refuses an upload whose code calls a "required reason"
// API that the app's PrivacyInfo.xcprivacy does not declare with one of
// Apple's reason codes (ITMS-91053). The code an iOS app target compiles is
// its sources in project.yml plus the package products it links (KoalaShared),
// so both are read. A category used in that code has to be declared, a
// declared category has to be used, and every reason code has to be one
// Apple lists for its category; whether the chosen reason is the right one is
// checked by review against Apple's descriptions below.
//
// Koala does no tracking and collects no data (README "Privacy"), so the
// manifest has to say so: NSPrivacyTracking false and empty tracking-domain
// and collected-data lists. Changing that changes the privacy policy and the
// App Store privacy answers too, and then this guard with them.
//
// The patterns run on code with comments and string contents blanked out.
// They name the APIs in Apple's list ("Describing use of required reason
// API"), written the way Swift reaches them. A use in a form they do not
// recognise shows up as a declared category with no use; then add the form
// here rather than removing the declaration.

type privacyCategory struct {
	name    string
	reasons map[string]string // reason code -> what Apple allows it for
	uses    []*regexp.Regexp
}

var privacyCategories = []privacyCategory{
	{
		name: "NSPrivacyAccessedAPICategoryFileTimestamp",
		reasons: map[string]string{
			"DDA9.1": "show file timestamps to the person using the device",
			"C617.1": "read timestamps, size or other metadata of files inside the app, app group or CloudKit container",
			"3B52.1": "read timestamps, size or other metadata of files the user granted access to, such as with a document picker",
			"0A2A.1": "a third-party SDK that wraps the API for the app",
		},
		uses: []*regexp.Regexp{
			regexp.MustCompile(`\b(?:creationDateKey|contentModificationDateKey|contentAccessDateKey|attributeModificationDateKey|addedToDirectoryDateKey)\b`),
			regexp.MustCompile(`\bFileAttributeKey\s*\.\s*(?:creationDate|modificationDate)\b`),
			regexp.MustCompile(`\[\s*\.(?:creationDate|modificationDate)\s*\]`),
			regexp.MustCompile(`\b(?:fileModificationDate|fileCreationDate)\s*\(`),
			// FileManager's wrapper around lstat: it returns the dates with the
			// size and type, whichever of them the caller reads.
			regexp.MustCompile(`\battributesOfItem\s*\(`),
			regexp.MustCompile(`\b(?:stat|lstat|fstat|fstatat|getattrlist|getattrlistbulk|fgetattrlist|getattrlistat)\s*\(`),
		},
	},
	{
		name: "NSPrivacyAccessedAPICategorySystemBootTime",
		reasons: map[string]string{
			"35F9.1": "measure time between events in the app, or run timers",
			"8FFB.1": "compute absolute timestamps of events in the app, such as from UIKit or AVFAudio",
			"3D61.1": "include the uptime in a bug report the user chooses to send",
		},
		uses: []*regexp.Regexp{
			regexp.MustCompile(`\bsystemUptime\b`),
			regexp.MustCompile(`\bmach_absolute_time\b`),
		},
	},
	{
		name: "NSPrivacyAccessedAPICategoryDiskSpace",
		reasons: map[string]string{
			"85F4.1": "show disk space to the person using the device",
			"E174.1": "check there is room before writing files, or delete files when space is low",
			"7D9E.1": "include disk space in a bug report the user chooses to send",
			"B728.1": "a health research app that checks space for research data",
		},
		uses: []*regexp.Regexp{
			regexp.MustCompile(`\b(?:volumeAvailableCapacityKey|volumeAvailableCapacityForImportantUsageKey|volumeAvailableCapacityForOpportunisticUsageKey|volumeTotalCapacityKey)\b`),
			regexp.MustCompile(`\bFileAttributeKey\s*\.\s*(?:systemFreeSize|systemSize)\b`),
			regexp.MustCompile(`\[\s*\.(?:systemFreeSize|systemSize)\s*\]`),
			regexp.MustCompile(`\battributesOfFileSystem\s*\(`),
			regexp.MustCompile(`\b(?:statfs|statvfs|fstatfs|fstatvfs)\s*\(`),
		},
	},
	{
		name: "NSPrivacyAccessedAPICategoryActiveKeyboards",
		reasons: map[string]string{
			"3EC4.1": "a custom keyboard app that checks the active keyboards",
			"54BD.1": "change the app's interface to match the active keyboards",
		},
		uses: []*regexp.Regexp{
			regexp.MustCompile(`\bactiveInputModes\b`),
		},
	},
	{
		name: "NSPrivacyAccessedAPICategoryUserDefaults",
		reasons: map[string]string{
			"CA92.1": "read and write data only the app itself uses",
			"1C8F.1": "read and write data shared within an app group",
			"C56D.1": "a third-party SDK that wraps the API for the app",
			"AC6B.1": "read managed app configuration (MDM)",
		},
		uses: []*regexp.Regexp{
			regexp.MustCompile(`\b(?:NS)?UserDefaults\b`),
			regexp.MustCompile(`@AppStorage\b`),
		},
	},
}

// privacyUses returns the categories the code uses, each with the lines that
// use it ("file:line").
func privacyUses(sf *swiftFile) map[string][]int {
	found := map[string][]int{}
	for _, c := range privacyCategories {
		for _, re := range c.uses {
			for _, loc := range re.FindAllStringIndex(sf.Code, -1) {
				found[c.name] = append(found[c.name], sf.lineAt(loc[0]))
			}
		}
	}
	return found
}

// ---------------------------------------------------------------------------
// project.yml: which targets are iOS apps.

// iosAppTargets returns the names of the targets whose type is application
// and whose platform is iOS, from the target blocks of project.yml.
func iosAppTargets(t *testing.T, root string) map[string]bool {
	t.Helper()
	type kind struct{ typ, platform string }
	kinds := map[string]*kind{}
	inTargets := false
	var current *kind
	for _, raw := range readLines(readRepoFile(t, root, "project.yml")) {
		line := raw
		if i := strings.Index(line, " #"); i >= 0 {
			line = line[:i]
		}
		if strings.TrimSpace(line) == "" || strings.HasPrefix(strings.TrimSpace(line), "#") {
			continue
		}
		indent := len(line) - len(strings.TrimLeft(line, " "))
		text := strings.TrimSpace(line)
		if indent == 0 {
			inTargets = text == "targets:"
			current = nil
			continue
		}
		if !inTargets {
			continue
		}
		if indent == 2 && strings.HasSuffix(text, ":") {
			current = &kind{}
			kinds[strings.TrimSuffix(text, ":")] = current
			continue
		}
		if current == nil || indent != 4 {
			continue
		}
		if v, ok := strings.CutPrefix(text, "type:"); ok {
			current.typ = unquoteYAML(strings.TrimSpace(v))
		}
		if v, ok := strings.CutPrefix(text, "platform:"); ok {
			current.platform = unquoteYAML(strings.TrimSpace(v))
		}
	}
	apps := map[string]bool{}
	for name, k := range kinds {
		if k.typ == "application" && k.platform == "iOS" {
			apps[name] = true
		}
	}
	return apps
}

// ---------------------------------------------------------------------------
// A property list reader for the XML form, enough for privacy manifests.

func parsePlist(data []byte) (any, error) {
	dec := xml.NewDecoder(bytes.NewReader(data))
	for {
		tok, err := dec.Token()
		if err != nil {
			return nil, fmt.Errorf("no <plist> element: %v", err)
		}
		if se, ok := tok.(xml.StartElement); ok {
			if se.Name.Local != "plist" {
				return nil, fmt.Errorf("root element is <%s>, not <plist>", se.Name.Local)
			}
			start, err := nextPlistStart(dec)
			if err != nil {
				return nil, err
			}
			return decodePlistValue(dec, start)
		}
	}
}

// nextPlistStart skips text and comments up to the next element; it fails at
// the end of the enclosing element.
func nextPlistStart(dec *xml.Decoder) (xml.StartElement, error) {
	for {
		tok, err := dec.Token()
		if err != nil {
			return xml.StartElement{}, err
		}
		switch tk := tok.(type) {
		case xml.StartElement:
			return tk, nil
		case xml.EndElement:
			return xml.StartElement{}, fmt.Errorf("expected a value before </%s>", tk.Name.Local)
		}
	}
}

func decodePlistValue(dec *xml.Decoder, start xml.StartElement) (any, error) {
	switch start.Name.Local {
	case "dict":
		m := map[string]any{}
		for {
			tok, err := dec.Token()
			if err != nil {
				return nil, err
			}
			switch tk := tok.(type) {
			case xml.EndElement:
				return m, nil
			case xml.StartElement:
				if tk.Name.Local != "key" {
					return nil, fmt.Errorf("<dict> holds <%s> where a <key> belongs", tk.Name.Local)
				}
				var key string
				if err := dec.DecodeElement(&key, &tk); err != nil {
					return nil, err
				}
				vs, err := nextPlistStart(dec)
				if err != nil {
					return nil, fmt.Errorf("key %q: %v", key, err)
				}
				v, err := decodePlistValue(dec, vs)
				if err != nil {
					return nil, fmt.Errorf("key %q: %v", key, err)
				}
				if _, dup := m[key]; dup {
					return nil, fmt.Errorf("key %q appears twice in one <dict>", key)
				}
				m[key] = v
			}
		}
	case "array":
		list := []any{}
		for {
			tok, err := dec.Token()
			if err != nil {
				return nil, err
			}
			switch tk := tok.(type) {
			case xml.EndElement:
				return list, nil
			case xml.StartElement:
				v, err := decodePlistValue(dec, tk)
				if err != nil {
					return nil, err
				}
				list = append(list, v)
			}
		}
	case "true", "false":
		if err := dec.Skip(); err != nil {
			return nil, err
		}
		return start.Name.Local == "true", nil
	case "string", "integer", "real", "date", "data":
		var s string
		if err := dec.DecodeElement(&s, &start); err != nil {
			return nil, err
		}
		return s, nil
	}
	return nil, fmt.Errorf("unknown property list element <%s>", start.Name.Local)
}

// ---------------------------------------------------------------------------

func TestPrivacyManifestMatchesCode(t *testing.T) {
	root := repoRoot(t)
	apps := iosAppTargets(t, root)
	if len(apps) == 0 {
		t.Fatalf("project.yml: no target with type application and platform iOS; update iosAppTargets in privacy_manifest_test.go")
	}
	checked := 0
	for _, tg := range projectTargets(t, root) {
		if !apps[tg.name] {
			continue
		}
		checked++
		var manifests, code []string
		dirs := append([]string{}, tg.sources...)
		for _, product := range tg.products {
			dirs = append(dirs, "Sources/"+product)
		}
		for _, dir := range dirs {
			for _, rel := range walkRepoFiles(t, root, dir, nil) {
				switch path.Ext(rel) {
				case ".xcprivacy":
					manifests = append(manifests, rel)
				case ".swift", ".m", ".mm", ".c", ".h":
					code = append(code, rel)
				}
			}
		}
		if len(manifests) != 1 {
			t.Errorf("project.yml: the iOS app target %s has %d privacy manifests (%s) among its sources; it needs exactly one PrivacyInfo.xcprivacy, which App Store Connect reads from the app bundle.",
				tg.name, len(manifests), strings.Join(manifests, ", "))
			continue
		}
		checkPrivacyManifest(t, root, tg.name, manifests[0], code, dirs)
	}
	if checked == 0 {
		t.Fatalf("project.yml: the iOS app targets %v have no sources; update privacy_manifest_test.go", apps)
	}
}

func checkPrivacyManifest(t *testing.T, root, target, manifest string, code, dirs []string) {
	t.Helper()
	parsed, err := parsePlist([]byte(readRepoFile(t, root, manifest)))
	if err != nil {
		t.Errorf("%s: not a valid property list: %v", manifest, err)
		return
	}
	top, ok := parsed.(map[string]any)
	if !ok {
		t.Errorf("%s: the top level is not a <dict>", manifest)
		return
	}

	if v, ok := top["NSPrivacyTracking"].(bool); !ok || v {
		t.Errorf("%s: NSPrivacyTracking must be <false/>: Koala does no tracking (README, Privacy).\n    fix: set it to false; if Koala starts tracking, the privacy policy, the App Store privacy answers and this guard change in the same change.", manifest)
	}
	for _, key := range []string{"NSPrivacyTrackingDomains", "NSPrivacyCollectedDataTypes"} {
		list, ok := top[key].([]any)
		if !ok || len(list) != 0 {
			t.Errorf("%s: %s must be an empty <array/>: Koala collects no data and contacts no tracking domain (README, Privacy).\n    fix: empty it; collecting data changes the privacy policy, the App Store privacy answers and this guard in the same change.", manifest, key)
		}
	}

	byName := map[string]privacyCategory{}
	for _, c := range privacyCategories {
		byName[c.name] = c
	}
	declared := map[string]bool{}
	entries, ok := top["NSPrivacyAccessedAPITypes"].([]any)
	if !ok {
		t.Errorf("%s: NSPrivacyAccessedAPITypes is missing or not an <array>", manifest)
	}
	for i, raw := range entries {
		entry, ok := raw.(map[string]any)
		if !ok {
			t.Errorf("%s: NSPrivacyAccessedAPITypes item %d is not a <dict>", manifest, i)
			continue
		}
		name, _ := entry["NSPrivacyAccessedAPIType"].(string)
		cat, known := byName[name]
		if !known {
			t.Errorf("%s: NSPrivacyAccessedAPITypes item %d has the unknown category %q.\n    fix: use one of %s; if Apple added a category, add it to privacyCategories in privacy_manifest_test.go.",
				manifest, i, name, strings.Join(privacyCategoryNames(), ", "))
			continue
		}
		if declared[name] {
			t.Errorf("%s: %s is declared twice; keep one entry with all its reasons", manifest, name)
		}
		declared[name] = true
		reasons, _ := entry["NSPrivacyAccessedAPITypeReasons"].([]any)
		if len(reasons) == 0 {
			t.Errorf("%s: %s has no NSPrivacyAccessedAPITypeReasons.\n    fix: add the reason codes that apply:\n%s", manifest, name, reasonList(cat))
		}
		for _, r := range reasons {
			code, _ := r.(string)
			if _, ok := cat.reasons[code]; !ok {
				t.Errorf("%s: %q is not a reason Apple lists for %s.\n    fix: use the codes that apply:\n%s", manifest, code, name, reasonList(cat))
			}
		}
	}

	used := map[string][]string{}
	for _, rel := range code {
		sf := lexSwift(rel, readRepoFile(t, root, rel))
		for name, lines := range privacyUses(sf) {
			for _, line := range lines {
				used[name] = append(used[name], fmt.Sprintf("%s:%d", rel, line))
			}
		}
	}
	for _, c := range privacyCategories {
		switch {
		case len(used[c.name]) > 0 && !declared[c.name]:
			t.Errorf("%s: the code of %s uses %s, which the manifest does not declare (App Store Connect refuses the upload, ITMS-91053):\n    %s\n    fix: add an NSPrivacyAccessedAPITypes entry for it with the reasons that apply:\n%s",
				manifest, target, c.name, firstUses(used[c.name]), reasonList(c))
		case len(used[c.name]) == 0 && declared[c.name]:
			t.Errorf("%s: declares %s, but no code of %s (%s) uses it.\n    fix: remove the entry; if the code reaches the API in a form this guard does not recognise, add that form to privacyCategories in privacy_manifest_test.go instead.",
				manifest, c.name, target, strings.Join(dirs, ", "))
		}
	}
}

func privacyCategoryNames() []string {
	var names []string
	for _, c := range privacyCategories {
		names = append(names, c.name)
	}
	return names
}

func reasonList(c privacyCategory) string {
	codes := make([]string, 0, len(c.reasons))
	for code := range c.reasons {
		codes = append(codes, code)
	}
	sort.Strings(codes)
	var b strings.Builder
	for _, code := range codes {
		fmt.Fprintf(&b, "        %s  %s\n", code, c.reasons[code])
	}
	return strings.TrimRight(b.String(), "\n")
}

func firstUses(uses []string) string {
	const limit = 5
	if len(uses) <= limit {
		return strings.Join(uses, "\n    ")
	}
	return strings.Join(uses[:limit], "\n    ") + fmt.Sprintf("\n    and %d more", len(uses)-limit)
}

func TestPrivacyAPIPatternSamples(t *testing.T) {
	cases := map[string]string{
		`let defaults = UserDefaults.standard`:                                    "NSPrivacyAccessedAPICategoryUserDefaults",
		`init(defaults: UserDefaults = .standard)`:                                "NSPrivacyAccessedAPICategoryUserDefaults",
		`@AppStorage("mode") var mode = 0`:                                        "NSPrivacyAccessedAPICategoryUserDefaults",
		`let now = ProcessInfo.processInfo.systemUptime`:                          "NSPrivacyAccessedAPICategorySystemBootTime",
		`let ticks = mach_absolute_time()`:                                        "NSPrivacyAccessedAPICategorySystemBootTime",
		`try url.resourceValues(forKeys: [.creationDateKey])`:                     "NSPrivacyAccessedAPICategoryFileTimestamp",
		`includingPropertiesForKeys: [.addedToDirectoryDateKey]`:                  "NSPrivacyAccessedAPICategoryFileTimestamp",
		`let date = attributes[.modificationDate] as? Date`:                       "NSPrivacyAccessedAPICategoryFileTimestamp",
		`let a = try fileManager.attributesOfItem(atPath: p)`:                     "NSPrivacyAccessedAPICategoryFileTimestamp",
		`var info = stat(); lstat(p, &info)`:                                      "NSPrivacyAccessedAPICategoryFileTimestamp",
		`let values = try url.resourceValues(forKeys: [.volumeTotalCapacityKey])`: "NSPrivacyAccessedAPICategoryDiskSpace",
		`let fs = try fm.attributesOfFileSystem(forPath: "/")`:                    "NSPrivacyAccessedAPICategoryDiskSpace",
		`let free = attrs[.systemFreeSize] as? NSNumber`:                          "NSPrivacyAccessedAPICategoryDiskSpace",
		`let modes = UITextInputMode.activeInputModes`:                            "NSPrivacyAccessedAPICategoryActiveKeyboards",
		// Not a use: comments, strings, other names and tuple labels.
		`// UserDefaults.standard is not used here`:                                   "",
		`log("systemUptime and creationDateKey")`:                                     "",
		`let lastDecisionUptime = now`:                                                "",
		`typealias Dates = (addedToDirectoryDate: Date?, creationDate: Date?)`:        "",
		`let status = connection.state; restatus(); stats()`:                          "",
		`let isEnabled = ProcessInfo.processInfo.arguments.contains("--debug-input")`: "",
	}
	for src, want := range cases {
		got := privacyUses(lexSwift("sample.swift", src))
		var names []string
		for name := range got {
			names = append(names, name)
		}
		sort.Strings(names)
		if strings.Join(names, ",") != want {
			t.Errorf("%q: found %v, want %q", src, names, want)
		}
	}
}

func TestPlistReaderSamples(t *testing.T) {
	good := `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- a comment -->
<plist version="1.0">
<dict>
	<key>Flag</key>
	<false/>
	<key>List</key>
	<array>
		<dict>
			<key>Name</key>
			<string>value</string>
		</dict>
		<integer>3</integer>
	</array>
	<key>Empty</key>
	<array/>
</dict>
</plist>`
	v, err := parsePlist([]byte(good))
	if err != nil {
		t.Fatalf("valid plist: %v", err)
	}
	top := v.(map[string]any)
	if flag, ok := top["Flag"].(bool); !ok || flag {
		t.Errorf("Flag = %#v, want false", top["Flag"])
	}
	list := top["List"].([]any)
	if len(list) != 2 || list[0].(map[string]any)["Name"] != "value" || list[1] != "3" {
		t.Errorf("List = %#v", list)
	}
	if empty := top["Empty"].([]any); len(empty) != 0 {
		t.Errorf("Empty = %#v", empty)
	}
	for name, bad := range map[string]string{
		"duplicate key": `<plist><dict><key>A</key><true/><key>A</key><false/></dict></plist>`,
		"value missing": `<plist><dict><key>A</key></dict></plist>`,
		"not a plist":   `<dict><key>A</key><true/></dict>`,
		"unknown type":  `<plist><dict><key>A</key><thing/></dict></plist>`,
	} {
		if _, err := parsePlist([]byte(bad)); err == nil {
			t.Errorf("%s: parsed without an error", name)
		}
	}
}
