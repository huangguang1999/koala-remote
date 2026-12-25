# Notes for App Review

This file holds the text for the "Notes" field under App Review Information in
App Store Connect. Copy everything between the two marker lines into that
field after replacing the two placeholders:

- `<DEMO_VIDEO_URL>`: a link to the demo video (an unlisted video or a file
  link that does not need a sign-in). The video shows the steps below on a
  real Mac and iPhone; record it with a test Mac that holds nothing
  personal.
- `<MAC_DOWNLOAD_URL>`: the GitHub Releases page of the public repository,
  `https://github.com/<owner>/<repo>/releases`, which must hold a signed
  and notarized Koala for Mac build by the time the app is submitted.

Leave the sign-in fields of App Review Information empty: Koala has no
account. The contact fields there are filled in App Store Connect and never
in this repository. `TestAppStoreReviewNotesFitTheField` in
`scripts/guards/appstore_test.go` checks that the text fits the field.

<!-- review-notes:start -->
Koala Remote is a generic remote desktop client for the user's own Mac. It shows the whole screen of a Mac that the user owns and has paired with the phone (or a virtual display that the Mac creates for the phone), and sends touch and keyboard input back to it. It does not mirror a specific app or service, has no store or purchase screens, and has no account. The phone connects directly to the user's Mac; the app talks to no server of ours.

Because the app needs a Mac to connect to, it has no content of its own and no demo mode.

DEMO VIDEO
<DEMO_VIDEO_URL>
The video shows: installing Koala for Mac and granting its permissions, pairing by QR code, connecting over a USB cable, controlling the Mac (trackpad mode, tapping, the keyboard with its shortcut bar), sending a file from the phone to the Mac, and Picture in Picture when the app goes to the background.

HOW TO TRY IT WITH YOUR OWN MAC (about 5 minutes)
You need a Mac with macOS 26 or later, the iPhone with the app, and a USB cable.
1. On the Mac, download Koala for Mac (free and open source) from <MAC_DOWNLOAD_URL>, move Koala to the Applications folder and open it. Koala appears in the menu bar.
2. The setup window asks for two permissions. In System Settings > Privacy & Security, turn on Koala under Screen Recording (to capture the screen and system audio) and under Accessibility, called Device Control and Data Access since macOS 27 (to apply the pointer and keyboard input from the phone). Relaunch Koala if the setup window asks for it.
3. The setup window then shows a pairing QR code. It is also available later from the menu bar icon: "Show Pairing QR Code…".
4. On the iPhone, open Koala, tap "Scan to Pair" and allow camera access. The camera is used only to scan this code. The phone saves the pairing key for this Mac.
5. Connect the iPhone to the Mac with the USB cable. If the iPhone asks whether to trust the computer, tap Trust. Koala connects by itself within a few seconds and shows the Mac's screen.
6. Drag on the screen to move the pointer, tap to click and drag with two fingers to scroll. Open the floating keyboard to type, and use "Send and receive files" to move a file between the phone and the Mac.

OTHER CONNECTION PATHS (not needed for review)
- Same network: currently needs the command-line server on the Mac (koala-mac serve --lan). The app asks for local network access to find Macs advertised over Bonjour (_koala._tcp).
- Across networks: needs a relay that the user deploys on their own server. Koala runs no public relay.

PERMISSIONS AND BACKGROUND MODE
- Camera: only to scan the pairing QR code. Pasting the pairing text works too.
- Local network: to find and connect to the user's Mac on the same network.
- Background mode "audio": used only for Picture in Picture. When the user leaves the app during a session, the Mac's screen keeps showing in a Picture in Picture window, with the Mac's audio if the user turned it on. This can be turned off in the app's settings; without Picture in Picture the session pauses in the background.
- The app collects no data, contains no analytics or advertising code, and has no in-app purchases.
<!-- review-notes:end -->
