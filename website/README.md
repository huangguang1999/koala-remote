# Koala website

The source of the Koala website: a home page, a privacy policy and a
support page, in Simplified Chinese at the top of `website/` and in English
under `website/en/`. It is plain HTML and CSS with no JavaScript, and it
loads nothing from another site: no web fonts, CDN, analytics, tracking or
embedded video. The privacy policy says so, and the site has to be true to
it. It must also load in mainland China, which rules out every third-party
host anyway.

## Layout

| Path | Contents |
| --- | --- |
| `website/index.html`, `website/privacy.html`, `website/support.html`, `website/404.html` | Chinese pages (`lang="zh-Hans"`) |
| `website/en/` | The same pages in English (`lang="en"`) |
| `website/assets/site.css` | The only stylesheet. Colors come from `ios/Interaction/DesignSystem.swift`, with a light and a dark palette selected by `prefers-color-scheme`. |
| `website/assets/architecture*.svg` | Copies of the diagrams in `docs/images/`; the guard checks that they stay identical. |
| `website/assets/koala-icon-192.png`, `website/assets/apple-touch-icon.png`, `website/assets/favicon-32.png` | The app icon (`ios/Assets.xcassets/AppIcon.appiconset/koala-icon-1024.png`) scaled down. |
| `website/build.sh` | Builds the deployable directory. |
| `website/deploy/Caddyfile.example` | A Caddy 2 site block for serving the built directory. |

## Rules for the pages

- Every page links to the same page in the other language, with `hreflang`.
- Links inside the site are relative (`privacy.html`, `../assets/site.css`).
  The 404 pages are the exception: the server returns them for any path, so
  their links start at the site root (`/assets/site.css`).
- External links are allowed only to the addresses listed in
  `scripts/guards/testdata/website-external-links.txt`. They are links a
  visitor follows, never resources the page loads.
- No `<script>`, no `style=` attribute, no `<style>` element and no inline
  event handler: the Content Security Policy in
  `website/deploy/Caddyfile.example` allows only the site's own stylesheet
  and images.
- Every `<img>` has an `alt` text. A decorative image next to the same text
  has `alt=""` together with `aria-hidden="true"`.
- Text keeps a contrast of at least 4.5:1 in both palettes.
- What the pages say about the apps (requirements, connection paths, what
  is stored where, what is sent where) follows the code. When the behavior
  changes, change both languages of the privacy policy and its effective
  date in the same change. `docs/reference.md` lists the files and settings
  Koala stores; `SECURITY.md` describes what the relay can see.

`make guards` runs `scripts/guards/website_test.go`, which checks these
rules; `make test-scripts` runs `scripts/tests/test-website-build.sh`, which
checks `build.sh`.

## Building

```bash
KOALA_GITHUB_REPO=<owner>/<repo> \
KOALA_APP_STORE_URL=https://apps.apple.com/... \
KOALA_ICP_TEXT='<ICP filing number>' \
website/build.sh <output-dir>
```

The output directory must not exist yet, or be empty, and must be outside
`website/`. The values are kept out of the repository and come only from
the environment:

| Variable | Effect |
| --- | --- |
| `KOALA_GITHUB_REPO` | Required. Replaces `<owner>/<repo>` in every GitHub link (Releases, Issues, relay guide, security policy). |
| `KOALA_APP_STORE_URL` | Optional. Turns the “coming soon” App Store labels into links. Must be an `https://apps.apple.com/` address. |
| `KOALA_ICP_TEXT` | Optional. Shows the ICP filing number in the footer, linked to `https://beian.miit.gov.cn/`. Without it the footer line is left out. |

`build.sh` prints whether each value was set and never prints a value. It
fails if a placeholder or marker is left in the output.

`website/build.sh --draft <output-dir>` keeps the `<owner>/<repo>`
placeholders and the screenshot placeholders, to look at the layout before
the values and screenshots exist. Without `--draft`, a screenshot section
that still holds placeholders is left out of the output.

## Screenshots

The home page has a screenshot section between the markers
`<!-- koala:screenshots:start -->` and `<!-- koala:screenshots:end -->`.
Each slot is a `<div class="screenshot-placeholder">`. To add a screenshot,
replace the placeholder `div` of its slot with an image, in both languages:

```html
<img src="assets/screenshots/home-zh.png" width="1320" height="2868"
     alt="(what the screenshot shows)">
```

- Size: 1320 × 2868 pixels, portrait, PNG (the App Store size for 6.9-inch
  iPhones, so the same images can serve both). The page shows them at most
  260 CSS pixels wide.
- Slots, left to right: the home screen; controlling the Mac (trackpad mode
  with the shortcut bar); the file transfer panel.
- Use the Chinese interface for the Chinese page and the English interface
  for the English page, and write an `alt` text in the page's language.
- Show no real personal content: no real Mac desktop with your files, no
  pairing QR code, no addresses, names or tokens.

Once a slot holds an image instead of a placeholder, `build.sh` keeps the
section.

## Deploying

`website/deploy/Caddyfile.example` serves the built directory with compression,
cache headers, security headers including a Content Security Policy, the
Chinese site at `/`, the English site at `/en/` and a 404 page in each
language. Replace `koala.example.com` and the root directory with the real
values; Caddy handles the certificate. The site block does not enable
access logs.
