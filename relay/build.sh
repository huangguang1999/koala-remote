#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${1:-${OUT_DIR:-${SCRIPT_DIR}/dist}}"

GO_BIN="${GO_BIN:-go}"
if ! command -v "${GO_BIN}" >/dev/null 2>&1; then
  echo "error: Go toolchain '${GO_BIN}' not found in PATH. Install Go (see relay/go.mod) and make sure it is on PATH." >&2
  exit 1
fi

# Version injected into main.version via -ldflags.
# Priority: explicit VERSION environment variable, then git describe of the
# source tree, then "dev" when the sources are not inside a git work tree.
if [[ -z "${VERSION:-}" ]]; then
  if VERSION="$(git -C "${SCRIPT_DIR}" describe --always --dirty 2>/dev/null)" && [[ -n "${VERSION}" ]]; then
    :
  else
    VERSION="dev"
  fi
fi

mkdir -p "${OUT_DIR}"

TARGETS=(
  "linux/amd64"
  "linux/arm64"
  "darwin/arm64"
)

cd "${SCRIPT_DIR}"

echo "Version: ${VERSION}"

for TARGET in "${TARGETS[@]}"; do
  GOOS="${TARGET%/*}"
  GOARCH="${TARGET#*/}"
  OUTPUT_PATH="${OUT_DIR}/koala-relay-${GOOS}-${GOARCH}"

  echo "Building ${OUTPUT_PATH} (${GOOS}/${GOARCH})..."
  CGO_ENABLED=0 GOOS="${GOOS}" GOARCH="${GOARCH}" "${GO_BIN}" build \
    -trimpath \
    -ldflags "-s -w -X main.version=${VERSION}" \
    -o "${OUTPUT_PATH}" \
    .
done

echo "Build complete. Artifacts in ${OUT_DIR}:"
ls -lh "${OUT_DIR}"/koala-relay-*
