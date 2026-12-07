#!/usr/bin/env bash
set -eo pipefail

# 1. Source release.env if present, allow CLI override
if [ -f "release.env" ]; then
  source release.env
fi

VERSION="${1:-${ONLYOFFICE_VERSION:-v7.2.2.56}}"
TARGET_OS="${2:-u14}"
ARCH="${3:-linux_64}"

if [[ ! "$VERSION" =~ ^v[0-9]+(\.[0-9]+)+$ ]]; then
  echo "ERROR: Invalid OnlyOffice version: $VERSION" >&2
  exit 1
fi

REPO_DIR="$(pwd)"
OUT_TARBALL_NAME="zimbra-onlyoffice-${VERSION}.tar.gz"
WORKSPACE_DIST="${REPO_DIR}/build/dist_tarball"
mkdir -p "${WORKSPACE_DIST}"

echo "=========================================================================="
echo " Starting OnlyOffice Source Compilation Job"
echo " Target Version : ${VERSION}"
echo " Tarball Name   : ${OUT_TARBALL_NAME}"
echo " Target OS      : ${TARGET_OS}"
echo "=========================================================================="

BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/onlyoffice-build.XXXXXX")"
BUILD_TOOLS_DIR="${BUILD_DIR}/build_tools"
trap 'rm -rf "$BUILD_DIR"' EXIT

# 2. Install prerequisites
sudo apt-get update && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
  git python3 python3-pip curl wget tar zip ca-certificates jq

# 3. Clone ONLYOFFICE upstream build_tools
echo "Cloning ONLYOFFICE/build_tools..."
git clone --depth 1 --branch "${VERSION}" https://github.com/ONLYOFFICE/build_tools.git "${BUILD_TOOLS_DIR}"
echo "Build tools commit: $(git -C "${BUILD_TOOLS_DIR}" rev-parse HEAD)"

# 4. Prepare the Zimbra server checkout for build_tools
git clone --depth 1 --no-tags --single-branch --branch "release/${VERSION}" \
  https://github.com/Zimbra/zm-onlyoffice.git "${BUILD_DIR}/server"
SERVER_COMMIT="$(git -C "${BUILD_DIR}/server" rev-parse HEAD)"
echo "Zimbra server commit: ${SERVER_COMMIT}"
git -C "${BUILD_DIR}/server" tag "${VERSION}" "${SERVER_COMMIT}"
git -C "${BUILD_DIR}/server" config remote.origin.tagOpt --no-tags

# 5. Run compilation with heartbeat logger (prevents CircleCI timeout on quiet stdout)
heartbeat() {
  while true; do
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] OnlyOffice compilation in progress..."
    sleep 300
  done
}
heartbeat &
HEARTBEAT_PID=$!
trap 'kill "$HEARTBEAT_PID" 2>/dev/null || true; rm -rf "$BUILD_DIR"' EXIT

echo "Running automate.py for DocumentServer (branch: tags/${VERSION})..."
(cd "${BUILD_TOOLS_DIR}/tools/linux" && python3 ./automate.py server --branch="tags/${VERSION}")

kill "${HEARTBEAT_PID}" 2>/dev/null || true

if [ "$(git -C "${BUILD_DIR}/server" rev-parse HEAD)" != "$SERVER_COMMIT" ]; then
  echo "ERROR: The Zimbra server checkout changed during compilation." >&2
  exit 1
fi

# 6. Verify build output & create tarball
OUTPUT_DIR="${BUILD_TOOLS_DIR}/out/${ARCH}/onlyoffice/documentserver"
if [ ! -d "${OUTPUT_DIR}" ]; then
  echo "ERROR: Compilation output directory not found at: ${OUTPUT_DIR}"
  exit 1
fi
if [ ! -s "${OUTPUT_DIR}/server/DocService/docservice" ]; then
  echo "ERROR: Compiled DocService binary is missing or empty." >&2
  exit 1
fi

echo "Packaging compiled output into ${OUT_TARBALL_NAME}..."
mkdir -p "${BUILD_DIR}/zimbra-onlyoffice"
cp -a "${OUTPUT_DIR}" "${BUILD_DIR}/zimbra-onlyoffice/documentserver"
cp -a "${REPO_DIR}/bin" "${BUILD_DIR}/zimbra-onlyoffice/bin"
tar -czf "${WORKSPACE_DIST}/${OUT_TARBALL_NAME}" -C "${BUILD_DIR}" zimbra-onlyoffice

cd "${WORKSPACE_DIST}"
sha256sum "${OUT_TARBALL_NAME}" > "${OUT_TARBALL_NAME}.sha256"

echo "=== Generated Tarball Artifacts ==="
ls -lh "${WORKSPACE_DIST}"

# 7. Upload tarball to OCI Object Storage
if [ -n "${OCI_PAR_URL:-}" ]; then
  DEST_PATH="${CIRCLE_PROJECT_REPONAME}/tarballs/${TARGET_OS}/${OUT_TARBALL_NAME}"
  echo "Uploading tarball to OCI Storage: ${DEST_PATH}..."
  curl --fail --silent --show-error --upload-file "${WORKSPACE_DIST}/${OUT_TARBALL_NAME}" "${OCI_PAR_URL%/}/${DEST_PATH}"
  curl --fail --silent --show-error --upload-file "${WORKSPACE_DIST}/${OUT_TARBALL_NAME}.sha256" "${OCI_PAR_URL%/}/${DEST_PATH}.sha256"
  echo "Upload complete."
else
  echo "Notice: OCI_PAR_URL is not set. Tarball retained in workspace/artifacts."
fi

echo "=========================================================================="
echo " OnlyOffice Tarball Build Completed Successfully!"
echo "=========================================================================="
