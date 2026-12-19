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

# Resolve OUT_DIR before changing directory, so a relative path such as
# OUT_DIR=dist means the caller's directory and not relay/.
mkdir -p "${OUT_DIR}"
OUT_DIR="$(cd "${OUT_DIR}" && pwd)"

if ! command -v shasum >/dev/null 2>&1; then
  echo "error: shasum not found in PATH; it is needed to write SHA256SUMS." >&2
  exit 1
fi

# One koala-relay-<os>-<arch> binary per entry. The release workflow counts
# these entries to check that every binary was published.
TARGETS=(
  "linux/amd64"
  "linux/arm64"
  "darwin/arm64"
)

cd "${SCRIPT_DIR}"

echo "Version: ${VERSION}"

BINARIES=()
for TARGET in "${TARGETS[@]}"; do
  GOOS="${TARGET%/*}"
  GOARCH="${TARGET#*/}"
  BINARY="koala-relay-${GOOS}-${GOARCH}"
  OUTPUT_PATH="${OUT_DIR}/${BINARY}"

  echo "Building ${OUTPUT_PATH} (${GOOS}/${GOARCH})..."
  CGO_ENABLED=0 GOOS="${GOOS}" GOARCH="${GOARCH}" "${GO_BIN}" build \
    -trimpath \
    -ldflags "-s -w -X main.version=${VERSION}" \
    -o "${OUTPUT_PATH}" \
    .
  BINARIES+=("${BINARY}")
done

# Checksums for the binaries built in this run only (not stale files left in
# OUT_DIR), with bare file names so a download directory can be checked with
# `shasum -a 256 -c SHA256SUMS`.
(cd "${OUT_DIR}" && shasum -a 256 "${BINARIES[@]}" > SHA256SUMS)

echo "Build complete. Artifacts in ${OUT_DIR}:"
(cd "${OUT_DIR}" && ls -lh "${BINARIES[@]}" SHA256SUMS)
