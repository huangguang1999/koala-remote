# App Store materials

Store text and submission notes for the iPhone app, kept in the repository so
that changes to them are reviewed like code. Nothing here is uploaded
automatically: whoever submits the app copies or uploads it by hand.

| Path | Contents |
| --- | --- |
| `appstore/metadata/zh-Hans/`, `appstore/metadata/en-US/` | Store text in the layout of fastlane `deliver` (one file per field). |
| `appstore/review-notes.md` | The "Notes" text for App Review, in English, with the steps a reviewer follows on their own Mac. |
| `appstore/compliance.md` | Suggested answers, with reasons, for export compliance, the China mainland ICP filing number, App Privacy, age rating, content rights, category and the review guidelines that matter for Koala. In Chinese. |

## Fields

Each locale directory holds these files. Every file is one value and ends
with a newline.

| File | App Store Connect field | Limit |
| --- | --- | --- |
| `name.txt` | Name | 30 characters |
| `subtitle.txt` | Subtitle | 30 characters |
| `keywords.txt` | Keywords | 100 bytes, comma-separated, no spaces around commas |
| `promotional_text.txt` | Promotional Text | 170 characters |
| `description.txt` | Description | 4000 characters |
| `release_notes.txt` | What's New in This Version | 4000 characters |
| `privacy_url.txt` | Privacy Policy URL | one `https://` address |
| `support_url.txt` | Support URL | one `https://` address |
| `marketing_url.txt` | Marketing URL | one `https://` address |

`make guards` runs `scripts/guards/appstore_test.go`, which checks:

- both locales exist and hold every file;
- the limits above, counting characters as Unicode code points and keywords
  in UTF-8 bytes;
- keywords have no empty or repeated entry, no space next to a comma and no
  full-width comma;
- the name, subtitle and keywords contain no Apple trademark (Mac, macOS,
  iPhone, iPad, iOS, Apple, AirPlay, iCloud and others; see
  `TestAppStoreNamesAvoidAppleTrademarks`), and the name contains "Koala";
- each address is the matching page of the website in the locale's language,
  and that page exists under `website/`;
- the App Review notes fit the 4000-character field.

## Placeholders to replace before submitting

| Placeholder | Where | Replace with |
| --- | --- | --- |
| `koala.example.com` | `metadata/*/privacy_url.txt`, `support_url.txt`, `marketing_url.txt` | The website's host name, once it is deployed. |
| `<DEMO_VIDEO_URL>` | `review-notes.md` | A link to the demo video. |
| `<MAC_DOWNLOAD_URL>` | `review-notes.md` | The Releases page of the public repository. |

Replace them in the copy you upload or paste, not in the repository: the
repository is published, and the host name and repository address are kept
out of it. The guard accepts only `koala.example.com`, so a real host name
written here by mistake fails `make guards`.

## Not kept here

- Contact names, email addresses and phone numbers for App Review, the
  copyright line, the Apple ID of the app, the bundle ID, the Team ID and the
  ICP filing numbers. They are entered in App Store Connect only.
- Screenshots. The App Store needs 6.9-inch iPhone screenshots
  (1320 × 2868 pixels, portrait). The website uses the same size; see
  `website/README.md`.
- Price (free) and availability (including China mainland) are set in App
  Store Connect; `compliance.md` explains the choices.

## Uploading with fastlane (optional)

```bash
fastlane deliver --metadata_path <copy-of-appstore/metadata> \
  --skip_binary_upload --skip_screenshots
```

App Store Connect has no "What's New" field for an app's first version. For
the first upload, use a copy of `appstore/metadata/` without the
`release_notes.txt` files; from the second version on, rewrite them for each
version.
