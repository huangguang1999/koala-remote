#!/usr/bin/env bash
# Build Koala.app for distribution outside the Mac App Store: a Developer ID
# signature with the hardened runtime, notarization, stapling, a DMG and a ZIP,
# SHA256SUMS and the release notes. The release steps are described in
# docs/code-standards.md (Releases). For a local build of the menu bar app use
# scripts/build-koala-mac-app.sh instead.
#
# Usage:
#   scripts/release-koala-mac-app.sh [--dry-run | --unsigned] [--build-number <n>]
#                                    [--app <Koala.app>] <output-dir>
#
# Modes:
#   (none)      Release. Needs the private settings below and a clean working
#               tree. Runs codesign, notarytool, stapler and spctl.
#   --unsigned  Builds and packages without signing or notarizing, so the build
#               and the packaging can be checked on any Mac. The file names end
#               in -unsigned; such files are never published.
#   --dry-run   Prints the commands a release would run, with every private
#               value replaced by a placeholder, and changes nothing. Reports
#               which private settings are present, never their values. With
#               --app <Koala.app> it reads an existing build and lists the code
#               inside it that would be signed.
#
# Private settings, never written into the repository:
#   KOALA_DEVELOPER_ID_IDENTITY  The "Developer ID Application: ..." certificate,
#                                by its full name or SHA-1 hash. Read from the
#                                environment, else from Config.xcconfig.
#   KOALA_TEAM_ID                Team ID the signature must carry. Read from the
#                                environment, else DEVELOPMENT_TEAM in
#                                Config.xcconfig.
#   KOALA_NOTARY_KEY_PATH        App Store Connect API key (.p8) for notarytool,
#   KOALA_NOTARY_KEY_ID          its Key ID and its Issuer ID. Environment only.
#   KOALA_NOTARY_ISSUER_ID
#   KOALA_NOTARY_TIMEOUT         Optional: how long notarytool waits, default 1h.
#
# Versions: CFBundleShortVersionString is MARKETING_VERSION of the KoalaMac
# target in project.yml, the same value as the iPhone app. CFBundleVersion is
# the build time as YYYYMMDDHHMM in local time, the rule the iPhone app's
# TestFlight builds use; --build-number gives it explicitly.
#
# Exit status: 0 done; 1 a step or a check failed; 2 usage error.

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
ENTITLEMENTS_SOURCE="$REPO_ROOT/mac/Koala.entitlements"
NOTES_TEMPLATE="$REPO_ROOT/docs/mac-release-notes-template.md"
VERSION_SWIFT="$REPO_ROOT/Sources/KoalaMacKit/KoalaMacVersion.swift"

# Apple silicon only. An x86_64 slice would build, but Koala has never been
# tried on an Intel Mac (virtual displays, hardware encoding); add it only after
# that has been tested, and change the requirement in the release notes.
RELEASE_ARCHS="arm64"

usage() {
    cat <<'EOF'
用法: scripts/release-koala-mac-app.sh [--dry-run | --unsigned] [--build-number <n>] [--app <Koala.app>] <输出目录>
  (不带模式)      正式发布：构建、Developer ID 签名、公证、装订、打包 DMG 和 ZIP、生成 SHA256SUMS 和发布说明
  --unsigned      只构建和打包，不签名、不公证；文件名带 -unsigned，不得发布
  --dry-run       只打印正式发布会执行的命令，私有值用占位符代替，不改动任何文件
  --build-number  CFBundleVersion，默认是当前时刻 YYYYMMDDHHMM（与 iPhone 版 TestFlight 构建相同的规则）
  --app           只能与 --dry-run 一起用：读取已有的 Koala.app，列出签名时要处理的包内代码
私有配置（环境变量）：KOALA_DEVELOPER_ID_IDENTITY、KOALA_TEAM_ID、KOALA_NOTARY_KEY_PATH、
  KOALA_NOTARY_KEY_ID、KOALA_NOTARY_ISSUER_ID；前两项也可以写在 Config.xcconfig 里。
EOF
}

die() {
    echo "错误: $*" >&2
    exit 1
}

usage_error() {
    echo "错误: $*" >&2
    usage >&2
    exit 2
}

step() {
    echo "==> $*"
}

# ---------------------------------------------------------------------------
# Arguments.

MODE=release
BUILD_NUMBER=""
GIVEN_APP=""
OUT_ARG=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)
            [[ "$MODE" == release ]] || usage_error "--dry-run 和 --unsigned 只能选一个"
            MODE=dry-run
            ;;
        --unsigned)
            [[ "$MODE" == release ]] || usage_error "--dry-run 和 --unsigned 只能选一个"
            MODE=unsigned
            ;;
        --build-number)
            [[ $# -ge 2 ]] || usage_error "--build-number 需要一个值"
            BUILD_NUMBER="$2"
            shift
            ;;
        --app)
            [[ $# -ge 2 ]] || usage_error "--app 需要一个路径"
            GIVEN_APP="$2"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            usage_error "未知选项: $1"
            ;;
        *)
            [[ -z "$OUT_ARG" ]] || usage_error "只能给一个输出目录"
            OUT_ARG="$1"
            ;;
    esac
    shift
done
[[ -n "$OUT_ARG" ]] || usage_error "缺少输出目录"
if [[ -n "$GIVEN_APP" && "$MODE" != dry-run ]]; then
    # A release is always built here from the checked-out commit, so the
    # signed app cannot come from anywhere else.
    usage_error "--app 只能与 --dry-run 一起用"
fi

is_dry_run() {
    [[ "$MODE" == dry-run ]]
}

# ---------------------------------------------------------------------------
# Printing commands without private values.
#
# Every private value is registered with add_redaction before anything that
# could contain it is printed. Longer values are registered first, so a value
# that contains another one (the identity contains the Team ID) is replaced as
# a whole.

REDACT_PLACEHOLDERS=()
REDACT_VALUES=()

add_redaction() {
    local placeholder="$1" value="$2"
    [[ -n "$value" && "$value" != "$placeholder" ]] || return 0
    REDACT_PLACEHOLDERS+=("$placeholder")
    REDACT_VALUES+=("$value")
}

redact_string() {
    local s="$1" i tilde='~'
    for ((i = 0; i < ${#REDACT_VALUES[@]}; i++)); do
        s="${s//"${REDACT_VALUES[$i]}"/${REDACT_PLACEHOLDERS[$i]}}"
    done
    if [[ -n "${HOME:-}" && "$HOME" != "/" ]]; then
        s="${s//"$HOME"/$tilde}"
    fi
    printf '%s' "$s"
}

redact_stream() {
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        printf '%s\n' "$(redact_string "$line")"
    done
}

show_cmd() {
    local out="" arg
    for arg in "$@"; do
        arg="$(redact_string "$arg")"
        if [[ -z "$arg" || "$arg" == *[!A-Za-z0-9_./:=@%+,~\<\>-]* ]]; then
            arg="'${arg//\'/\'\\\'\'}'"
        fi
        out="${out:+$out }$arg"
    done
    printf '    $ %s\n' "$out"
}

# run: print the command, then run it unless this is a dry run. Its output is
# passed through redaction, because tools print paths, certificate names and
# identifiers.
run() {
    show_cmd "$@"
    is_dry_run && return 0
    "$@" 2>&1 | redact_stream
}

# run_in: the same, in another directory.
run_in() {
    local dir="$1"
    shift
    printf '    $ cd %s\n' "$(redact_string "$dir")"
    show_cmd "$@"
    is_dry_run && return 0
    (cd -- "$dir" && "$@") 2>&1 | redact_stream
}

# ---------------------------------------------------------------------------
# Reading settings.

# The last literal value of a key in Config.xcconfig (ignored by git), or
# nothing. Values that refer to other settings are not supported here.
xcconfig_value() {
    local key="$1" file="$REPO_ROOT/Config.xcconfig" value
    [[ -f "$file" ]] || return 0
    value="$(sed -n -E "s#^[[:space:]]*${key}[[:space:]]*=[[:space:]]*(.*)\$#\\1#p" "$file" \
        | sed -E 's#[[:space:]]*//.*$##; s#[[:space:]]+$##' | tail -n 1)"
    value="${value#\"}"
    value="${value%\"}"
    if [[ "$value" == *'$('* ]]; then
        die "Config.xcconfig 里 $key 的值引用了其他设置；发布脚本只读字面值，请直接写值或用环境变量"
    fi
    printf '%s' "$value"
}

# A setting written in the block of one target in project.yml.
project_target_value() {
    awk -v target="$1" -v key="$2" '
        /^targets:/ { in_targets = 1; next }
        in_targets && /^[^ #]/ { in_targets = 0 }
        in_targets && /^  [A-Za-z0-9_]+:[[:space:]]*$/ {
            current = $1
            sub(/:$/, "", current)
            next
        }
        in_targets && current == target {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            if (index(line, key ":") == 1) {
                value = substr(line, length(key) + 2)
                sub(/^[[:space:]]+/, "", value)
                sub(/[[:space:]]+#.*$/, "", value)
                gsub(/^"|"$/, "", value)
                print value
                exit
            }
        }
    ' "$REPO_ROOT/project.yml"
}

plist_value() {
    plutil -extract "$2" raw -o - "$1" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Code inside the app.

is_macho() {
    local magic
    magic="$(LC_ALL=C od -An -tx1 -N4 -- "$1" 2>/dev/null | tr -d ' \n')"
    case "$magic" in
        cffaedfe|cefaedfe|feedfacf|feedface|cafebabe|cafebabf) return 0 ;;
    esac
    return 1
}

bundle_executable_name() {
    plist_value "$1/Contents/Info.plist" CFBundleExecutable
}

# The item to sign for one Mach-O file: the innermost bundle whose main
# executable the file is, or the file itself (a dylib or a helper tool).
code_item_for() {
    local file="$1" app="$2" dir name rel exe
    dir="$(dirname -- "$file")"
    while [[ "$dir" == "$app"/* ]]; do
        case "$dir" in
            *.framework)
                name="$(basename -- "$dir" .framework)"
                rel="${file#"$dir"/}"
                # Name (shallow) or Versions/<version>/Name (versioned).
                if [[ "$rel" == "$name" || ( "$rel" == Versions/*/"$name" && "${rel#Versions/*/}" == "$name" ) ]]; then
                    printf '%s\n' "$dir"
                    return 0
                fi
                break
                ;;
            *.app|*.appex|*.xpc|*.bundle|*.plugin|*.systemextension)
                exe="$(bundle_executable_name "$dir")"
                if [[ -n "$exe" && "$file" == "$dir/Contents/MacOS/$exe" ]]; then
                    printf '%s\n' "$dir"
                    return 0
                fi
                break
                ;;
        esac
        dir="$(dirname -- "$dir")"
    done
    printf '%s\n' "$file"
}

# Every code item inside the app other than its main executable, deepest
# first: codesign seals what is already signed inside a bundle, so nested code
# must be signed before the bundle that contains it. This replaces
# `codesign --deep`, which signs everything with the same options and
# entitlements and is not meant for signing.
nested_code_items() {
    local app="$1" main_exe file tab
    tab="$(printf '\t')"
    main_exe="$app/Contents/MacOS/$(bundle_executable_name "$app")"
    find "$app" -type f -print | while IFS= read -r file; do
        [[ "$file" == "$main_exe" ]] && continue
        is_macho "$file" || continue
        code_item_for "$file" "$app"
    done | LC_ALL=C sort -u | awk -F/ '{ print NF "\t" $0 }' \
        | LC_ALL=C sort -t "$tab" -k1,1nr -k2,2 | cut -f2-
}

# Contents/MacOS may only hold Mach-O files; codesign refuses anything else
# there, and a script there would have to be signed on its own.
check_macos_folder() {
    local app="$1" exe file
    exe="$(bundle_executable_name "$app")"
    [[ -n "$exe" ]] || die "$(redact_string "$app") 的 Info.plist 没有 CFBundleExecutable"
    [[ -f "$app/Contents/MacOS/$exe" ]] || die "找不到主程序 Contents/MacOS/$exe"
    for file in "$app/Contents/MacOS"/*; do
        [[ -e "$file" ]] || continue
        if [[ ! -f "$file" ]] || ! is_macho "$file"; then
            die "Contents/MacOS/$(basename -- "$file") 不是 Mach-O 文件；把它移到 Contents/Resources，或在脚本里单独签名"
        fi
    done
}

# ---------------------------------------------------------------------------
# Output directory.

if [[ "$OUT_ARG" == /* ]]; then
    OUT_DIR="$OUT_ARG"
else
    OUT_DIR="$PWD/$OUT_ARG"
fi
while [[ "$OUT_DIR" == */ && "$OUT_DIR" != / ]]; do
    OUT_DIR="${OUT_DIR%/}"
done
if [[ -d "$OUT_DIR" ]]; then
    OUT_DIR="$(cd -- "$OUT_DIR" && pwd -P)"
fi
case "$OUT_DIR/" in
    "$REPO_ROOT/build/"*) ;;
    "$REPO_ROOT/"*) usage_error "输出目录在仓库里；请放在仓库外，或放在被 git 忽略的 build/ 下" ;;
esac
WORK_DIR="$OUT_DIR/work"
NOTARY_DIR="$WORK_DIR/notarization"
DERIVED_DATA_DIR="$WORK_DIR/DerivedData"
BUILT_APP="$DERIVED_DATA_DIR/Build/Products/Release/Koala.app"
BUILT_DSYM="$DERIVED_DATA_DIR/Build/Products/Release/Koala.app.dSYM"
APP="$OUT_DIR/Koala.app"
# The app that is read and checked: APP, except in a dry run with --app, which
# reads an existing build while still printing the paths of a release.
INSPECT_APP="$APP"

if ! is_dry_run && [[ -e "$OUT_DIR" ]]; then
    [[ -d "$OUT_DIR" ]] || usage_error "输出路径已存在且不是目录"
    if [[ -n "$(ls -A -- "$OUT_DIR")" ]]; then
        usage_error "输出目录必须是空的或不存在，免得把上一次的文件算进 SHA256SUMS"
    fi
fi
if [[ -n "$GIVEN_APP" ]]; then
    [[ -d "$GIVEN_APP" ]] || usage_error "--app 指向的不是目录"
    GIVEN_APP="$(cd -- "$GIVEN_APP" && pwd -P)"
    INSPECT_APP="$GIVEN_APP"
fi

# ---------------------------------------------------------------------------
# Version and build number.

VERSION="$(project_target_value KoalaMac MARKETING_VERSION)"
IOS_VERSION="$(project_target_value KoalaiOS MARKETING_VERSION)"
MIN_MACOS="$(project_target_value KoalaMac deploymentTarget)"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] \
    || die "project.yml 里 KoalaMac 的 MARKETING_VERSION 不是 x.y 或 x.y.z 形式"
[[ -n "$MIN_MACOS" ]] || die "project.yml 里找不到 KoalaMac 的 deploymentTarget"
if [[ -z "$BUILD_NUMBER" ]]; then
    BUILD_NUMBER="$(date +%Y%m%d%H%M)"
fi
[[ "$BUILD_NUMBER" =~ ^[1-9][0-9]{0,17}$ ]] || usage_error "--build-number 只能是正整数，例如 202612221530"

CLI_VERSION="$(sed -n -E 's/.*versionString = "([^"]*)".*/\1/p' "$VERSION_SWIFT" | head -n 1)"

if [[ "$MODE" == unsigned ]]; then
    ARTIFACT_STEM="Koala-$VERSION-unsigned"
else
    ARTIFACT_STEM="Koala-$VERSION"
fi
DMG="$OUT_DIR/$ARTIFACT_STEM.dmg"
ZIP="$OUT_DIR/$ARTIFACT_STEM.zip"

# Created only after the checks in preflight pass, so a refused run leaves
# nothing behind that would make the next run find a non-empty directory.
prepare_output_dir() {
    is_dry_run && return 0
    mkdir -p -- "$NOTARY_DIR"
}

# ---------------------------------------------------------------------------
# Private settings.

SIGN_IDENTITY="${KOALA_DEVELOPER_ID_IDENTITY:-$(xcconfig_value KOALA_DEVELOPER_ID_IDENTITY)}"
TEAM_ID="${KOALA_TEAM_ID:-$(xcconfig_value DEVELOPMENT_TEAM)}"
NOTARY_KEY_PATH="${KOALA_NOTARY_KEY_PATH:-}"
NOTARY_KEY_ID="${KOALA_NOTARY_KEY_ID:-}"
NOTARY_ISSUER_ID="${KOALA_NOTARY_ISSUER_ID:-}"
NOTARY_TIMEOUT="${KOALA_NOTARY_TIMEOUT:-1h}"
BUNDLE_ID=""

add_redaction "<DEVELOPER_ID_APPLICATION>" "$SIGN_IDENTITY"
add_redaction "<NOTARY_KEY_PATH>" "$NOTARY_KEY_PATH"
add_redaction "<TEAM_ID>" "$TEAM_ID"
add_redaction "<NOTARY_KEY_ID>" "$NOTARY_KEY_ID"
add_redaction "<NOTARY_ISSUER_ID>" "$NOTARY_ISSUER_ID"

setting_state() {
    if [[ -n "$1" ]]; then echo "已设置"; else echo "未设置"; fi
}

# Problems with the private settings, one per line.
private_setting_problems() {
    local problems=() team_in_identity key_dir key_real perms
    if [[ -z "$SIGN_IDENTITY" ]]; then
        problems+=("没有签名身份：设置 KOALA_DEVELOPER_ID_IDENTITY（环境变量或 Config.xcconfig）")
    elif [[ "$SIGN_IDENTITY" != "Developer ID Application:"* && ! "$SIGN_IDENTITY" =~ ^[0-9A-Fa-f]{40}$ ]]; then
        problems+=("KOALA_DEVELOPER_ID_IDENTITY 要写「Developer ID Application: …」证书的全名或它的 SHA-1；其他证书不能用于 App Store 以外的分发")
    fi
    if [[ -z "$TEAM_ID" ]]; then
        problems+=("没有 Team ID：设置 KOALA_TEAM_ID，或 Config.xcconfig 里的 DEVELOPMENT_TEAM")
    elif [[ ! "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
        problems+=("Team ID 应是 10 位大写字母或数字")
    fi
    if [[ "$SIGN_IDENTITY" =~ \(([A-Z0-9]{10})\)$ ]]; then
        team_in_identity="${BASH_REMATCH[1]}"
        if [[ -n "$TEAM_ID" && "$team_in_identity" != "$TEAM_ID" ]]; then
            problems+=("签名身份括号里的 Team ID 与 KOALA_TEAM_ID 不一致")
        fi
    fi
    if [[ -z "$NOTARY_KEY_PATH" ]]; then
        problems+=("没有公证用的 API 密钥：设置 KOALA_NOTARY_KEY_PATH")
    elif [[ ! -f "$NOTARY_KEY_PATH" || ! -r "$NOTARY_KEY_PATH" ]]; then
        problems+=("KOALA_NOTARY_KEY_PATH 指向的文件不存在或不可读")
    else
        key_dir="$(cd -- "$(dirname -- "$NOTARY_KEY_PATH")" && pwd -P)"
        key_real="$key_dir/$(basename -- "$NOTARY_KEY_PATH")"
        case "$key_real" in
            "$REPO_ROOT"/*) problems+=("API 密钥文件在仓库里；把它移到仓库外，免得被提交或导出") ;;
        esac
        perms="$(stat -f '%Lp' -- "$key_real" 2>/dev/null || echo 600)"
        # The last two digits are the group and other permissions.
        if [[ "${perms#"${perms%??}"}" != "00" ]]; then
            echo "警告: API 密钥文件对其他用户可读（权限 ${perms}），建议 chmod 600" >&2
        fi
    fi
    if [[ -z "$NOTARY_KEY_ID" ]]; then
        problems+=("没有 Key ID：设置 KOALA_NOTARY_KEY_ID")
    fi
    if [[ -z "$NOTARY_ISSUER_ID" ]]; then
        problems+=("没有 Issuer ID：设置 KOALA_NOTARY_ISSUER_ID")
    elif [[ ! "$NOTARY_ISSUER_ID" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]; then
        problems+=("Issuer ID 应是 UUID 形式")
    fi
    if [[ ${#problems[@]} -gt 0 ]]; then
        printf '%s\n' "${problems[@]}"
    fi
}

# Tools each mode needs; prints the missing ones.
missing_tools() {
    local tool
    local tools=(plutil awk sed od find sort)
    if [[ "$MODE" != dry-run || -z "$GIVEN_APP" ]]; then
        tools+=(xcodegen xcodebuild ditto hdiutil shasum lipo nm)
    fi
    if [[ "$MODE" != unsigned ]]; then
        tools+=(codesign spctl xcrun)
    fi
    for tool in "${tools[@]}"; do
        command -v "$tool" >/dev/null 2>&1 || echo "$tool"
    done
    if [[ "$MODE" != unsigned ]] && command -v xcrun >/dev/null 2>&1; then
        xcrun --find notarytool >/dev/null 2>&1 || echo "notarytool（xcrun --find notarytool）"
        xcrun --find stapler >/dev/null 2>&1 || echo "stapler（xcrun --find stapler）"
    fi
}

# ---------------------------------------------------------------------------
# Steps.

preflight() {
    local problems missing status
    step "模式: ${MODE}；版本 ${VERSION}，构建号 ${BUILD_NUMBER}，最低 macOS ${MIN_MACOS}，架构 $RELEASE_ARCHS"
    step "输出目录: $(redact_string "$OUT_DIR")"
    if [[ -n "$IOS_VERSION" && "$IOS_VERSION" != "$VERSION" ]]; then
        echo "警告: project.yml 里 iPhone 版 MARKETING_VERSION（${IOS_VERSION}）与 Mac 版（${VERSION}）不同" >&2
    fi
    if [[ "$CLI_VERSION" != "$VERSION" ]]; then
        if [[ "$MODE" == release ]]; then
            die "KoalaMacVersion.versionString（${CLI_VERSION}）与 MARKETING_VERSION（${VERSION}）不同；先让两者一致再发布"
        fi
        echo "警告: KoalaMacVersion.versionString（${CLI_VERSION}）与 MARKETING_VERSION（${VERSION}）不同" >&2
    fi

    missing="$(missing_tools)"
    if [[ -n "$missing" ]]; then
        if is_dry_run; then
            echo "警告: 缺少工具: $(echo "$missing" | tr '\n' ' ')" >&2
        else
            die "缺少工具: $(echo "$missing" | tr '\n' ' ')"
        fi
    fi

    status="$(git -C "$REPO_ROOT" status --porcelain 2>/dev/null || echo '?')"
    if [[ -n "$status" ]]; then
        if [[ "$MODE" == release ]]; then
            die "工作区有未提交的改动或未跟踪的文件；发布构建必须来自干净的提交（未跟踪的源文件也会被 xcodegen 编进 App）"
        fi
        echo "警告: 工作区不干净；正式发布时会因此停止" >&2
    fi

    plutil -lint -s "$ENTITLEMENTS_SOURCE" >/dev/null || die "mac/Koala.entitlements 不是有效的 plist"
    [[ -f "$NOTES_TEMPLATE" ]] || die "找不到发布说明模板 docs/mac-release-notes-template.md"

    if [[ "$MODE" == unsigned ]]; then
        return 0
    fi
    echo "    签名身份 KOALA_DEVELOPER_ID_IDENTITY: $(setting_state "$SIGN_IDENTITY")"
    echo "    Team ID KOALA_TEAM_ID: $(setting_state "$TEAM_ID")"
    echo "    API 密钥 KOALA_NOTARY_KEY_PATH: $(setting_state "$NOTARY_KEY_PATH")"
    echo "    Key ID KOALA_NOTARY_KEY_ID: $(setting_state "$NOTARY_KEY_ID")"
    echo "    Issuer ID KOALA_NOTARY_ISSUER_ID: $(setting_state "$NOTARY_ISSUER_ID")"
    problems="$(private_setting_problems)"
    if [[ -n "$problems" ]]; then
        if is_dry_run; then
            echo "$problems" | sed 's/^/警告: /' >&2
            echo "    （dry-run 不需要这些设置；正式发布前要补齐）"
        else
            echo "$problems" | sed 's/^/错误: /' >&2
            exit 1
        fi
    fi
    # Missing values show up as placeholders in the printed commands.
    [[ -n "$SIGN_IDENTITY" ]] || SIGN_IDENTITY="<DEVELOPER_ID_APPLICATION>"
    [[ -n "$NOTARY_KEY_PATH" ]] || NOTARY_KEY_PATH="<NOTARY_KEY_PATH>"
    [[ -n "$NOTARY_KEY_ID" ]] || NOTARY_KEY_ID="<NOTARY_KEY_ID>"
    [[ -n "$NOTARY_ISSUER_ID" ]] || NOTARY_ISSUER_ID="<NOTARY_ISSUER_ID>"
    [[ -n "$TEAM_ID" ]] || TEAM_ID="<TEAM_ID>"
}

build_app() {
    local log="$WORK_DIR/xcodebuild.log" warnings
    step "生成工程并构建 Release 版 Koala.app（不在构建时签名）..."
    run_in "$REPO_ROOT" xcodegen generate --quiet
    # generic/platform=macOS: without it xcodebuild picks the build Mac's own
    # architecture. DEPLOYMENT_POSTPROCESSING strips the executable after the
    # dSYM is made, which also drops the debug map that names every object file
    # by its path on the build Mac.
    show_cmd xcodebuild build -project Koala.xcodeproj -scheme KoalaMac -configuration Release \
        -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED_DATA_DIR" \
        ARCHS="$RELEASE_ARCHS" ONLY_ACTIVE_ARCH=NO \
        MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
        DEPLOYMENT_POSTPROCESSING=YES CODE_SIGNING_ALLOWED=NO
    if is_dry_run; then
        show_cmd ditto "$BUILT_APP" "$APP"
        show_cmd ditto "$BUILT_DSYM" "$OUT_DIR/symbols/Koala.app.dSYM"
        if [[ -n "$GIVEN_APP" ]]; then
            echo "    （--app：下面读取已有的 $(redact_string "$GIVEN_APP")，代替这次构建的结果）"
        fi
        return 0
    fi
    if ! (cd -- "$REPO_ROOT" && xcodebuild build -project Koala.xcodeproj -scheme KoalaMac -configuration Release \
        -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED_DATA_DIR" \
        ARCHS="$RELEASE_ARCHS" ONLY_ACTIVE_ARCH=NO \
        MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
        DEPLOYMENT_POSTPROCESSING=YES CODE_SIGNING_ALLOWED=NO) > "$log" 2>&1; then
        tail -n 60 "$log" | redact_stream >&2
        die "xcodebuild 失败，完整日志: $(redact_string "$log")"
    fi
    warnings="$(grep -E '^[^ ]+\.(swift|m|h):[0-9]+:[0-9]+: warning: ' "$log" | LC_ALL=C sort -u || true)"
    if [[ -n "$warnings" ]]; then
        echo "警告: 构建有编译警告：" >&2
        echo "$warnings" | redact_stream >&2
    else
        echo "    编译警告 0 条"
    fi
    [[ -d "$BUILT_APP" ]] || die "找不到构建产物 $(redact_string "$BUILT_APP")"
    run ditto "$BUILT_APP" "$APP"
    if [[ -d "$BUILT_DSYM" ]]; then
        # Kept for symbolicating crash reports; it names build paths, so it
        # stays with the maintainer and is not published.
        run mkdir -p "$OUT_DIR/symbols"
        run ditto "$BUILT_DSYM" "$OUT_DIR/symbols/Koala.app.dSYM"
    fi
}

check_built_app() {
    local info exe actual archs found
    if is_dry_run && [[ -z "$GIVEN_APP" ]]; then
        return 0
    fi
    step "检查构建出的 App..."
    info="$INSPECT_APP/Contents/Info.plist"
    [[ -f "$info" ]] || die "$(redact_string "$INSPECT_APP") 不是 App 包（没有 Contents/Info.plist）"
    BUNDLE_ID="$(plist_value "$info" CFBundleIdentifier)"
    add_redaction "<BUNDLE_ID>" "$BUNDLE_ID"
    check_macos_folder "$INSPECT_APP"
    exe="$INSPECT_APP/Contents/MacOS/$(bundle_executable_name "$INSPECT_APP")"

    if is_dry_run; then
        echo "    CFBundleShortVersionString=$(plist_value "$info" CFBundleShortVersionString)" \
            "CFBundleVersion=$(plist_value "$info" CFBundleVersion)" \
            "CFBundleIdentifier=$(redact_string "$BUNDLE_ID")"
        return 0
    fi

    actual="$(plist_value "$info" CFBundleShortVersionString)"
    [[ "$actual" == "$VERSION" ]] || die "CFBundleShortVersionString 是 ${actual}，应为 $VERSION"
    actual="$(plist_value "$info" CFBundleVersion)"
    [[ "$actual" == "$BUILD_NUMBER" ]] || die "CFBundleVersion 是 ${actual}，应为 $BUILD_NUMBER"
    actual="$(plist_value "$info" LSMinimumSystemVersion)"
    [[ "$actual" == "$MIN_MACOS" ]] || die "LSMinimumSystemVersion 是 ${actual}，应为 $MIN_MACOS"
    if [[ "$MODE" == release && ( -z "$BUNDLE_ID" || "$BUNDLE_ID" == com.example.* ) ]]; then
        die "bundle ID 还是占位值；在 Config.xcconfig 里设置 KOALA_MAC_BUNDLE_ID（与之前发给用户的版本相同，否则用户的授权和配对对不上）"
    fi
    archs="$(lipo -archs "$exe")"
    [[ "$archs" == "$RELEASE_ARCHS" ]] || die "主程序的架构是 ${archs}，应为 $RELEASE_ARCHS"
    if nm -ap "$exe" 2>/dev/null | grep -q ' OSO '; then
        die "主程序里还有调试映射（OSO 条目，含构建机路径）；发布构建应已剥离"
    fi
    # Published files must not carry paths of the build Mac (the user name).
    for actual in "$HOME" "$WORK_DIR"; do
        [[ -n "$actual" && "$actual" != "/" ]] || continue
        found="$(LC_ALL=C grep -r -l -a -F -- "$actual" "$INSPECT_APP" 2>/dev/null || true)"
        if [[ -n "$found" ]]; then
            echo "$found" | redact_stream >&2
            die "上面这些文件含有构建机上的路径，不能发布"
        fi
    done
    echo "    版本 ${VERSION}（${BUILD_NUMBER}），架构 ${archs}，最低 macOS ${MIN_MACOS}，bundle ID $(redact_string "$BUNDLE_ID")"
}

sign_app() {
    local items item signed_entitlements="$WORK_DIR/entitlements.plist"
    if [[ "$MODE" == unsigned ]]; then
        step "无签名模式：跳过签名和公证。"
        return 0
    fi
    step "签名（Developer ID，hardened runtime，安全时间戳）..."
    # Xcode strips the comments of an entitlements file before signing; this
    # does the same, so the signature carries plain XML.
    run plutil -convert xml1 -o "$signed_entitlements" "$ENTITLEMENTS_SOURCE"
    if is_dry_run && [[ -z "$GIVEN_APP" ]]; then
        echo "    （包内其他代码要在构建后才能列出，加 --app <Koala.app> 可以看到；目前的 Koala.app 只有主程序）"
    else
        items="$(nested_code_items "$INSPECT_APP")"
        if [[ -z "$items" ]]; then
            echo "    包内除主程序外没有其他代码，只签 Koala.app 本身。"
        else
            echo "    包内其他代码（由深到浅，先签）："
            while IFS= read -r item; do
                run codesign --force --sign "$SIGN_IDENTITY" --options runtime --timestamp \
                    "$APP${item#"$INSPECT_APP"}"
            done <<< "$items"
        fi
    fi
    run codesign --force --sign "$SIGN_IDENTITY" --options runtime --timestamp \
        --entitlements "$signed_entitlements" "$APP"
}

verify_app_signature() {
    local details signed="$WORK_DIR/signed-entitlements.plist" expected actual
    [[ "$MODE" == unsigned ]] && return 0
    step "校验签名..."
    run codesign --verify --strict --deep --verbose=2 "$APP"
    show_cmd codesign --display --verbose=4 "$APP"
    show_cmd codesign --display --entitlements - --xml "$APP"
    is_dry_run && return 0

    details="$(codesign --display --verbose=4 "$APP" 2>&1)"
    grep -q '^Authority=Developer ID Application: ' <<< "$details" \
        || die "签名证书不是 Developer ID Application"
    grep -q "^TeamIdentifier=$TEAM_ID\$" <<< "$details" \
        || die "签名里的 TeamIdentifier 与 KOALA_TEAM_ID 不一致"
    grep -q "^Identifier=$BUNDLE_ID\$" <<< "$details" \
        || die "签名里的 Identifier 与 bundle ID 不一致"
    grep -q '^Timestamp=' <<< "$details" \
        || die "签名没有安全时间戳（--timestamp），公证会拒收"
    grep -E -q '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<< "$details" \
        || die "签名没有开启 hardened runtime（--options runtime），公证会拒收"

    codesign --display --entitlements - --xml "$APP" > "$signed" 2>/dev/null || true
    expected="$(plutil -convert json -o - "$ENTITLEMENTS_SOURCE")"
    if [[ -s "$signed" ]]; then
        actual="$(plutil -convert json -o - "$signed")"
    else
        actual='{}'
    fi
    [[ "$actual" == "$expected" ]] || die "签名里的 entitlements 与 mac/Koala.entitlements 不一致"
    echo "    Identifier=<BUNDLE_ID> TeamIdentifier=<TEAM_ID> Authority=Developer ID Application: <…>"
    echo "    hardened runtime 已开启，带安全时间戳，entitlements 与 mac/Koala.entitlements 一致"
}

# notarize <file> <label>: submit, wait, keep the log, stop unless Accepted.
notarize() {
    local file="$1" label="$2"
    local result="$NOTARY_DIR/$label-submit.plist" errors="$NOTARY_DIR/$label-submit.stderr"
    local log="$NOTARY_DIR/$label-log.json" submission_id state rc=0
    show_cmd xcrun notarytool submit "$file" \
        --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" \
        --wait --timeout "$NOTARY_TIMEOUT" --output-format plist
    show_cmd xcrun notarytool log "<submission-id>" \
        --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" "$log"
    is_dry_run && return 0

    xcrun notarytool submit "$file" \
        --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" \
        --wait --timeout "$NOTARY_TIMEOUT" --output-format plist > "$result" 2> "$errors" || rc=$?
    submission_id="$(plist_value "$result" id)"
    state="$(plist_value "$result" status)"
    if [[ -z "$submission_id" ]]; then
        redact_stream < "$errors" >&2
        redact_stream < "$result" >&2
        die "公证提交失败（notarytool 退出码 ${rc}），没有拿到提交 ID"
    fi
    echo "    提交 ID ${submission_id}，状态 ${state:-未知}"
    # The log lists every problem, and warnings even when the result is
    # Accepted, so it is fetched either way.
    if xcrun notarytool log "$submission_id" \
        --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" \
        "$log" > /dev/null 2>> "$errors"; then
        echo "    公证日志: $(redact_string "$log")"
    else
        echo "警告: 取不回公证日志；可稍后用 notarytool log $submission_id 再取" >&2
    fi
    if [[ "$state" != "Accepted" ]]; then
        [[ -f "$log" ]] && redact_stream < "$log" >&2
        die "公证没有通过（状态 ${state:-未知}，notarytool 退出码 ${rc}）；问题见上面的日志"
    fi
}

assess() {
    local kind="$1" target="$2" output
    if [[ "$kind" == execute ]]; then
        show_cmd spctl --assess --type execute --verbose=2 "$target"
    else
        show_cmd spctl --assess --type open --context context:primary-signature --verbose=2 "$target"
    fi
    is_dry_run && return 0
    if [[ "$kind" == execute ]]; then
        output="$(spctl --assess --type execute --verbose=2 "$target" 2>&1 || true)"
    else
        output="$(spctl --assess --type open --context context:primary-signature --verbose=2 "$target" 2>&1 || true)"
    fi
    # Only the verdict and the source are printed: the origin line names the
    # certificate holder.
    grep -E ': (accepted|rejected)$|^source=' <<< "$output" | redact_stream
    grep -q '^source=Notarized Developer ID$' <<< "$output" \
        || die "Gatekeeper 没有把 $(basename -- "$target") 认作已公证的 Developer ID 软件"
}

notarize_and_staple_app() {
    [[ "$MODE" == unsigned ]] && return 0
    step "公证 Koala.app 并装订票据..."
    # The app is notarized on its own, before it goes into the DMG and the
    # ZIP, so the ticket is stapled to the app itself and a copy taken out of
    # either container opens without a network check.
    run ditto -c -k --keepParent "$APP" "$NOTARY_DIR/Koala-for-notarization.zip"
    notarize "$NOTARY_DIR/Koala-for-notarization.zip" app
    run xcrun stapler staple "$APP"
    run xcrun stapler validate "$APP"
    assess execute "$APP"
}

make_zip() {
    step "打包 ZIP..."
    # Without extended attributes and resource forks: otherwise ditto stores
    # them as ._ files, and an unzip tool other than Archive Utility puts
    # those files into the signed bundle. The stapled ticket and the
    # signature are ordinary files in the bundle, so nothing needed is lost.
    run ditto -c -k --keepParent --norsrc --noextattr --noacl "$APP" "$ZIP"
}

make_dmg() {
    local root="$WORK_DIR/dmg-root"
    step "打包 DMG（Koala.app 和指向「应用程序」的链接）..."
    run mkdir -p "$root"
    run ditto "$APP" "$root/Koala.app"
    run ln -s /Applications "$root/Applications"
    # macOS 27 prints that `hdiutil create` is deprecated in favour of
    # `diskutil image`; hdiutil still works there and is the one that also
    # exists on macOS 26, so it stays until the release Mac no longer needs it.
    run hdiutil create -volname Koala -srcfolder "$root" -fs HFS+ -format UDZO \
        -imagekey zlib-level=9 "$DMG"
    run hdiutil verify -quiet "$DMG"
    [[ "$MODE" == unsigned ]] && return 0

    step "签名、公证并装订 DMG..."
    run codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG"
    run codesign --verify --strict --verbose=2 "$DMG"
    notarize "$DMG" dmg
    run xcrun stapler staple "$DMG"
    run xcrun stapler validate "$DMG"
    assess open "$DMG"
}

write_checksums() {
    step "生成 SHA256SUMS..."
    printf '    $ cd %s\n' "$(redact_string "$OUT_DIR")"
    show_cmd shasum -a 256 "$(basename -- "$DMG")" "$(basename -- "$ZIP")" '>' SHA256SUMS
    show_cmd shasum -a 256 -c SHA256SUMS
    is_dry_run && return 0
    (cd -- "$OUT_DIR" && shasum -a 256 "$(basename -- "$DMG")" "$(basename -- "$ZIP")" > SHA256SUMS)
    (cd -- "$OUT_DIR" && shasum -a 256 -c SHA256SUMS) 2>&1 | redact_stream
}

write_release_notes() {
    local notes="$OUT_DIR/release-notes.md"
    step "由 docs/mac-release-notes-template.md 生成 release-notes.md..."
    is_dry_run && return 0
    {
        if [[ "$MODE" == unsigned ]]; then
            printf '> UNSIGNED TEST BUILD. Do not publish. 无签名测试构建，不得发布。\n\n'
        fi
        # Only the part after the marker line is the template; above it is the
        # explanation for maintainers.
        awk -v version="$VERSION" -v build="$BUILD_NUMBER" -v minimum="$MIN_MACOS" \
            -v dmg="$(basename -- "$DMG")" -v zip="$(basename -- "$ZIP")" \
            -v sums="$OUT_DIR/SHA256SUMS" '
            started == 0 { if ($0 == "<!-- release notes start -->") started = 1; next }
            $0 == "{{SHA256SUMS}}" {
                while ((getline line < sums) > 0) print line
                close(sums)
                next
            }
            {
                gsub(/\{\{VERSION\}\}/, version)
                gsub(/\{\{BUILD_NUMBER\}\}/, build)
                gsub(/\{\{MINIMUM_MACOS\}\}/, minimum)
                gsub(/\{\{DMG_NAME\}\}/, dmg)
                gsub(/\{\{ZIP_NAME\}\}/, zip)
                print
            }
        ' "$NOTES_TEMPLATE"
    } > "$notes"
    if grep -q '{{' "$notes"; then
        die "release-notes.md 里还有没填的占位符"
    fi
}

summary() {
    local file
    echo
    if is_dry_run; then
        step "dry-run 结束，没有改动任何文件。"
        return 0
    fi
    step "完成。输出目录 $(redact_string "$OUT_DIR")："
    for file in "$DMG" "$ZIP" "$OUT_DIR/SHA256SUMS" "$OUT_DIR/release-notes.md"; do
        printf '    %-36s %s\n' "$(basename -- "$file")" "$(du -h -- "$file" | cut -f1)"
    done
    sed 's/^/    /' "$OUT_DIR/SHA256SUMS"
    if [[ "$MODE" == unsigned ]]; then
        echo "    这些是无签名测试文件，不得发布。"
        return 0
    fi
    echo "    要发布的只有上面四个文件；work/ 和 symbols/ 留在本机。"
    echo "    发布前：在另一台 Mac 上从 DMG 安装并打开一次，按 docs/code-standards.md 的 Releases 一节核对。"
}

trap 'echo "错误: 第 $LINENO 行的命令失败，发布中止；输出目录里的 work/ 保留着当时的文件" >&2' ERR

main() {
    preflight
    prepare_output_dir
    build_app
    check_built_app
    sign_app
    verify_app_signature
    notarize_and_staple_app
    make_zip
    make_dmg
    write_checksums
    write_release_notes
    summary
}

main
