#!/usr/bin/env bash
# Tests for scripts/leak-scan.sh.
#
# Usage: scripts/tests/test-leak-scan.sh
#
# Every fake value is built at run time from separate pieces, so this file
# itself contains no string that looks like an email address, an IP address,
# a token, a UUID or a hexadecimal key. All values are obviously fictional
# (example-fake, ZZZZ999999, fakename and similar).

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SCAN="$SCRIPT_DIR/../leak-scan.sh"
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-leak-scan.XXXXXX")
cleanup() { rm -rf "$TMP_ROOT"; }
trap cleanup EXIT

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }

repeat_str() {
    s="$1"; n="$2"; out=""; i=0
    while [ "$i" -lt "$n" ]; do out="$out$s"; i=$((i + 1)); done
    printf '%s' "$out"
}

# Fake values, assembled from pieces so the literals never appear in this file.
FAKE_EMAIL="fakeuser$(printf '%s' '@')fake-mail$(printf '%s' '.')test"
SAFE_NOREPLY="noreply$(printf '%s' '@')fake-host.test"
SAFE_EXAMPLE="someone$(printf '%s' '@')example.com"
SAFE_EXAMPLE_SUB="someone$(printf '%s' '@')mail.example.org"
FAKE_IP1="10$(printf '.')99.88.77"
FAKE_IP2="172$(printf '.')20.30.40"
FAKE_IP3="192$(printf '.')168.77.88"
SAFE_LOOPBACK="127$(printf '.')0.0.1"
SAFE_DOC1="192$(printf '.')0.2.44"
SAFE_DOC2="198$(printf '.')51.100.23"
SAFE_DOC3="203$(printf '.')0.113.9"
SAFE_NEAR1="172$(printf '.')15.0.1"
SAFE_NEAR2="172$(printf '.')32.0.1"
SAFE_BAD_OCTET="10$(printf '.')1.2.999"
SAFE_PUBLIC="203$(printf '.')0.114.1"
FAKE_UUID="feedface-0000$(printf '%s' '-')4000$(printf '%s' '-')8000$(printf '%s' '-')facefeed0000"
FAKE_HEX40=$(repeat_str "0a1b2c3d4e" 4)
FAKE_HEX64=$(repeat_str "a1b2c3d4e5f60718" 5)
FAKE_SK="sk$(printf '%s' '-')FAKEfakeFAKEfake1234567890"
FAKE_GHP="ghp$(printf '%s' '_')FAKEfakeFAKEfake1234567890"
FAKE_GPAT="github_pat$(printf '%s' '_')FAKEfake_FAKEfake_1234567890"
FAKE_AWS="AKIA$(repeat_str Z 16)"
FAKE_PEM="-----BEGIN RSA $(printf '%s' 'PRIVATE KEY')-----"
FAKE_PATH="/Users$(printf '/')fakename/Documents/project/file.txt"
SAFE_PATH="/Users$(printf '/')testuser/Documents/project/file.txt"
FAKE_DENY_FIXED="com.example-fake.ZZZZ999999"
FAKE_DENY_FIXED_UPPER="COM.EXAMPLE-FAKE.ZZZZ999999"
FAKE_DENY_REGEX="re:fake-[0-9]+-relay"
FAKE_DENY_REGEX_VALUE="shown: FAKE-4477-relay host"
FAKE_DENY_REGEX_VALUE2="also fake-99-relay"
FAKE_BIN_NAME="image-fake.png"
LEGACY_LATIN_A="Pock""etScreen"
LEGACY_LATIN_B="POCK""ET-SCREEN"
LEGACY_LATIN_C="pock""et screen"
LEGACY_ZH=$(printf '\351\232\217\350\272\253\345\261\217')

# All fake strings whose text must never appear in the scan output.
check_no_leak_in_output() {
    label="$1"; out_file="$2"
    for value in "$FAKE_EMAIL" "$FAKE_IP1" "$FAKE_IP2" "$FAKE_IP3" "$FAKE_UUID" \
        "$FAKE_HEX40" "$FAKE_HEX64" "$FAKE_SK" "$FAKE_GHP" "$FAKE_GPAT" "$FAKE_AWS" \
        "PRIVATE KEY" "$FAKE_PATH" "$FAKE_DENY_FIXED" \
        "FAKE-4477" "fake-99-relay" "$FAKE_DENY_FIXED_UPPER"; do
        if grep -F -q -- "$value" "$out_file"; then
            fail "$label: scan output contains a fake value"
            return
        fi
    done
    # Every non-summary line must be exactly path:line:rule (no extra text).
    bad=0
    while IFS= read -r line; do
        case "$line" in
            leak-scan:*) continue ;;
        esac
        if ! printf '%s\n' "$line" | grep -E -q '^[^:]+:[0-9]+:[a-z0-9-]+$'; then
            bad=1
        fi
    done < "$out_file"
    if [ "$bad" -eq 1 ]; then
        fail "$label: scan output has a line that is not path:line:rule"
    else
        pass "$label: output hides matched text and has path:line:rule format"
    fi
}

has_line() {
    grep -F -x -q -- "$1" "$2"
}

expect_finding() {
    label="$1"; file="$2"; line="$3"; rule="$4"; out="$5"
    if has_line "$file:$line:$rule" "$out"; then
        pass "$label"
    else
        fail "$label (expected $file:$line:$rule)"
    fi
}

expect_no_finding() {
    label="$1"; out="$2"; needle="$3"
    if grep -F -q -- "$needle" "$out"; then
        fail "$label (unexpected $needle)"
    else
        pass "$label"
    fi
}

# ---------------------------------------------------------------------------
# Fixture 1: one file per generic rule, one file of safe placeholders.
# ---------------------------------------------------------------------------
CASE1="$TMP_ROOT/case1"
mkdir -p "$CASE1/src" "$CASE1/Tests/KoalaSharedTests"
DENY1="$TMP_ROOT/denylist1.txt"
{
    printf '%s\n' "# comment line"
    printf '\n'
    printf '%s\n' "$FAKE_DENY_FIXED"
    printf '%s\n' "$FAKE_DENY_REGEX"
} > "$DENY1"

printf 'contact %s now\n' "$FAKE_EMAIL" > "$CASE1/src/email.txt"
printf 'host %s\nhost %s\nhost %s\n' "$FAKE_IP1" "$FAKE_IP2" "$FAKE_IP3" > "$CASE1/src/ip.txt"
printf 'device %s\nhex %s\nkey %s\n' "$FAKE_UUID" "$FAKE_HEX40" "$FAKE_HEX64" > "$CASE1/src/ids.txt"
printf 'a %s\nb %s\nc %s\nd %s\ne %s\n' "$FAKE_SK" "$FAKE_GHP" "$FAKE_GPAT" "$FAKE_AWS" "$FAKE_PEM" > "$CASE1/src/tokens.txt"
printf 'path %s\n' "$FAKE_PATH" > "$CASE1/src/path.txt"
printf 'prefix %s\n' "$FAKE_DENY_FIXED_UPPER" > "$CASE1/src/private-fixed.txt"
printf 'relay %s\n' "$FAKE_DENY_REGEX_VALUE" > "$CASE1/src/private-regex.txt"
printf 'old %s\nold %s\nold %s\nold %s\n' "$LEGACY_LATIN_A" "$LEGACY_LATIN_B" "$LEGACY_LATIN_C" "$LEGACY_ZH" > "$CASE1/src/legacy-name.txt"

cat > "$CASE1/src/safe.txt" <<EOF
mail $SAFE_NOREPLY and $SAFE_EXAMPLE and $SAFE_EXAMPLE_SUB
ip $SAFE_LOOPBACK $SAFE_DOC1 $SAFE_DOC2 $SAFE_DOC3 $SAFE_NEAR1 $SAFE_NEAR2 $SAFE_BAD_OCTET $SAFE_PUBLIC
path $SAFE_PATH
plain words without anything special
EOF

# Allowlisted: fixed HKDF vector path and rule.
printf 'XCTAssertEqual(room, "%s")\n' "$FAKE_HEX64" > "$CASE1/Tests/KoalaSharedTests/ProtocolAndSecurityTests.swift"
# Not allowlisted: same hex value on another path.
printf 'let key = "%s"\n' "$FAKE_HEX64" > "$CASE1/src/hex-escaping-allow.swift"
# Binary file: must be skipped and counted.
printf 'PNG\000fakeimage\000%s\000%s' "$FAKE_EMAIL" "$FAKE_HEX64" > "$CASE1/$FAKE_BIN_NAME"
# Empty file: counts as text, has no findings.
: > "$CASE1/src/empty.txt"

OUT1="$TMP_ROOT/out1.txt"
rc=0
KOALA_LEAK_DENYLIST="$DENY1" bash "$SCAN" "$CASE1" > "$OUT1" 2> "$TMP_ROOT/err1.txt" || rc=$?
if [ "$rc" -eq 1 ]; then pass "findings produce exit status 1"; else fail "expected exit 1, got $rc"; fi

expect_finding "email rule hits" "src/email.txt" 1 "email" "$OUT1"
expect_finding "private-ipv4 rule hits 10/8" "src/ip.txt" 1 "private-ipv4" "$OUT1"
expect_finding "private-ipv4 rule hits 172.16/12" "src/ip.txt" 2 "private-ipv4" "$OUT1"
expect_finding "private-ipv4 rule hits 192.168/16" "src/ip.txt" 3 "private-ipv4" "$OUT1"
expect_finding "apple-uuid rule hits" "src/ids.txt" 1 "apple-uuid" "$OUT1"
expect_finding "hex40 rule hits" "src/ids.txt" 2 "hex40" "$OUT1"
expect_finding "hex64 rule hits" "src/ids.txt" 3 "hex64" "$OUT1"
expect_finding "token-sk rule hits" "src/tokens.txt" 1 "token-sk" "$OUT1"
expect_finding "token-github rule hits" "src/tokens.txt" 2 "token-github" "$OUT1"
expect_finding "token-github-pat rule hits" "src/tokens.txt" 3 "token-github-pat" "$OUT1"
expect_finding "token-aws rule hits" "src/tokens.txt" 4 "token-aws" "$OUT1"
expect_finding "token-private-key rule hits" "src/tokens.txt" 5 "token-private-key" "$OUT1"
expect_finding "local-user-path rule hits" "src/path.txt" 1 "local-user-path" "$OUT1"
expect_finding "private fixed string hits case-insensitively" "src/private-fixed.txt" 1 "private-fixed-3" "$OUT1"
expect_finding "private regex hits" "src/private-regex.txt" 1 "private-regex-4" "$OUT1"
expect_finding "legacy-product-name hits CamelCase" "src/legacy-name.txt" 1 "legacy-product-name" "$OUT1"
expect_finding "legacy-product-name hits uppercase with hyphen" "src/legacy-name.txt" 2 "legacy-product-name" "$OUT1"
expect_finding "legacy-product-name hits lowercase with space" "src/legacy-name.txt" 3 "legacy-product-name" "$OUT1"
expect_finding "legacy-product-name hits Chinese name" "src/legacy-name.txt" 4 "legacy-product-name" "$OUT1"

expect_no_finding "noreply and example.com addresses are allowed" "$OUT1" "src/safe.txt:1:email"
expect_no_finding "loopback and documentation IPs are allowed" "$OUT1" "src/safe.txt:2:private-ipv4"
expect_no_finding "testuser path is allowed" "$OUT1" "src/safe.txt:3:local-user-path"
if grep -F -q "src/safe.txt" "$OUT1"; then fail "safe file produced a finding"; else pass "safe file produced no findings"; fi
if grep -F -q "src/empty.txt" "$OUT1"; then fail "empty file produced a finding"; else pass "empty file produced no findings"; fi
expect_no_finding "allowlisted path is dropped for hex64" "$OUT1" "ProtocolAndSecurityTests.swift"
expect_finding "same hex64 on another path still hits" "src/hex-escaping-allow.swift" 1 "hex64" "$OUT1"
expect_no_finding "binary file content is not scanned" "$OUT1" "$FAKE_BIN_NAME"
if grep -F -q "leak-scan: scanned 12 text file(s), skipped 1 binary file(s)" "$OUT1"; then
    pass "summary counts 12 text files and 1 skipped binary file"
else
    fail "summary missing expected counts: $(grep '^leak-scan:' "$OUT1" || true)"
fi
check_no_leak_in_output "case1" "$OUT1"

# ---------------------------------------------------------------------------
# Fixture 2: clean tree passes with exit 0 and no finding lines.
# ---------------------------------------------------------------------------
CASE2="$TMP_ROOT/case2"
mkdir -p "$CASE2/docs"
printf 'mail %s\nip %s %s %s\npath %s\n' "$SAFE_NOREPLY" "$SAFE_LOOPBACK" "$SAFE_DOC1" "$SAFE_DOC2" "$SAFE_PATH" > "$CASE2/docs/readme.md"
printf 'mail %s\nip %s\n' "$SAFE_EXAMPLE" "$SAFE_DOC3" > "$CASE2/docs/guide.md"
OUT2="$TMP_ROOT/out2.txt"
rc=0
KOALA_LEAK_DENYLIST="$DENY1" bash "$SCAN" "$CASE2" > "$OUT2" 2> "$TMP_ROOT/err2.txt" || rc=$?
if [ "$rc" -eq 0 ]; then pass "clean tree exits 0"; else fail "clean tree expected exit 0, got $rc"; fi
if grep -E -q '^[^:]+:[0-9]+:[a-z0-9-]+$|:[a-z0-9-]+$' "$OUT2"; then
    fail "clean tree printed a finding"
else
    pass "clean tree printed no findings"
fi
if grep -F -q "leak-scan: scanned 2 text file(s), skipped 0 binary file(s), 0 finding(s)" "$OUT2"; then
    pass "clean tree summary counts 2 text files"
else
    fail "clean tree summary unexpected: $(grep '^leak-scan:' "$OUT2" || true)"
fi

# ---------------------------------------------------------------------------
# Missing, empty and malformed denylists.
# ---------------------------------------------------------------------------
MISSING="$TMP_ROOT/no-such-denylist.txt"
OUT3="$TMP_ROOT/out3.txt"
rc=0
KOALA_LEAK_DENYLIST="$MISSING" bash "$SCAN" "$CASE2" > "$OUT3" 2> "$TMP_ROOT/err3.txt" || rc=$?
if [ "$rc" -ne 0 ]; then pass "missing denylist exits non-zero ($rc) without allow flag"; else fail "missing denylist unexpectedly succeeded"; fi
if grep -F -q "warning" "$TMP_ROOT/err3.txt"; then pass "missing denylist prints a warning"; else fail "missing denylist printed no warning"; fi

rc=0
KOALA_LEAK_DENYLIST="$MISSING" bash "$SCAN" --allow-missing-denylist "$CASE2" > "$OUT3" 2> "$TMP_ROOT/err3.txt" || rc=$?
if [ "$rc" -eq 0 ]; then pass "--allow-missing-denylist lets a clean tree pass"; else fail "--allow-missing-denylist expected 0, got $rc"; fi
if grep -F -q "warning" "$TMP_ROOT/err3.txt"; then pass "--allow-missing-denylist still warns"; else fail "--allow-missing-denylist printed no warning"; fi

EMPTY="$TMP_ROOT/empty-denylist.txt"
printf '# only a comment\n\n' > "$EMPTY"
rc=0
KOALA_LEAK_DENYLIST="$EMPTY" bash "$SCAN" "$CASE2" > "$OUT3" 2> "$TMP_ROOT/err3.txt" || rc=$?
if [ "$rc" -ne 0 ]; then pass "denylist with no entries exits non-zero ($rc)"; else fail "empty denylist unexpectedly succeeded"; fi

BAD="$TMP_ROOT/bad-denylist.txt"
printf 're:[unclosed\n' > "$BAD"
rc=0
KOALA_LEAK_DENYLIST="$BAD" bash "$SCAN" "$CASE2" > "$OUT3" 2> "$TMP_ROOT/err3.txt" || rc=$?
if [ "$rc" -ne 0 ]; then pass "malformed regex in denylist exits non-zero ($rc)"; else fail "malformed denylist unexpectedly succeeded"; fi

# Default denylist path: point HOME at an empty directory so the default
# ~/.config/koala/leak-denylist.txt does not exist; must fail without flag.
FAKE_HOME="$TMP_ROOT/fakehome"
mkdir -p "$FAKE_HOME"
rc=0
env -u KOALA_LEAK_DENYLIST HOME="$FAKE_HOME" bash "$SCAN" "$CASE2" > "$OUT3" 2> "$TMP_ROOT/err3.txt" || rc=$?
if [ "$rc" -ne 0 ]; then pass "default denylist missing under HOME exits non-zero ($rc)"; else fail "default missing denylist unexpectedly succeeded"; fi

# The denylist file content must never be printed, even on a finding.
OUT4="$TMP_ROOT/out4.txt"
rc=0
KOALA_LEAK_DENYLIST="$DENY1" bash "$SCAN" "$CASE1" > "$OUT4" 2>&1 || rc=$?
if grep -F -q -e "$FAKE_DENY_FIXED" -e "fake-[0-9]" "$OUT4"; then
    fail "denylist pattern text appeared in output"
else
    pass "denylist pattern text does not appear in output"
fi

# Usage errors.
rc=0
bash "$SCAN" > "$TMP_ROOT/out5.txt" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then pass "no directory argument exits non-zero"; else fail "no directory argument unexpectedly succeeded"; fi
rc=0
bash "$SCAN" "$TMP_ROOT/does-not-exist" > "$TMP_ROOT/out5.txt" 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then pass "missing directory exits non-zero"; else fail "missing directory unexpectedly succeeded"; fi

# ---------------------------------------------------------------------------
# Repository allowlist and this script itself: scanning the scripts directory
# and the real allowlist target must produce no findings with a dummy denylist.
# ---------------------------------------------------------------------------
DENYD="$TMP_ROOT/dummy-denylist.txt"
DUMMY_MARK="zzzz-no-such-""string-anywhere-9999"
printf '%s\n' "$DUMMY_MARK" > "$DENYD"
rc=0
KOALA_LEAK_DENYLIST="$DENYD" bash "$SCAN" "$SCRIPT_DIR" > "$TMP_ROOT/out6.txt" 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "scripts directory scans clean"; else fail "scripts directory has findings: $(cat "$TMP_ROOT/out6.txt")"; fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
    exit 1
fi
exit 0
