#!/usr/bin/env bash
# Scan a directory for leaked personal or secret material.
#
# Usage: scripts/leak-scan.sh [--allow-missing-denylist] <directory>
#
# Every text file under <directory> is checked against the generic rules
# below and against the private denylist. A match prints exactly one line:
#
#     <file>:<line>:<rule-name>
#
# and never the matching text itself, so the report can be shared as-is.
# File paths are relative to <directory>.
#
# Exit status:
#   0  scan completed and nothing matched
#   1  at least one finding
#   2  usage error, unreadable input, missing or malformed denylist or
#      allowlist
#
# Private denylist: the file named by $KOALA_LEAK_DENYLIST, defaulting to
# ~/.config/koala/leak-denylist.txt. It stays outside the repository.
# One entry per line, matched case-insensitively:
#   plain text     matched as a fixed string
#   re:<regex>     matched as an extended regular expression
#   # comment      ignored; blank lines are ignored
# If the file is missing or has no entries, the scan warns and exits with 2
# unless --allow-missing-denylist is given, because a scan without the private
# rules (names, bundle prefixes, team IDs, relay domains) is incomplete.
# The file's contents are never printed. Rule names for these entries are
# private-fixed-<n> and private-regex-<n>, where n is the entry's line number.
#
# Allowlist: scripts/leak-scan.allow next to this script. Each line is
#   <rule-name> <path-pattern> [reason]
# rule-name is a rule name, or * for any rule; path-pattern is relative to
# <directory> and uses the shell globs * (also matches '/') and ?; reason is
# recommend explaining why the match is safe. A finding is dropped only when
# both rule and path match. Do not put spaces in the path pattern.
#
# Binary files (containing a NUL byte, such as images) are skipped and their
# count is reported at the end. Symbolic links are not followed.
#
# This script must never contain a real personal value.

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ALLOW_FILE="$SCRIPT_DIR/leak-scan.allow"
DENYLIST="${KOALA_LEAK_DENYLIST:-$HOME/.config/koala/leak-denylist.txt}"
ALLOW_MISSING_DENYLIST=0
TARGET=""

usage() {
    echo "usage: leak-scan.sh [--allow-missing-denylist] <directory>"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --allow-missing-denylist)
            ALLOW_MISSING_DENYLIST=1
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            echo "leak-scan: unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
        *)
            if [ -n "$TARGET" ]; then
                echo "leak-scan: only one directory may be given" >&2
                exit 2
            fi
            TARGET="$1"
            ;;
    esac
    shift
done
if [ $# -gt 1 ]; then
    echo "leak-scan: too many arguments" >&2
    exit 2
fi
if [ -z "$TARGET" ] && [ $# -eq 1 ]; then
    TARGET="$1"
fi
if [ -z "$TARGET" ]; then
    usage >&2
    exit 2
fi
if [ ! -d "$TARGET" ]; then
    echo "leak-scan: not a directory: $TARGET" >&2
    exit 2
fi
TARGET=$(CDPATH='' cd -- "$TARGET" && pwd -P)

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/leak-scan.XXXXXX")
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT
TAB=$(printf '\t')

# ---------------------------------------------------------------------------
# Load the private denylist.
# ---------------------------------------------------------------------------
DENYLIST_OK=1
N_FIXED=0
N_REGEX=0
FIXED_PATTERNS="$TMP_DIR/denylist.fixed"
REGEX_PATTERNS="$TMP_DIR/denylist.regex"
: > "$FIXED_PATTERNS"
: > "$REGEX_PATTERNS"

if [ ! -f "$DENYLIST" ] || [ ! -r "$DENYLIST" ]; then
    echo "leak-scan: warning: private denylist not found or not readable: $DENYLIST" >&2
    echo "leak-scan: warning: private rules (names, bundle prefixes, team IDs, relay domains) are not loaded" >&2
    DENYLIST_OK=0
fi

if [ "$DENYLIST_OK" -eq 1 ]; then
    line_no=0
    while IFS= read -r raw || [ -n "$raw" ]; do
        line_no=$((line_no + 1))
        line=$(printf '%s' "$raw" | sed 's/\r$//; s/^[[:space:]]*//; s/[[:space:]]*$//')
        case "$line" in
            ''|'#'*) continue ;;
            re:*)
                expr=${line#re:}
                if [ -z "$expr" ]; then
                    echo "leak-scan: denylist line $line_no: empty regex after re:" >&2
                    exit 2
                fi
                rc=0
                LC_ALL=C grep -E -e "$expr" /dev/null >/dev/null 2>&1 || rc=$?
                if [ "$rc" -ge 2 ]; then
                    echo "leak-scan: denylist line $line_no: invalid regular expression" >&2
                    exit 2
                fi
                printf '%s\t%s\n' "$line_no" "$expr" >> "$REGEX_PATTERNS"
                N_REGEX=$((N_REGEX + 1))
                ;;
            *)
                printf '%s\t%s\n' "$line_no" "$line" >> "$FIXED_PATTERNS"
                N_FIXED=$((N_FIXED + 1))
                ;;
        esac
    done < "$DENYLIST"
    if [ "$N_FIXED" -eq 0 ] && [ "$N_REGEX" -eq 0 ]; then
        echo "leak-scan: warning: private denylist has no entries: $DENYLIST" >&2
        DENYLIST_OK=0
    fi
fi

if [ "$DENYLIST_OK" -eq 0 ] && [ "$ALLOW_MISSING_DENYLIST" -ne 1 ]; then
    echo "leak-scan: refusing to scan without private rules; pass --allow-missing-denylist to run the generic rules only" >&2
    exit 2
fi

# ---------------------------------------------------------------------------
# Load the allowlist.
# ---------------------------------------------------------------------------
allow_names=()
allow_paths=()
if [ -f "$ALLOW_FILE" ]; then
    line_no=0
    while IFS= read -r raw || [ -n "$raw" ]; do
        line_no=$((line_no + 1))
        line=$(printf '%s' "$raw" | sed 's/\r$//; s/^[[:space:]]*//; s/[[:space:]]*$//')
        case "$line" in
            ''|'#'*) continue ;;
        esac
        # Word splitting is intended: rule name, path pattern, then free text.
        # shellcheck disable=SC2086
        set -- $line
        if [ $# -lt 2 ]; then
            echo "leak-scan: allowlist line $line_no: expected: <rule-name> <path-pattern> [reason]" >&2
            exit 2
        fi
        allow_names+=("$1")
        allow_paths+=("$2")
    done < "$ALLOW_FILE"
fi
N_ALLOW=${#allow_names[@]}

is_allowed() {
    rel_path="$1"
    rule_name="$2"
    i=0
    while [ "$i" -lt "$N_ALLOW" ]; do
        rn=${allow_names[$i]}
        rp=${allow_paths[$i]}
        rule_match=0
        case "$rn" in
            '*'|'-') rule_match=1 ;;
            *) if [ "$rn" = "$rule_name" ]; then rule_match=1; fi ;;
        esac
        if [ "$rule_match" -eq 1 ]; then
            # Unquoted $rp is a pattern for case, not a literal string.
            # shellcheck disable=SC2254
            case "$rel_path" in
                $rp) return 0 ;;
            esac
        fi
        i=$((i + 1))
    done
    return 1
}

# ---------------------------------------------------------------------------
# Collect files: copy each text file to a flat numeric name so the scanners
# never have to deal with spaces, quotes or non-ASCII bytes in paths.
# ---------------------------------------------------------------------------
FILES_DIR="$TMP_DIR/files"
mkdir -p "$FILES_DIR"
MAP_FILE="$TMP_DIR/map"
: > "$MAP_FILE"
RAW_LIST="$TMP_DIR/list.raw"
if ! (cd "$TARGET" && find . -type f -print) > "$RAW_LIST" 2> "$TMP_DIR/find.err"; then
    echo "leak-scan: failed to list files under $TARGET" >&2
    cat "$TMP_DIR/find.err" >&2
    exit 2
fi
LC_ALL=C sed 's|^\./||' "$RAW_LIST" | LC_ALL=C sort > "$TMP_DIR/list"

copies=()
N_TEXT=0
N_BINARY=0
N_SYMLINK=0
while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    full="$TARGET/$rel"
    if [ -L "$full" ]; then
        N_SYMLINK=$((N_SYMLINK + 1))
        continue
    fi
    [ -f "$full" ] || continue
    rc=0
    if [ -s "$full" ]; then
        # grep -I treats a file with a NUL byte as binary and reports no
        # match (exit 1); a readable text file matches '^' (exit 0);
        # an unreadable file or other error gives exit 2.
        LC_ALL=C grep -qI -e '^' "$full" >/dev/null 2>&1 || rc=$?
    fi
    if [ "$rc" -eq 1 ]; then
        N_BINARY=$((N_BINARY + 1))
        continue
    elif [ "$rc" -ne 0 ]; then
        echo "leak-scan: cannot read file: $rel" >&2
        exit 2
    fi
    N_TEXT=$((N_TEXT + 1))
    copy="$FILES_DIR/$N_TEXT"
    cp "$full" "$copy"
    printf '%s\t%s\n' "$N_TEXT" "$rel" >> "$MAP_FILE"
    copies+=("$copy")
done < "$TMP_DIR/list"

FINDINGS="$TMP_DIR/findings"
: > "$FINDINGS"

add_finding() {
    printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$FINDINGS"
}

# Map a copy index back to the relative path.
rel_of() {
    idx="$1"
    rel=""
    while IFS="$TAB" read -r k v; do
        if [ "$k" = "$idx" ]; then
            rel="$v"
            break
        fi
    done < "$MAP_FILE"
    printf '%s' "$rel"
}

# Generic rule driven by grep -E over all text copies. Output lines look like
# "<copy-index>:<line-number>:<matched-text>"; the matched text is dropped.
#   $1 rule name, $2 extended regex, $3 "i" for case-insensitive (optional)
scan_grep() {
    rule="$1"
    pat="$2"
    ci="${3:-}"
    rc=0
    if [ "$ci" = "i" ]; then
        LC_ALL=C grep -H -n -o -E -i -e "$pat" "${copies[@]}" > "$TMP_DIR/grep.out" 2> "$TMP_DIR/grep.err" || rc=$?
    else
        LC_ALL=C grep -H -n -o -E -e "$pat" "${copies[@]}" > "$TMP_DIR/grep.out" 2> "$TMP_DIR/grep.err" || rc=$?
    fi
    if [ "$rc" -ge 2 ]; then
        echo "leak-scan: internal error running rule $rule" >&2
        cat "$TMP_DIR/grep.err" >&2
        exit 2
    fi
    if [ "$rc" -eq 0 ]; then
        while IFS= read -r out; do
            idx=${out%%:*}
            idx=${idx##*/}
            rest=${out#*:}
            ln=${rest%%:*}
            add_finding "$(rel_of "$idx")" "$ln" "$rule"
        done < "$TMP_DIR/grep.out"
    fi
}

# Same, but fixed strings (grep -F).
scan_grep_fixed() {
    rule="$1"
    pat="$2"
    rc=0
    LC_ALL=C grep -H -n -o -F -i -e "$pat" "${copies[@]}" > "$TMP_DIR/grep.out" 2> "$TMP_DIR/grep.err" || rc=$?
    if [ "$rc" -ge 2 ]; then
        echo "leak-scan: internal error running rule $rule" >&2
        cat "$TMP_DIR/grep.err" >&2
        exit 2
    fi
    if [ "$rc" -eq 0 ]; then
        while IFS= read -r out; do
            idx=${out%%:*}
            idx=${idx##*/}
            rest=${out#*:}
            ln=${rest%%:*}
            add_finding "$(rel_of "$idx")" "$ln" "$rule"
        done < "$TMP_DIR/grep.out"
    fi
}

if [ "${#copies[@]}" -gt 0 ]; then
    # --- email addresses, with placeholders allowed -------------------------
    rc=0
    LC_ALL=C grep -H -n -o -E -i -e '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}' "${copies[@]}" > "$TMP_DIR/grep.out" 2> "$TMP_DIR/grep.err" || rc=$?
    if [ "$rc" -ge 2 ]; then
        echo "leak-scan: internal error running rule email" >&2
        cat "$TMP_DIR/grep.err" >&2
        exit 2
    fi
    if [ "$rc" -eq 0 ]; then
        while IFS= read -r out; do
            idx=${out%%:*}
            idx=${idx##*/}
            rest=${out#*:}
            ln=${rest%%:*}
            matched=${rest#*:}
            low=$(printf '%s' "$matched" | tr 'A-Z' 'a-z')
            # noreply@ addresses and the reserved example domains are fine.
            case "$low" in
                noreply@*) continue ;;
            esac
            dom="@${low#*@}"
            case "$dom" in
                @example.com|@example.net|@example.org|@*.example.com|@*.example.net|@*.example.org) continue ;;
            esac
            add_finding "$(rel_of "$idx")" "$ln" "email"
        done < "$TMP_DIR/grep.out"
    fi

    # --- IPv4 private ranges, with reserved documentation ranges allowed ----
    # Done in awk to check word boundaries and octet ranges exactly. Loopback
    # 127.0.0.1 and the documentation ranges 192.0.2.0/24, 198.51.100.0/24 and
    # 203.0.113.0/24 are not private ranges, so they never match. RFC1918
    # only: 10/8, 172.16/12 and 192.168/16.
    LC_ALL=C awk -v mapfile="$MAP_FILE" '
        BEGIN {
            FS = "\t"
            while ((getline line < mapfile) > 0) {
                split(line, a, "\t")
                rel[a[1]] = a[2]
            }
        }
        {
            f = FILENAME
            sub(/^.*\//, "", f)
            line = $0
            base = 0
            while (match(substr(line, base + 1), /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/)) {
                abs = base + RSTART
                len = RLENGTH
                m = substr(line, abs, len)
                pre = (abs > 1) ? substr(line, abs - 1, 1) : ""
                post = substr(line, abs + len, 1)
                ok = 1
                if (pre ~ /[0-9.]/ || post ~ /[0-9.]/) ok = 0
                if (ok) {
                    n = split(m, o, ".")
                    if (n != 4) {
                        ok = 0
                    } else {
                        for (i = 1; i <= 4; i++) {
                            if (o[i] + 0 > 255) ok = 0
                        }
                    }
                }
                if (ok) {
                    a1 = o[1] + 0
                    a2 = o[2] + 0
                    if (a1 == 10 || (a1 == 172 && a2 >= 16 && a2 <= 31) || (a1 == 192 && a2 == 168)) {
                        printf "%s\t%d\tprivate-ipv4\n", rel[f], FNR
                    }
                }
                base = abs + len - 1
                if (base < 0) break
            }
        }
    ' "${copies[@]}" >> "$FINDINGS"

    # --- UUID format: simulator UDIDs and newer device UDIDs ---------------
    scan_grep "apple-uuid" '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'

    # --- legacy 40-character device UDIDs / SHA-1 style hex ----------------
    scan_grep "hex40" '(^|[^0-9A-Fa-f])[0-9A-Fa-f]{40}([^0-9A-Fa-f]|$)'

    # --- long hex strings (keys, pairing secrets, test vectors) ------------
    scan_grep "hex64" '[0-9A-Fa-f]{64,}'

    # --- common token formats ----------------------------------------------
    scan_grep "token-sk" '(^|[^A-Za-z0-9_-])sk-[A-Za-z0-9_-]{20,}'
    scan_grep "token-github" 'gh[pousr]_[A-Za-z0-9]{20,}'
    scan_grep "token-github-pat" 'github_pat_[A-Za-z0-9_]{20,}'
    scan_grep "token-aws" '(AKIA|ASIA)[0-9A-Z]{16}'
    scan_grep "token-private-key" '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----'
    scan_grep "token-slack" 'xox[baprs]-[A-Za-z0-9-]{10,}'
    scan_grep "token-google" 'AIza[0-9A-Za-z_-]{30,}'
    scan_grep "token-gitlab" 'glpat-[A-Za-z0-9_-]{16,}'

    # --- local user home paths, except the fictional "testuser" ------------
    # The prefix is assembled from two pieces so this file does not itself
    # contain the path pattern it looks for.
    USER_HOME_PREFIX='/Use''rs/'
    rc=0
    LC_ALL=C grep -H -n -o -E -e "${USER_HOME_PREFIX}[^/[:space:]\"'<>]+/" "${copies[@]}" > "$TMP_DIR/grep.out" 2> "$TMP_DIR/grep.err" || rc=$?
    if [ "$rc" -ge 2 ]; then
        echo "leak-scan: internal error running rule local-user-path" >&2
        cat "$TMP_DIR/grep.err" >&2
        exit 2
    fi
    if [ "$rc" -eq 0 ]; then
        while IFS= read -r out; do
            idx=${out%%:*}
            idx=${idx##*/}
            rest=${out#*:}
            ln=${rest%%:*}
            matched=${rest#*:}
            uname=${matched#"$USER_HOME_PREFIX"}
            uname=${uname%/}
            if [ "$uname" = "testuser" ]; then
                continue
            fi
            add_finding "$(rel_of "$idx")" "$ln" "local-user-path"
        done < "$TMP_DIR/grep.out"
    fi

    # --- legacy product name: pocket[-_ ]?screen or the old Chinese name --
    # Both patterns are assembled from pieces so this script does not match
    # itself when the scripts directory is scanned.
    LEGACY_NAME_PREFIX='pock''et'
    LEGACY_NAME_PATTERN="${LEGACY_NAME_PREFIX}[-_ ]?screen"
    LEGACY_NAME_ZH=$(printf '\351\232\217\350\272\253\345\261\217')
    scan_grep "legacy-product-name" "$LEGACY_NAME_PATTERN" i
    scan_grep "legacy-product-name" "$LEGACY_NAME_ZH"

    # --- private denylist entries ------------------------------------------
    if [ "$N_FIXED" -gt 0 ]; then
        while IFS="$TAB" read -r src_line pat; do
            scan_grep_fixed "private-fixed-$src_line" "$pat"
        done < "$FIXED_PATTERNS"
    fi
    if [ "$N_REGEX" -gt 0 ]; then
        while IFS="$TAB" read -r src_line pat; do
            scan_grep "private-regex-$src_line" "$pat" i
        done < "$REGEX_PATTERNS"
    fi
fi

# ---------------------------------------------------------------------------
# Report: deduplicate, apply the allowlist, print file:line:rule only.
# ---------------------------------------------------------------------------
N_FINDINGS=0
if [ -s "$FINDINGS" ]; then
    LC_ALL=C sort -u -t "$TAB" -k1,1 -k2,2n -k3,3 "$FINDINGS" -o "$FINDINGS"
    while IFS="$TAB" read -r rel ln rule; do
        if is_allowed "$rel" "$rule"; then
            continue
        fi
        printf '%s:%s:%s\n' "$rel" "$ln" "$rule"
        N_FINDINGS=$((N_FINDINGS + 1))
    done < "$FINDINGS"
fi

summary="leak-scan: scanned $N_TEXT text file(s), skipped $N_BINARY binary file(s), $N_FINDINGS finding(s)"
if [ "$N_SYMLINK" -gt 0 ]; then
    summary="$summary, ignored $N_SYMLINK symbolic link(s)"
fi
if [ "$DENYLIST_OK" -eq 0 ]; then
    summary="$summary [generic rules only: private denylist not loaded]"
fi
echo "$summary"

if [ "$N_FINDINGS" -gt 0 ]; then
    exit 1
fi
exit 0
