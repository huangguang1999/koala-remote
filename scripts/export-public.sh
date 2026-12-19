#!/usr/bin/env bash
# Export a clean public snapshot of this repository from a git commit.
#
# Usage: scripts/export-public.sh [--allow-missing-denylist] <output-dir> [<commit>]
#
# The snapshot is produced with `git archive` from <commit> (default HEAD),
# so the working tree and the index are never touched. Files matching
# scripts/public-export.exclude are removed from the snapshot. The script
# then runs scripts/leak-scan.sh on the output directory. No git repository
# is created in the output, nothing is committed or pushed.
#
# <output-dir> must not exist yet or must be an empty directory. It is kept
# as-is when the scan fails, so the findings can be inspected.
#
# The private denylist for leak-scan.sh must exist, unless
# --allow-missing-denylist is given (generic rules only; incomplete scan).
# Options are forwarded unchanged to leak-scan.sh.
#
# Exit status: 0 snapshot exported and scan passed; 1 scan found leaks;
# 2 usage or export error; other non-zero from git, tar or leak-scan.sh.

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
EXCLUDE_FILE="$SCRIPT_DIR/public-export.exclude"
SCAN_SCRIPT="$SCRIPT_DIR/leak-scan.sh"

usage() {
    echo "usage: export-public.sh [--allow-missing-denylist] <output-dir> [<commit>]"
}

SCAN_ARGS=()
POSITIONAL=()
while [ $# -gt 0 ]; do
    case "$1" in
        --allow-missing-denylist)
            SCAN_ARGS+=("$1")
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            while [ $# -gt 0 ]; do
                POSITIONAL+=("$1")
                shift
            done
            break
            ;;
        -*)
            echo "export-public: unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
        *)
            POSITIONAL+=("$1")
            ;;
    esac
    shift
done

if [ "${#POSITIONAL[@]}" -lt 1 ] || [ "${#POSITIONAL[@]}" -gt 2 ]; then
    usage >&2
    exit 2
fi
OUT_ARG=${POSITIONAL[0]}
COMMIT=${POSITIONAL[1]:-HEAD}

if [ -z "$OUT_ARG" ]; then
    echo "export-public: output directory must not be empty" >&2
    exit 2
fi
case "$COMMIT" in
    -*)
        echo "export-public: invalid commit: $COMMIT" >&2
        exit 2
        ;;
esac

if [ ! -f "$EXCLUDE_FILE" ]; then
    echo "export-public: exclude list not found: $EXCLUDE_FILE" >&2
    exit 2
fi
if [ ! -x "$SCAN_SCRIPT" ] && [ ! -f "$SCAN_SCRIPT" ]; then
    echo "export-public: scan script not found: $SCAN_SCRIPT" >&2
    exit 2
fi

REPO_ROOT=$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null) || {
    echo "export-public: script is not inside a git repository: $SCRIPT_DIR" >&2
    exit 2
}

if ! git -C "$REPO_ROOT" rev-parse --verify --quiet "${COMMIT}^{commit}" >/dev/null; then
    echo "export-public: not a commit in $REPO_ROOT: $COMMIT" >&2
    exit 2
fi
COMMIT_SHA=$(git -C "$REPO_ROOT" rev-parse --verify "${COMMIT}^{commit}")

# --- output directory must not exist or be empty ----------------------------
if [ -e "$OUT_ARG" ] && [ ! -d "$OUT_ARG" ]; then
    echo "export-public: output path exists and is not a directory: $OUT_ARG" >&2
    exit 2
fi
if [ -L "$OUT_ARG" ]; then
    echo "export-public: output path must not be a symbolic link: $OUT_ARG" >&2
    exit 2
fi
if [ -d "$OUT_ARG" ]; then
    if [ -n "$(ls -A -- "$OUT_ARG")" ]; then
        echo "export-public: output directory exists and is not empty: $OUT_ARG" >&2
        exit 2
    fi
else
    mkdir -p -- "$OUT_ARG" || {
        echo "export-public: cannot create output directory: $OUT_ARG" >&2
        exit 2
    }
fi
OUT_DIR=$(CDPATH='' cd -- "$OUT_ARG" && pwd -P)

# --- export the commit with git archive --------------------------------------
echo "export-public: exporting $COMMIT_SHA to $OUT_DIR"
if ! git -C "$REPO_ROOT" archive --format=tar "$COMMIT_SHA" | tar -x -C "$OUT_DIR"; then
    echo "export-public: git archive failed" >&2
    exit 2
fi

# --- remove excluded paths ---------------------------------------------------
pattern_has_glob() {
    case "$1" in
        *'*'*|*'?'*|*'['*) return 0 ;;
        *) return 1 ;;
    esac
}

# List the exported tree once, outside the output directory, so the snapshot
# never contains a temporary file and directories are only listed before
# anything is removed.
LIST_FILE=$(mktemp "${TMPDIR:-/tmp}/export-list.XXXXXX")
trap 'rm -f "$LIST_FILE"' EXIT
(cd "$OUT_DIR" && find . -print) | LC_ALL=C sed 's|^\./||' | LC_ALL=C sort > "$LIST_FILE"

N_EXCLUDED_FILES=0
line_no=0
while IFS= read -r raw || [ -n "$raw" ]; do
    line_no=$((line_no + 1))
    pat=$(printf '%s' "$raw" | sed 's/\r$//; s/^[[:space:]]*//; s/[[:space:]]*$//')
    case "$pat" in
        ''|'#'*) continue ;;
    esac
    # Normalise: drop leading "./" and trailing "/".
    pat=${pat#./}
    while [ "${pat%/}" != "$pat" ]; do pat=${pat%/}; done
    if [ -z "$pat" ]; then
        echo "export-public: exclude line $line_no: empty pattern" >&2
        exit 2
    fi
    if pattern_has_glob "$pat"; then
        matched_any=0
        # Match the path itself, anything under it, and for patterns without
        # a slash the base name of any file or directory.
        while IFS= read -r rel; do
            [ -n "$rel" ] || continue
            [ -e "$OUT_DIR/$rel" ] || [ -L "$OUT_DIR/$rel" ] || continue
            hit=0
            # shellcheck disable=SC2254
            case "$rel" in
                $pat) hit=1 ;;
                $pat/*) hit=1 ;;
            esac
            if [ "$hit" -eq 0 ]; then
                case "$pat" in
                    */*) ;;
                    *)
                        base=${rel##*/}
                        # shellcheck disable=SC2254
                        case "$base" in
                            $pat) hit=1 ;;
                        esac
                        ;;
                esac
            fi
            if [ "$hit" -eq 1 ]; then
                if [ -d "$OUT_DIR/$rel" ] && [ ! -L "$OUT_DIR/$rel" ]; then
                    count=$(find "$OUT_DIR/$rel" -type f | wc -l | tr -d ' ')
                    N_EXCLUDED_FILES=$((N_EXCLUDED_FILES + count))
                    echo "export-public: excluded directory $rel ($count file(s))"
                else
                    N_EXCLUDED_FILES=$((N_EXCLUDED_FILES + 1))
                    echo "export-public: excluded $rel"
                fi
                rm -rf -- "${OUT_DIR:?}/$rel"
                matched_any=1
            fi
        done < "$LIST_FILE"
        if [ "$matched_any" -eq 0 ]; then
            echo "export-public: exclude pattern matched nothing: $pat"
        fi
    else
        target="$OUT_DIR/$pat"
        if [ -d "$target" ] && [ ! -L "$target" ]; then
            count=$(find "$target" -type f | wc -l | tr -d ' ')
            N_EXCLUDED_FILES=$((N_EXCLUDED_FILES + count))
            echo "export-public: excluded directory $pat ($count file(s))"
            rm -rf -- "${OUT_DIR:?}/$pat"
        elif [ -e "$target" ] || [ -L "$target" ]; then
            N_EXCLUDED_FILES=$((N_EXCLUDED_FILES + 1))
            echo "export-public: excluded $pat"
            rm -f -- "${OUT_DIR:?}/$pat"
        else
            echo "export-public: exclude path not present: $pat"
        fi
    fi
done < "$EXCLUDE_FILE"

echo "export-public: excluded $N_EXCLUDED_FILES file(s) in total"

# --- scan the snapshot -------------------------------------------------------
echo "export-public: running leak scan on $OUT_DIR"
scan_rc=0
bash "$SCAN_SCRIPT" ${SCAN_ARGS[@]+"${SCAN_ARGS[@]}"} "$OUT_DIR" || scan_rc=$?
if [ "$scan_rc" -ne 0 ]; then
    if [ "$scan_rc" -eq 1 ]; then
        echo "export-public: leak scan found findings; output kept for inspection: $OUT_DIR" >&2
    else
        echo "export-public: leak scan did not complete (exit $scan_rc); output kept for inspection: $OUT_DIR" >&2
    fi
    exit "$scan_rc"
fi

echo "export-public: snapshot exported and scan passed: $OUT_DIR"
exit 0
