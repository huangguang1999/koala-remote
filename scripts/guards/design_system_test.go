package guards

import (
	"regexp"
	"strings"
	"testing"
)

// Guard f (ratchet): iOS views take fonts, colors and corner radii from
// ios/Interaction/DesignSystem.swift. Each file under ios/Interaction other
// than DesignSystem.swift may bypass it at most as often as
// testdata/design-bypass.txt records; the counts only go down.
//
// Comments and the contents of string literals are not counted.
var designBypassRules = []ratchetRule{
	{
		name: "font-system",
		re:   regexp.MustCompile(`\.font\(\s*(?:Font)?\.system\(`),
		fix:  "use a DesignSystem.Typography style; add one to DesignSystem.swift if none fits (docs/design-system.md).",
	},
	{
		name: "color-rgb",
		re:   regexp.MustCompile(`\b(?:UI)?Color\(\s*(?:\.[A-Za-z]+\s*,\s*)?red\s*:`),
		fix:  "use a DesignSystem.Colors value; add the color to DesignPalette in DesignSystem.swift if it is new (docs/design-system.md).",
	},
	{
		name: "corner-radius-number",
		re:   regexp.MustCompile(`\bcornerRadius\s*[:=]\s*[0-9.]`),
		fix:  "use a DesignSystem.Radius value; add one to DesignSystem.swift if none fits (docs/design-system.md).",
	},
}

func TestDesignSystemBypassesOnlyGoDown(t *testing.T) {
	root := repoRoot(t)
	files := walkRepoFiles(t, root, "ios/Interaction", func(rel string) bool {
		return strings.HasSuffix(rel, ".swift") && rel != "ios/Interaction/DesignSystem.swift"
	})
	if len(files) == 0 {
		t.Fatalf("no Swift file under ios/Interaction; update design_system_test.go")
	}
	checkRatchet(t, root, "design-bypass.txt", files, designBypassRules)
}

// The patterns themselves, on made-up code.
func TestDesignBypassRuleSamples(t *testing.T) {
	cases := map[string]string{
		`Text("a").font(.system(size: 10))`:                        "font-system",
		`x.font(Font.system(size: 9, weight: .bold))`:              "font-system",
		`let c = Color(red: 0.1, green: 0.2, blue: 0.3)`:           "color-rgb",
		`let c = Color(.sRGB, red: 1, green: 1, blue: 1)`:          "color-rgb",
		`RoundedRectangle(cornerRadius: 7, style: .continuous)`:    "corner-radius-number",
		`view.layer.cornerRadius = 12`:                             "corner-radius-number",
		`RoundedRectangle(cornerRadius: DesignSystem.Radius.card)`: "",
		`.font(DesignSystem.Typography.caption)`:                   "",
		`if layer.cornerRadius == 0 { }`:                           "",
		`// .font(.system(size: 10))`:                              "",
		`Text(".font(.system(size: 10))")`:                         "",
	}
	for src, want := range cases {
		code := lexSwift("sample.swift", src).Code
		got := ""
		for _, r := range designBypassRules {
			if r.re.MatchString(code) {
				got = r.name
			}
		}
		if got != want {
			t.Errorf("%q matched %q, want %q", src, got, want)
		}
	}
}
