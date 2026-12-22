#!/usr/bin/env bash
# Build the deployable Koala website.
#
# Usage: website/build.sh [--draft] <output-dir>
#
# Copies the static site in website/ into <output-dir> (which must not exist
# or must be empty) and fills in the values that are kept out of the
# repository. Every value comes from an environment variable:
#
#   KOALA_GITHUB_REPO     owner/repo of the public repository. Replaces the
#                         <owner>/<repo> placeholder in every GitHub link.
#                         Required unless --draft is given.
#   KOALA_APP_STORE_URL   https://apps.apple.com/... address of the iPhone
#                         app. When set, the "coming soon" labels become
#                         App Store links; when unset they stay.
#   KOALA_ICP_TEXT        The ICP filing number shown in the footer and
#                         linked to https://beian.miit.gov.cn/. When unset
#                         the footer line is left out.
#
# --draft keeps the <owner>/<repo> placeholders and the screenshot
# placeholders, for looking at the layout before the values and the
# screenshots exist. Without --draft, a screenshot section that still holds
# placeholders is left out of the output.
#
# The script prints only whether each value was set, never the value itself.
#
# Markers in the HTML (each on a line of its own):
#   <!-- koala:app-store:soon -->        start of the "coming soon" label
#   <!-- koala:app-store:link            start of the commented-out link,
#   koala:app-store:end -->              which holds {{KOALA_APP_STORE_URL}}
#   <!-- koala:icp:start ... koala:icp:end -->   footer line, {{KOALA_ICP_TEXT}}
#   <!-- koala:screenshots:start --> ... <!-- koala:screenshots:end -->

set -euo pipefail

usage() {
    echo "usage: website/build.sh [--draft] <output-dir>"
}

DRAFT=0
OUT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --draft) DRAFT=1 ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "build.sh: unknown option: $1" >&2; usage >&2; exit 2 ;;
        *)
            if [ -n "$OUT" ]; then
                echo "build.sh: only one output directory may be given" >&2
                exit 2
            fi
            OUT="$1"
            ;;
    esac
    shift
done
if [ -z "$OUT" ]; then
    usage >&2
    exit 2
fi

SITE_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)

# --- Check the values before touching the output directory -----------------

REPO="${KOALA_GITHUB_REPO:-}"
APP_STORE_URL="${KOALA_APP_STORE_URL:-}"
ICP_TEXT="${KOALA_ICP_TEXT:-}"

if [ -n "$REPO" ]; then
    if ! printf '%s' "$REPO" | LC_ALL=C grep -Eq '^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$'; then
        echo "build.sh: KOALA_GITHUB_REPO must look like owner/repo" >&2
        exit 2
    fi
elif [ "$DRAFT" -eq 0 ]; then
    echo "build.sh: KOALA_GITHUB_REPO is not set; set it to owner/repo, or pass --draft to keep the placeholders" >&2
    exit 2
fi

if [ -n "$APP_STORE_URL" ]; then
    if ! printf '%s' "$APP_STORE_URL" | LC_ALL=C grep -Eq '^https://apps\.apple\.com/[A-Za-z0-9._~/%?=-]+$'; then
        echo "build.sh: KOALA_APP_STORE_URL must be an https://apps.apple.com/ address without spaces, quotes or &" >&2
        exit 2
    fi
fi

if [ -n "$ICP_TEXT" ]; then
    case "$ICP_TEXT" in
        *$'\n'*|*$'\r'*|*$'\t'*)
            echo "build.sh: KOALA_ICP_TEXT must be a single line" >&2
            exit 2
            ;;
    esac
    if [ "${#ICP_TEXT}" -gt 100 ]; then
        echo "build.sh: KOALA_ICP_TEXT is longer than 100 characters" >&2
        exit 2
    fi
fi

# --- Prepare the output directory ------------------------------------------

OUT_PARENT=$(dirname -- "$OUT")
if [ ! -d "$OUT_PARENT" ]; then
    echo "build.sh: the parent of the output directory does not exist" >&2
    exit 2
fi
OUT="$(CDPATH='' cd -- "$OUT_PARENT" && pwd -P)/$(basename -- "$OUT")"
case "$OUT/" in
    "$SITE_DIR"/*)
        echo "build.sh: the output directory must be outside website/" >&2
        exit 2
        ;;
esac
if [ -e "$OUT" ] || [ -L "$OUT" ]; then
    if [ ! -d "$OUT" ] || [ -L "$OUT" ]; then
        echo "build.sh: output path exists and is not a plain directory" >&2
        exit 2
    fi
    if [ -n "$(ls -A "$OUT")" ]; then
        echo "build.sh: output directory is not empty" >&2
        exit 2
    fi
else
    mkdir "$OUT"
fi

# The published site: pages and assets only, not this script, the README or
# the server configuration example.
cp -R "$SITE_DIR/." "$OUT/"
rm -rf "$OUT/build.sh" "$OUT/README.md" "$OUT/deploy"
find "$OUT" -name '.DS_Store' -type f -delete

STATS=$(mktemp "${TMPDIR:-/tmp}/koala-website-build.XXXXXX")
cleanup() { rm -f "$STATS"; }
trap cleanup EXIT

# --- Fill in the markers ----------------------------------------------------

# Values reach awk through the environment (ENVIRON), so awk does not
# interpret backslashes in them. Replacements use index() and substr(), so
# no character in a value has a special meaning.
read -r -d '' AWK_PROGRAM <<'AWK' || true
function replace_all(s, token, value,    out, i) {
    out = ""
    while ((i = index(s, token)) > 0) {
        out = out substr(s, 1, i - 1) value
        s = substr(s, i + length(token))
    }
    return out s
}
function html_escape(s,    out, i, c) {
    out = ""
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "&") c = "&amp;"
        else if (c == "<") c = "&lt;"
        else if (c == ">") c = "&gt;"
        else if (c == "\"") c = "&quot;"
        out = out c
    }
    return out
}
function emit(line) {
    if (repo != "") line = replace_all(line, "<owner>/<repo>", repo)
    print line
}
BEGIN {
    repo = ENVIRON["KB_REPO"]
    url = ENVIRON["KB_URL"]
    icp = html_escape(ENVIRON["KB_ICP"])
    draft = ENVIRON["KB_DRAFT"] + 0
    state = ""
    removed = 0
}
state == "" && /<!-- koala:app-store:soon -->/ { state = "soon"; next }
state == "" && /<!-- koala:icp:start/ { state = "icp"; next }
state == "" && /<!-- koala:screenshots:start -->/ { state = "shots"; buf = ""; placeholder = 0; next }
state == "soon" && /<!-- koala:app-store:link/ { state = "link"; next }
state == "link" && /koala:app-store:end -->/ { state = ""; next }
state == "icp" && /koala:icp:end -->/ { state = ""; next }
state == "shots" && /<!-- koala:screenshots:end -->/ {
    state = ""
    if (placeholder && !draft) {
        removed++
    } else {
        printf "%s", buf
    }
    next
}
state == "soon" { if (url == "") emit($0); next }
state == "link" { if (url != "") emit(replace_all($0, "{{KOALA_APP_STORE_URL}}", url)); next }
state == "icp" { if (icp != "") emit(replace_all($0, "{{KOALA_ICP_TEXT}}", icp)); next }
state == "shots" {
    if ($0 ~ /screenshot-placeholder/) placeholder = 1
    line = $0
    if (repo != "") line = replace_all(line, "<owner>/<repo>", repo)
    buf = buf line "\n"
    next
}
{ emit($0) }
END {
    if (state != "") {
        printf "unterminated marker block (%s)\n", state > "/dev/stderr"
        exit 3
    }
    printf "%d\n", removed >> statsfile
}
AWK

pages=0
while IFS= read -r -d '' page; do
    tmp="$page.tmp"
    rel=${page#"$OUT"/}
    if ! KB_REPO="$REPO" KB_URL="$APP_STORE_URL" KB_ICP="$ICP_TEXT" KB_DRAFT="$DRAFT" \
        awk -v statsfile="$STATS" "$AWK_PROGRAM" "$page" > "$tmp"; then
        echo "build.sh: could not process $rel" >&2
        rm -f "$tmp"
        exit 1
    fi
    mv "$tmp" "$page"
    pages=$((pages + 1))
done < <(find "$OUT" -type f -name '*.html' -print0)

removed=$(awk '{ n += $1 } END { print n + 0 }' "$STATS")

# --- Check the result -------------------------------------------------------

fail=0
if grep -R -l -F '{{KOALA_' "$OUT" >/dev/null 2>&1; then
    echo "build.sh: a {{KOALA_...}} token is left in the output:" >&2
    grep -R -l -F '{{KOALA_' "$OUT" | sed "s|^$OUT/|  |" >&2
    fail=1
fi
if grep -R -l -E 'koala:(app-store|icp|screenshots)' "$OUT" >/dev/null 2>&1; then
    echo "build.sh: a marker is left in the output:" >&2
    grep -R -l -E 'koala:(app-store|icp|screenshots)' "$OUT" | sed "s|^$OUT/|  |" >&2
    fail=1
fi
if [ "$DRAFT" -eq 0 ] && grep -R -l -F '<owner>/<repo>' "$OUT" >/dev/null 2>&1; then
    echo "build.sh: a <owner>/<repo> placeholder is left in the output:" >&2
    grep -R -l -F '<owner>/<repo>' "$OUT" | sed "s|^$OUT/|  |" >&2
    fail=1
fi
if [ "$fail" -ne 0 ]; then
    exit 1
fi

# --- Report what was done, without any value --------------------------------

echo "build.sh: wrote $pages pages to the output directory"
if [ -n "$REPO" ]; then
    echo "  GitHub links: filled from KOALA_GITHUB_REPO"
else
    echo "  GitHub links: <owner>/<repo> placeholders kept (--draft)"
fi
if [ -n "$APP_STORE_URL" ]; then
    echo "  App Store: links filled from KOALA_APP_STORE_URL"
else
    echo "  App Store: \"coming soon\" labels kept (KOALA_APP_STORE_URL not set)"
fi
if [ -n "$ICP_TEXT" ]; then
    echo "  ICP footer: shown (KOALA_ICP_TEXT set)"
else
    echo "  ICP footer: left out (KOALA_ICP_TEXT not set)"
fi
if [ "$DRAFT" -eq 1 ]; then
    echo "  Screenshots: placeholders kept (--draft)"
else
    echo "  Screenshots: $removed placeholder section(s) left out"
fi
