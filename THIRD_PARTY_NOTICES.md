# Third-Party Notices

Koala includes the components and assets listed below. Each component is used under its own license, not under the MIT License in the root `LICENSE` file.

## Go relay (`relay/`)

The `koala-relay` server is the only part of this repository with a third-party code dependency. It requires one Go module:

- `github.com/gorilla/websocket` v1.5.3
  - License: BSD-2-Clause (two conditions: source redistributions must retain the copyright notice, list of conditions, and disclaimer; binary redistributions must reproduce them in the documentation and/or other materials provided with the distribution). The upstream `LICENSE` file contains no third clause prohibiting use of the authors' names for endorsement.
  - The full license text is reproduced verbatim below from the module source (`LICENSE` in `github.com/gorilla/websocket@v1.5.3`).

### gorilla/websocket v1.5.3 license

```text
Copyright (c) 2013 The Gorilla WebSocket Authors. All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

  Redistributions of source code must retain the above copyright notice, this
  list of conditions and the following disclaimer.

  Redistributions in binary form must reproduce the above copyright notice,
  this list of conditions and the following disclaimer in the documentation
  and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

If you distribute a compiled `koala-relay` binary, include the copyright notice, conditions, and disclaimer above in the accompanying documentation or materials.

## Swift applications and command-line tools

The Mac app, Mac command-line tool (`koala-mac`), iOS app, and shared Swift packages do not depend on any third-party Swift package. They use only Apple system frameworks and frameworks shipped with the project (`KoalaShared`, `KoalaMacKit`, `CVirtualDisplay`). Apple frameworks are governed by Apple's own SDK and platform license terms and are not redistributed under this project's MIT License.

## Visual style adapted from Magpie

The iOS design system in `ios/Interaction/DesignSystem.swift` adapts the visual
language of the open-source project **Magpie**, which is distributed under the
MIT License: the quiet single-surface layout, the light and dark palette
structure, card and segmented-control styling, and one restrained accent color. No Magpie source code is copied into this repository;
Koala only borrows the visual approach and implements its own SwiftUI components
(see `docs/design-system.md`). Magpie's MIT License is reproduced below as
required by its terms:

### Magpie license

```text
MIT License

Copyright (c) 2026 yetone

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Undocumented system interfaces (not third-party code)

The Mac side uses undocumented or private system interfaces of macOS, namely:

- The `CGVirtualDisplay`, `CGVirtualDisplayDescriptor`, `CGVirtualDisplaySettings`, and `CGVirtualDisplayMode` Objective-C classes, looked up at runtime by name in `Sources/CVirtualDisplay/CVirtualDisplayBridge.m`.
- The `_AXUIElementGetWindow` Accessibility function, looked up at runtime with `dlsym` in `Sources/KoalaMacKit/WindowAndApplicationManager.swift`, and the undocumented `AXFullScreen` Accessibility attribute.
- The `CGSSessionScreenIsLocked` key of the `CGSessionCopyCurrentDictionary()` session dictionary, read in `Sources/KoalaMacKit/MacStatusAndUnlockManager.swift`.

These are interfaces provided by macOS itself, not code copied from a third party, so they carry no third-party license obligation. They are not part of Apple's public API contract: they may change or disappear in any macOS update, they cannot be used in a Mac App Store build, and they are one reason the Mac app is distributed outside the App Store with local code signing. See `SECURITY.md` and `README.md` for the distribution impact.

## Fonts and images

Koala bundles no font files; all text uses system fonts.

The application icon files under `ios/Assets.xcassets/` and `mac/Assets.xcassets/` are original artwork created for Koala by the project author. They contain no third-party material and are covered by this repository's MIT License.
