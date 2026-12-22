#!/usr/bin/env bash
# Tests for scripts/release-koala-mac-app.sh that run nothing that signs,
# notarizes or builds: argument checks, the dry run with every private value
# replaced by a placeholder, the order in which nested code is signed, and the
# checks that stop a release before it starts.
#
# Usage: scripts/tests/test-release-koala-mac-app.sh
#
# The script reads plists with plutil, so the tests run on macOS only and are
# skipped elsewhere. Each case runs under every bash found: the one running
# this file and /bin/bash, which is bash 3.2 on macOS. All private values are
# made up and assembled at run time.

set -euo pipefail

if [ "$(uname -s)" != "Darwin" ]; then
    echo "skipped: scripts/release-koala-mac-app.sh needs macOS (plutil)"
    exit 0
fi

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
RELEASE="$SCRIPT_DIR/../release-koala-mac-app.sh"
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-release-mac.XXXXXX")
TMP_ROOT=$(cd -- "$TMP_ROOT" && pwd -P)
cleanup() { rm -rf "$TMP_ROOT"; }
trap cleanup EXIT

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }

SHELLS=("$BASH")
if [ -x /bin/bash ] && [ "$(/bin/bash -c 'echo "$BASH_VERSION"')" != "$BASH_VERSION" ]; then
    SHELLS+=(/bin/bash)
fi

# Fake private values, built from pieces.
FAKE_TEAM="ZZ""TEST""0001"
FAKE_NAME="Fake""Person Example"
FAKE_IDENTITY="Developer ID Application: $FAKE_NAME ($FAKE_TEAM)"
FAKE_KEY_ID="ZZKEY""00001"
FAKE_ISSUER="00000000-""0000-4000-8000-""000000000001"
FAKE_HOME="$TMP_ROOT/home-of-""fakeuser"
mkdir -p "$FAKE_HOME/keys"
FAKE_KEY_PATH="$FAKE_HOME/keys/AuthKey_$FAKE_KEY_ID.p8"
printf 'not a key\n' > "$FAKE_KEY_PATH"
chmod 600 "$FAKE_KEY_PATH"

# Run the release script with a clean environment: no private setting leaks in
# from the caller, and none can be read from a Config.xcconfig because each
# case sets every one of them explicitly (empty means "not set").
run_release() {
    local shell="$1" out="$2"
    shift 2
    env -u KOALA_DEVELOPER_ID_IDENTITY -u KOALA_TEAM_ID -u KOALA_NOTARY_KEY_PATH \
        -u KOALA_NOTARY_KEY_ID -u KOALA_NOTARY_ISSUER_ID -u KOALA_NOTARY_TIMEOUT \
        HOME="$FAKE_HOME" "${CASE_ENV[@]+"${CASE_ENV[@]}"}" \
        "$shell" "$RELEASE" "$@" > "$out" 2>&1
}

FAKE_ENV=(
    "KOALA_DEVELOPER_ID_IDENTITY=$FAKE_IDENTITY"
    "KOALA_TEAM_ID=$FAKE_TEAM"
    "KOALA_NOTARY_KEY_PATH=$FAKE_KEY_PATH"
    "KOALA_NOTARY_KEY_ID=$FAKE_KEY_ID"
    "KOALA_NOTARY_ISSUER_ID=$FAKE_ISSUER"
)

# A fake Mach-O file: the 64-bit little-endian magic and a few bytes.
macho() {
    mkdir -p "$(dirname -- "$1")"
    printf '\317\372\355\376\014\000\000\001\000\000\000\000' > "$1"
}

info_plist() {
    mkdir -p "$(dirname -- "$1")"
    cat > "$1" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>$2</string>
	<key>CFBundleIdentifier</key>
	<string>com.example.koala.fixture</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
</dict>
</plist>
EOF
}

# A fixture app with code nested the ways a real app can nest it.
FIXTURE="$TMP_ROOT/fixture/Koala.app"
C="$FIXTURE/Contents"
info_plist "$C/Info.plist" Koala
macho "$C/MacOS/Koala"
macho "$C/Frameworks/Foo.framework/Versions/A/Foo"
macho "$C/Frameworks/Foo.framework/Versions/A/Helpers/foo-helper"
ln -s A "$C/Frameworks/Foo.framework/Versions/Current"
ln -s Versions/Current/Foo "$C/Frameworks/Foo.framework/Foo"
macho "$C/Frameworks/libbar.dylib"
info_plist "$C/Library/LoginItems/KoalaHelper.app/Contents/Info.plist" KoalaHelper
macho "$C/Library/LoginItems/KoalaHelper.app/Contents/MacOS/KoalaHelper"
macho "$C/Library/LoginItems/KoalaHelper.app/Contents/Frameworks/Baz.framework/Baz"
mkdir -p "$C/Resources/Koala_Resources.bundle/Contents/Resources"
printf 'text\n' > "$C/Resources/Koala_Resources.bundle/Contents/Resources/strings.txt"
printf 'text\n' > "$C/Resources/notes.txt"

# A fixture app with a script next to the main executable.
BAD_FIXTURE="$TMP_ROOT/bad-fixture/Koala.app"
info_plist "$BAD_FIXTURE/Contents/Info.plist" Koala
macho "$BAD_FIXTURE/Contents/MacOS/Koala"
printf '#!/bin/sh\necho hi\n' > "$BAD_FIXTURE/Contents/MacOS/launch.sh"

OUT_PARENT="$FAKE_HOME/releases"
mkdir -p "$OUT_PARENT"

for SHELL_BIN in "${SHELLS[@]}"; do
    S="$(basename -- "$SHELL_BIN") $("$SHELL_BIN" -c 'echo "${BASH_VERSINFO[0]}"')"
    CASE_ENV=()

    # --- usage errors exit 2 and create nothing ------------------------------
    for args in "" "--dry-run --unsigned $OUT_PARENT/a" "--app $FIXTURE $OUT_PARENT/a" \
        "--bogus $OUT_PARENT/a" "--dry-run --build-number 12ab $OUT_PARENT/a" \
        "--dry-run --build-number 0123 $OUT_PARENT/a" "$OUT_PARENT/a $OUT_PARENT/b"; do
        rc=0
        # Word splitting of $args is intended: each case is a list of words.
        # shellcheck disable=SC2086
        run_release "$SHELL_BIN" "$TMP_ROOT/usage.txt" $args || rc=$?
        label="${args//$OUT_PARENT/<out>}"
        label="${label//$FIXTURE/<fixture>}"
        if [ "$rc" -eq 2 ] && [ ! -e "$OUT_PARENT/a" ]; then
            pass "[$S] usage error exits 2: '$label'"
        else
            fail "[$S] usage error '$label' exited $rc: $(cat "$TMP_ROOT/usage.txt")"
        fi
    done

    rc=0
    run_release "$SHELL_BIN" "$TMP_ROOT/inrepo.txt" --dry-run "$SCRIPT_DIR/release-out" || rc=$?
    if [ "$rc" -eq 2 ] && grep -q '输出目录在仓库里' "$TMP_ROOT/inrepo.txt"; then
        pass "[$S] an output directory inside the repository is refused"
    else
        fail "[$S] output directory inside the repository: exit $rc"
    fi

    mkdir -p "$OUT_PARENT/not-empty"
    printf 'old\n' > "$OUT_PARENT/not-empty/SHA256SUMS"
    rc=0
    run_release "$SHELL_BIN" "$TMP_ROOT/notempty.txt" --unsigned "$OUT_PARENT/not-empty" || rc=$?
    if [ "$rc" -eq 2 ] && grep -q '必须是空的' "$TMP_ROOT/notempty.txt"; then
        pass "[$S] a non-empty output directory is refused before building"
    else
        fail "[$S] non-empty output directory: exit $rc: $(cat "$TMP_ROOT/notempty.txt")"
    fi
    rm -rf "$OUT_PARENT/not-empty"

    # --- dry run with every private value set --------------------------------
    CASE_ENV=("${FAKE_ENV[@]}")
    OUT="$OUT_PARENT/dry"
    rc=0
    run_release "$SHELL_BIN" "$TMP_ROOT/dry.txt" --dry-run --build-number 202601020304 \
        --app "$FIXTURE" "$OUT" || rc=$?
    if [ "$rc" -eq 0 ]; then
        pass "[$S] dry run with fake settings exits 0"
    else
        fail "[$S] dry run exited $rc: $(cat "$TMP_ROOT/dry.txt")"
    fi
    if [ ! -e "$OUT" ]; then
        pass "[$S] dry run creates nothing"
    else
        fail "[$S] dry run created $OUT"
    fi
    leaked=""
    for value in "$FAKE_IDENTITY" "$FAKE_NAME" "$FAKE_TEAM" "$FAKE_KEY_ID" "$FAKE_ISSUER" \
        "$FAKE_KEY_PATH" "$FAKE_HOME" "com.example.koala.fixture"; do
        if grep -F -q -- "$value" "$TMP_ROOT/dry.txt"; then
            leaked="$leaked [$value]"
        fi
    done
    if [ -z "$leaked" ]; then
        pass "[$S] dry run prints no private value, home path or bundle ID"
    else
        fail "[$S] dry run printed:$leaked"
    fi
    missing=""
    for placeholder in "--sign <DEVELOPER_ID_APPLICATION>" "--key <NOTARY_KEY_PATH>" \
        "--key-id <NOTARY_KEY_ID>" "--issuer <NOTARY_ISSUER_ID>" "CFBundleIdentifier=<BUNDLE_ID>" \
        "CURRENT_PROJECT_VERSION=202601020304" "--options runtime --timestamp" \
        "ditto -c -k --keepParent ~/releases/dry/Koala.app" "stapler staple ~/releases/dry/Koala.app" \
        "stapler staple ~/releases/dry/Koala-" "spctl --assess --type execute" \
        "spctl --assess --type open --context context:primary-signature" "shasum -a 256 -c SHA256SUMS"; do
        if ! grep -F -q -- "$placeholder" "$TMP_ROOT/dry.txt"; then
            missing="$missing [$placeholder]"
        fi
    done
    if [ -z "$missing" ]; then
        pass "[$S] dry run prints every release step with placeholders"
    else
        fail "[$S] dry run output lacks:$missing"
    fi

    # Nested code is signed deepest first, bundles as bundles, the app last
    # and with the entitlements; paths are those of the release, not --app.
    grep -E '^    \$ codesign --force --sign' "$TMP_ROOT/dry.txt" > "$TMP_ROOT/signs.txt" || true
    sed -E 's/.* //' "$TMP_ROOT/signs.txt" > "$TMP_ROOT/sign-order.txt"
    R="~/releases/dry/Koala.app/Contents"
    cat > "$TMP_ROOT/sign-expected.txt" <<EOF
$R/Frameworks/Foo.framework/Versions/A/Helpers/foo-helper
$R/Library/LoginItems/KoalaHelper.app/Contents/Frameworks/Baz.framework
$R/Library/LoginItems/KoalaHelper.app
$R/Frameworks/Foo.framework
$R/Frameworks/libbar.dylib
~/releases/dry/Koala.app
~/releases/dry/Koala-1.0.dmg
EOF
    if cmp -s "$TMP_ROOT/sign-order.txt" "$TMP_ROOT/sign-expected.txt"; then
        pass "[$S] nested code is signed deepest first, then the app, then the DMG"
    else
        fail "[$S] signing order differs: $(diff "$TMP_ROOT/sign-expected.txt" "$TMP_ROOT/sign-order.txt" | tr '\n' ' ')"
    fi
    with_entitlements="$(grep -c -- '--entitlements' "$TMP_ROOT/signs.txt" || true)"
    if [ "$with_entitlements" -eq 1 ] && grep -- '--entitlements' "$TMP_ROOT/signs.txt" | grep -q 'Koala.app$'; then
        pass "[$S] only the app itself is signed with the entitlements"
    else
        fail "[$S] --entitlements used $with_entitlements time(s)"
    fi
    if grep -E -q -- '--deep' "$TMP_ROOT/signs.txt"; then
        fail "[$S] signing uses --deep"
    else
        pass "[$S] signing never uses --deep"
    fi

    # --- dry run without any private setting ---------------------------------
    CASE_ENV=("KOALA_DEVELOPER_ID_IDENTITY=" "KOALA_TEAM_ID=")
    rc=0
    run_release "$SHELL_BIN" "$TMP_ROOT/dry-empty.txt" --dry-run "$OUT_PARENT/dry-empty" || rc=$?
    if [ "$rc" -eq 0 ] && grep -q '未设置' "$TMP_ROOT/dry-empty.txt" \
        && grep -F -q -- '--sign <DEVELOPER_ID_APPLICATION>' "$TMP_ROOT/dry-empty.txt"; then
        pass "[$S] dry run without settings reports them as not set and prints placeholders"
    else
        fail "[$S] dry run without settings: exit $rc: $(head -20 "$TMP_ROOT/dry-empty.txt")"
    fi

    # --- a script in Contents/MacOS stops the dry run ------------------------
    CASE_ENV=("${FAKE_ENV[@]}")
    rc=0
    run_release "$SHELL_BIN" "$TMP_ROOT/bad.txt" --dry-run --app "$BAD_FIXTURE" "$OUT_PARENT/bad" || rc=$?
    if [ "$rc" -eq 1 ] && grep -q 'launch.sh 不是 Mach-O' "$TMP_ROOT/bad.txt"; then
        pass "[$S] a non-Mach-O file in Contents/MacOS is refused"
    else
        fail "[$S] non-Mach-O file in Contents/MacOS: exit $rc: $(cat "$TMP_ROOT/bad.txt")"
    fi

    # --- a release with unusable settings stops before creating anything -----
    # The identity and the key path are both unusable, so this cannot reach a
    # build or a signature whatever the caller's Config.xcconfig holds.
    CASE_ENV=(
        "KOALA_DEVELOPER_ID_IDENTITY=Apple Development: $FAKE_NAME ($FAKE_TEAM)"
        "KOALA_TEAM_ID=$FAKE_TEAM"
        "KOALA_NOTARY_KEY_PATH=$FAKE_HOME/keys/missing.p8"
        "KOALA_NOTARY_KEY_ID=$FAKE_KEY_ID"
        "KOALA_NOTARY_ISSUER_ID=$FAKE_ISSUER"
    )
    rc=0
    run_release "$SHELL_BIN" "$TMP_ROOT/refused.txt" "$OUT_PARENT/refused" || rc=$?
    if [ "$rc" -eq 1 ] && [ ! -e "$OUT_PARENT/refused" ] \
        && ! grep -q 'xcodebuild build' "$TMP_ROOT/refused.txt"; then
        pass "[$S] a release with unusable settings stops before building and creates nothing"
    else
        fail "[$S] release with unusable settings: exit $rc: $(cat "$TMP_ROOT/refused.txt")"
    fi
    leaked=""
    for value in "$FAKE_NAME" "$FAKE_TEAM" "$FAKE_KEY_ID" "$FAKE_ISSUER" "$FAKE_HOME"; do
        if grep -F -q -- "$value" "$TMP_ROOT/refused.txt"; then
            leaked="$leaked [$value]"
        fi
    done
    if [ -z "$leaked" ]; then
        pass "[$S] the refusal prints no private value"
    else
        fail "[$S] the refusal printed:$leaked"
    fi
done

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
    exit 1
fi
exit 0
