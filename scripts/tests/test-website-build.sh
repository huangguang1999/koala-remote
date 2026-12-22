#!/usr/bin/env bash
# Tests for website/build.sh.
#
# Usage: scripts/tests/test-website-build.sh
#
# Every value is made up: example-owner/example-repo, an App Store address
# with a fake identifier, and an ICP text that is obviously not a filing
# number. The script is run on a copy of website/ where a test needs to
# break a page.

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/../.." && pwd)
BUILD="$REPO_ROOT/website/build.sh"
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-website-build.XXXXXX")
cleanup() { rm -rf "$TMP_ROOT"; }
trap cleanup EXIT

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }

FAKE_REPO="example-owner/example-repo"
FAKE_URL="https://apps.apple.com/app/koala-example/id1"
# Characters that must be escaped in HTML, so the test also checks escaping.
FAKE_ICP='TEST-ICP <b>&"fake"'
FAKE_ICP_ESCAPED='TEST-ICP &lt;b&gt;&amp;&quot;fake&quot;'

# Values set in the caller's shell must not change what the tests see.
unset KOALA_GITHUB_REPO KOALA_APP_STORE_URL KOALA_ICP_TEXT

# --- 1. No repository and no --draft: refused before writing anything ------
rc=0
"$BUILD" "$TMP_ROOT/out1" > "$TMP_ROOT/log1" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then pass "missing KOALA_GITHUB_REPO exits non-zero ($rc)"; else fail "missing KOALA_GITHUB_REPO unexpectedly succeeded"; fi
if [ ! -e "$TMP_ROOT/out1" ]; then pass "refused build creates no output directory"; else fail "refused build created the output directory"; fi

# --- 2. Draft build without values ------------------------------------------
rc=0
"$BUILD" --draft "$TMP_ROOT/out2" > "$TMP_ROOT/log2" 2>&1 || rc=$?
OUT2="$TMP_ROOT/out2"
if [ "$rc" -eq 0 ]; then pass "draft build exits 0"; else fail "draft build exited $rc: $(cat "$TMP_ROOT/log2")"; fi
if [ -f "$OUT2/index.html" ] && [ -f "$OUT2/en/index.html" ] && [ -f "$OUT2/assets/site.css" ]; then
    pass "draft build copies pages and assets"
else
    fail "draft build is missing pages or assets"
fi
if [ ! -e "$OUT2/build.sh" ] && [ ! -e "$OUT2/README.md" ] && [ ! -e "$OUT2/deploy" ]; then
    pass "build.sh, README.md and deploy/ are not published"
else
    fail "build.sh, README.md or deploy/ ended up in the output"
fi
if grep -F -q '<owner>/<repo>' "$OUT2/index.html"; then pass "draft keeps <owner>/<repo>"; else fail "draft replaced <owner>/<repo>"; fi
if grep -F -q 'screenshot-placeholder' "$OUT2/index.html"; then pass "draft keeps screenshot placeholders"; else fail "draft removed screenshot placeholders"; fi
if grep -F -q '即将上架' "$OUT2/index.html" && grep -F -q 'Coming soon' "$OUT2/en/index.html"; then
    pass "without KOALA_APP_STORE_URL the coming-soon labels stay"
else
    fail "coming-soon labels are missing"
fi
if ! grep -R -q -F 'beian.miit.gov.cn' "$OUT2"; then pass "without KOALA_ICP_TEXT the ICP line is left out"; else fail "ICP line present without KOALA_ICP_TEXT"; fi
if ! grep -R -q -E '\{\{KOALA_|koala:(app-store|icp|screenshots)' "$OUT2"; then
    pass "draft output has no tokens or markers"
else
    fail "draft output still has tokens or markers"
fi

# --- 3. Full build with every value -----------------------------------------
rc=0
KOALA_GITHUB_REPO="$FAKE_REPO" KOALA_APP_STORE_URL="$FAKE_URL" KOALA_ICP_TEXT="$FAKE_ICP" \
    "$BUILD" "$TMP_ROOT/out3" > "$TMP_ROOT/log3" 2>&1 || rc=$?
OUT3="$TMP_ROOT/out3"
if [ "$rc" -eq 0 ]; then pass "full build exits 0"; else fail "full build exited $rc: $(cat "$TMP_ROOT/log3")"; fi
if grep -F -q "https://github.com/$FAKE_REPO/releases" "$OUT3/index.html" \
    && grep -F -q "https://github.com/$FAKE_REPO/issues" "$OUT3/en/support.html"; then
    pass "GitHub links are filled in"
else
    fail "GitHub links were not filled in"
fi
if ! grep -R -q -F '<owner>/<repo>' "$OUT3"; then pass "no <owner>/<repo> is left"; else fail "<owner>/<repo> is left in the full build"; fi
if grep -F -q "href=\"$FAKE_URL\"" "$OUT3/index.html" && grep -F -q "href=\"$FAKE_URL\"" "$OUT3/en/index.html"; then
    pass "App Store links are filled in for both languages"
else
    fail "App Store links are missing"
fi
if ! grep -F -q '即将上架' "$OUT3/index.html" && ! grep -F -q 'Coming soon' "$OUT3/en/index.html"; then
    pass "coming-soon labels are replaced"
else
    fail "coming-soon labels remain next to the App Store link"
fi
icp_pages=$(grep -R -l -F "$FAKE_ICP_ESCAPED" "$OUT3" | wc -l | tr -d ' ')
html_pages=$(find "$OUT3" -name '*.html' | wc -l | tr -d ' ')
if [ "$icp_pages" -eq "$html_pages" ] && [ "$html_pages" -gt 0 ]; then
    pass "ICP text is HTML-escaped on every page ($icp_pages of $html_pages)"
else
    fail "ICP text found escaped on $icp_pages of $html_pages pages"
fi
if grep -F -q 'href="https://beian.miit.gov.cn/"' "$OUT3/privacy.html"; then pass "ICP line links to beian.miit.gov.cn"; else fail "ICP link is missing"; fi
if ! grep -R -q -F --include='*.html' 'screenshot-placeholder' "$OUT3"; then pass "screenshot placeholders are left out"; else fail "screenshot placeholders are published"; fi
if grep -F -q 'section(s) left out' "$TMP_ROOT/log3"; then pass "build reports the screenshot sections it left out"; else fail "build does not report left-out screenshot sections"; fi
leaked=0
for value in "$FAKE_REPO" "$FAKE_URL" "TEST-ICP"; do
    if grep -F -q -- "$value" "$TMP_ROOT/log3"; then leaked=1; fi
done
if [ "$leaked" -eq 0 ]; then pass "build output prints no value"; else fail "build output contains a value"; fi

# --- 4. A screenshot section with real images is kept -----------------------
SITE_COPY="$TMP_ROOT/site-copy"
cp -R "$REPO_ROOT/website" "$SITE_COPY"
sed -e 's|<div class="screenshot-placeholder">[^<]*<br>[^<]*</div>|<img src="assets/koala-icon-192.png" width="192" height="192" alt="sample">|' \
    "$SITE_COPY/index.html" > "$SITE_COPY/index.html.new"
mv "$SITE_COPY/index.html.new" "$SITE_COPY/index.html"
if grep -F -q 'screenshot-placeholder' "$SITE_COPY/index.html"; then
    fail "test setup: could not replace the placeholders"
else
    rc=0
    KOALA_GITHUB_REPO="$FAKE_REPO" "$SITE_COPY/build.sh" "$TMP_ROOT/out4" > "$TMP_ROOT/log4" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ] && grep -F -q 'alt="sample"' "$TMP_ROOT/out4/index.html"; then
        pass "a screenshot section without placeholders is kept"
    else
        fail "a screenshot section with images was dropped (rc=$rc)"
    fi
fi

# --- 5. Bad values are refused ----------------------------------------------
check_refused() {
    label="$1"; shift
    rc=0
    env "$@" "$BUILD" "$TMP_ROOT/refused" > "$TMP_ROOT/log5" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ] && [ ! -e "$TMP_ROOT/refused" ]; then
        pass "$label is refused ($rc)"
    else
        fail "$label was accepted"
        rm -rf "$TMP_ROOT/refused"
    fi
}
check_refused "a repository that is not owner/repo" KOALA_GITHUB_REPO="not a repo"
check_refused "an App Store address over http" KOALA_GITHUB_REPO="$FAKE_REPO" KOALA_APP_STORE_URL="http://apps.apple.com/app/id1"
check_refused "an address on another host" KOALA_GITHUB_REPO="$FAKE_REPO" KOALA_APP_STORE_URL="https://apps.example.com/app/id1"
check_refused "an App Store address with a quote" KOALA_GITHUB_REPO="$FAKE_REPO" KOALA_APP_STORE_URL='https://apps.apple.com/app/id1"x'
check_refused "an ICP text with a line break" KOALA_GITHUB_REPO="$FAKE_REPO" KOALA_ICP_TEXT="$(printf 'one\ntwo')"

# --- 6. Output directory rules ----------------------------------------------
mkdir -p "$TMP_ROOT/not-empty"
: > "$TMP_ROOT/not-empty/keep.txt"
rc=0
KOALA_GITHUB_REPO="$FAKE_REPO" "$BUILD" "$TMP_ROOT/not-empty" > "$TMP_ROOT/log6" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ -f "$TMP_ROOT/not-empty/keep.txt" ] && [ "$(ls -A "$TMP_ROOT/not-empty")" = "keep.txt" ]; then
    pass "a non-empty output directory is refused and left alone"
else
    fail "a non-empty output directory was used"
fi
rc=0
KOALA_GITHUB_REPO="$FAKE_REPO" "$SITE_COPY/build.sh" "$SITE_COPY/out" > "$TMP_ROOT/log7" 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$SITE_COPY/out" ]; then
    pass "an output directory inside website/ is refused before it is created"
else
    fail "an output directory inside website/ was accepted or created"
fi

# --- 7. A broken marker fails the build -------------------------------------
BROKEN="$TMP_ROOT/site-broken"
cp -R "$REPO_ROOT/website" "$BROKEN"
grep -v 'koala:icp:end -->' "$BROKEN/privacy.html" > "$BROKEN/privacy.html.new"
mv "$BROKEN/privacy.html.new" "$BROKEN/privacy.html"
rc=0
KOALA_GITHUB_REPO="$FAKE_REPO" "$BROKEN/build.sh" "$TMP_ROOT/out8" > "$TMP_ROOT/log8" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then pass "an unterminated marker block fails the build ($rc)"; else fail "an unterminated marker block was accepted"; fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
