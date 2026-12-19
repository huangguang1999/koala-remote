#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "用法: $0 <输出目录> [--unsigned]" >&2
    echo "  --unsigned  不签名构建（CODE_SIGNING_ALLOWED=NO），并跳过签名校验；不需要 Team 或证书" >&2
}

if [[ $# -lt 1 || $# -gt 2 || -z "${1:-}" ]]; then
    usage
    exit 1
fi

UNSIGNED=0
if [[ $# -eq 2 ]]; then
    case "$2" in
        --unsigned) UNSIGNED=1 ;;
        *)
            usage
            exit 1
            ;;
    esac
fi

if ! command -v xcodegen >/dev/null 2>&1; then
    echo "错误: 未找到 xcodegen，请先安装（例如: brew install xcodegen）并确保它在 PATH 中。" >&2
    exit 1
fi

if ! command -v xcodebuild >/dev/null 2>&1; then
    echo "错误: 未找到 xcodebuild，请安装 Xcode 并运行 xcode-select 指向它。" >&2
    exit 1
fi

RAW_OUTPUT_DIR="$1"
mkdir -p -- "$RAW_OUTPUT_DIR"
OUTPUT_DIR="$(cd -- "$RAW_OUTPUT_DIR" && pwd)"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

DERIVED_DATA_DIR="$OUTPUT_DIR/dd"
BUILT_APP="$DERIVED_DATA_DIR/Build/Products/Release/Koala.app"
DEST_APP="$OUTPUT_DIR/Koala.app"

cd -- "$REPO_ROOT"

if [[ ! -f Config.xcconfig ]]; then
    echo "==> 未找到 Config.xcconfig，使用仓库默认配置（bundle ID 前缀 com.example.koala，未指定 Team）。"
    echo "    如需使用自己的 Team / bundle ID / 签名身份，请复制 Config.example.xcconfig 为 Config.xcconfig 后填写。"
fi

echo "==> 生成 Xcode 工程 (xcodegen generate)..."
xcodegen generate

echo "==> 构建 KoalaMac (Release)..."
BUILD_ARGS=(
    -project Koala.xcodeproj
    -scheme KoalaMac
    -configuration Release
    -derivedDataPath "$DERIVED_DATA_DIR"
)
if [[ "$UNSIGNED" -eq 1 ]]; then
    BUILD_ARGS+=(CODE_SIGNING_ALLOWED=NO)
fi
xcodebuild build "${BUILD_ARGS[@]}"

if [[ ! -d "$BUILT_APP" ]]; then
    echo "错误: 未找到构建产物 $BUILT_APP" >&2
    exit 1
fi

echo "==> 复制应用包到 $DEST_APP ..."
rm -rf -- "$DEST_APP"
/usr/bin/ditto "$BUILT_APP" "$DEST_APP"

if [[ "$UNSIGNED" -eq 1 ]]; then
    echo "==> 无签名构建，跳过签名校验。"
else
    echo "==> 校验代码签名 (codesign --verify --deep --strict)..."
    codesign --verify --deep --strict "$DEST_APP"

    echo "==> 签名摘要:"
    SIGN_DETAILS="$(codesign -dvvv "$DEST_APP" 2>&1)"
    printf '%s\n' "$SIGN_DETAILS" | grep -E '^(Identifier=|TeamIdentifier=|CodeDirectory |Runtime Version=|Authority=)' || true
fi
echo "==> 完成: $DEST_APP"
