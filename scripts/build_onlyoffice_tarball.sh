#!/usr/bin/env bash
set -Eeuo pipefail

if [ -f release.env ]; then
  # shellcheck disable=SC1091
  source release.env
fi

VERSION="${1:-${ONLYOFFICE_VERSION:-v7.2.2.56}}"
TARGET_OS="${2:-u14}"
ARCH="${3:-linux_64}"
ZIMBRA_SERVER_REPO="https://github.com/Zimbra/zm-onlyoffice.git"
BUILD_TOOLS_REPO="https://github.com/ONLYOFFICE/build_tools.git"
SERVER_BRANCH="release/${VERSION}"

if [[ ! "$VERSION" =~ ^v[0-9]+(\.[0-9]+)+$ ]]; then
  echo "ERROR: Invalid OnlyOffice version: $VERSION" >&2
  exit 1
fi

for command in git docker python3 tar sha256sum; do
  if ! command -v "$command" >/dev/null 2>&1; then
    echo "ERROR: Required command not found: $command" >&2
    exit 1
  fi
done

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_TARBALL_NAME="zimbra-onlyoffice-${VERSION}.tar.gz"
WORKSPACE_DIST="${REPO_DIR}/build/dist_tarball"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/onlyoffice-build.XXXXXX")"
BUILD_TOOLS_DIR="${BUILD_DIR}/build_tools"
CONTAINER_NAME="zimbra-onlyoffice-builder-${CIRCLE_BUILD_NUM:-local}-$$"
IMAGE_NAME="zimbra-onlyoffice-builder:${VERSION#v}-$$"
HEARTBEAT_PID=""

cleanup() {
  if [ -n "$HEARTBEAT_PID" ]; then
    kill "$HEARTBEAT_PID" 2>/dev/null || true
  fi
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  docker image rm "$IMAGE_NAME" >/dev/null 2>&1 || true
  rm -rf "$BUILD_DIR"
}
trap cleanup EXIT

mkdir -p "$WORKSPACE_DIST"

echo "============================================================"
echo "Building Zimbra OnlyOffice tarball"
echo "Version       : ${VERSION}"
echo "Server branch : ${SERVER_BRANCH}"
echo "Target OS     : ${TARGET_OS}"
echo "Architecture  : ${ARCH}"
echo "============================================================"

# Fail before a long build if either required source ref is missing.
if ! git ls-remote --exit-code --heads "$ZIMBRA_SERVER_REPO" \
    "refs/heads/${SERVER_BRANCH}" >/dev/null; then
  echo "ERROR: Zimbra source branch not found: ${SERVER_BRANCH}" >&2
  exit 1
fi

SERVER_COMMIT_EXPECTED="$(git ls-remote "$ZIMBRA_SERVER_REPO" \
  "refs/heads/${SERVER_BRANCH}" | awk 'NR == 1 { print $1 }')"

if ! git ls-remote --exit-code --tags "$BUILD_TOOLS_REPO" \
    "refs/tags/${VERSION}" >/dev/null; then
  echo "ERROR: ONLYOFFICE/build_tools tag not found: ${VERSION}" >&2
  exit 1
fi

echo "Expected Zimbra source commit: ${SERVER_COMMIT_EXPECTED}"
echo "Cloning ONLYOFFICE/build_tools at ${VERSION}..."
git clone --depth 1 --branch "$VERSION" \
  "$BUILD_TOOLS_REPO" "$BUILD_TOOLS_DIR"

# Patch only this temporary build_tools checkout.
python3 - "$BUILD_TOOLS_DIR/scripts/base.py" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()

old_url_block = '''  print("[git] update: " + repo)
  url = "https://github.com/ONLYOFFICE/" + repo + ".git"
  if config.option("git-protocol") == "ssh":
    url = "git@github.com:ONLYOFFICE/" + repo + ".git"'''

new_url_block = '''  print("[git] update: " + repo)
  owner = "Zimbra" if repo == "server" else "ONLYOFFICE"
  url = "https://github.com/" + owner + "/" + repo + ".git"
  if config.option("git-protocol") == "ssh":
    url = "git@github.com:" + owner + "/" + repo + ".git"
  branch = config.option("branch")
  if repo == "server" and branch.startswith("tags/"):
    branch = "release/" + branch[len("tags/"):]
  print("[git] repository URL: " + url)
  if repo == "server":
    print("[git] Zimbra server branch: " + branch)'''

old_checkout_block = '''    retCheckout = cmd("git", ["checkout", "-f", config.option("branch")], True)
    if (retCheckout != 0):
      print("branch does not exist...")
      print("switching to master...")
      cmd("git", ["checkout", "-f", "master"])'''

new_checkout_block = '''    retCheckout = cmd("git", ["checkout", "-f", branch], True)
    if (retCheckout != 0):
      if repo == "server":
        sys.exit("ERROR: Required Zimbra server branch does not exist: " + branch)
      print("branch does not exist...")
      print("switching to master...")
      cmd("git", ["checkout", "-f", "master"])'''

for label, old, new in (
    ("server repository URL", old_url_block, new_url_block),
    ("repository checkout", old_checkout_block, new_checkout_block),
):
    count = text.count(old)
    if count != 1:
        raise SystemExit(
            f"ERROR: Expected exactly one {label} block in {path}; found {count}. "
            "The pinned build_tools source changed; review the patch before compiling."
        )
    text = text.replace(old, new, 1)

path.write_text(text)
print(f"Patched temporary build_tools file: {path}")
PY

# Apply the documented build environment additions to the temporary Dockerfile.
python3 - "$BUILD_TOOLS_DIR/Dockerfile" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()

old = '''RUN apt-get -y update && \\
    apt-get -y install python \\
                       python3 \\
                       sudo'''

new = '''RUN apt-get -y update && \\
    apt-get -y install python \\
                       python3 \\
                       sudo \\
                       git \\
                       curl \\
                       dirmngr \\
                       apt-transport-https \\
                       lsb-release \\
                       ca-certificates
RUN curl -fsSL https://deb.nodesource.com/setup_14.x | bash - && \\
    apt-get -y install nodejs'''

count = text.count(old)
if count != 1:
    raise SystemExit(
        f"ERROR: Expected one prerequisite block in {path}; found {count}. "
        "Review the pinned Dockerfile before compiling."
    )

path.write_text(text.replace(old, new, 1))
print(f"Patched temporary build_tools Dockerfile: {path}")
PY

echo "Building the documented OnlyOffice builder image..."
docker build --pull -t "$IMAGE_NAME" "$BUILD_TOOLS_DIR"

docker run -d --name "$CONTAINER_NAME" "$IMAGE_NAME" \
  tail -f /dev/null >/dev/null

heartbeat() {
  while true; do
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] OnlyOffice compilation is still running..."
    sleep 300
  done
}
heartbeat &
HEARTBEAT_PID=$!

echo "Running automate.py using the Zimbra release branch..."
docker exec "$CONTAINER_NAME" bash -lc \
  "cd /build_tools/tools/linux && python3 ./automate.py server --branch=tags/${VERSION}"

kill "$HEARTBEAT_PID" 2>/dev/null || true
HEARTBEAT_PID=""

SERVER_COMMIT_ACTUAL="$(docker exec "$CONTAINER_NAME" \
  git -C /server rev-parse HEAD)"

if [ "$SERVER_COMMIT_ACTUAL" != "$SERVER_COMMIT_EXPECTED" ]; then
  echo "ERROR: Built server commit differs from the Zimbra release branch." >&2
  echo "Expected: ${SERVER_COMMIT_EXPECTED}" >&2
  echo "Actual:   ${SERVER_COMMIT_ACTUAL}" >&2
  exit 1
fi

echo "Verified Zimbra server commit: ${SERVER_COMMIT_ACTUAL}"

OUTPUT_DIR="${BUILD_TOOLS_DIR}/out/${ARCH}/onlyoffice/documentserver"
mkdir -p "$OUTPUT_DIR"

docker cp \
  "${CONTAINER_NAME}:/build_tools/out/${ARCH}/onlyoffice/documentserver/." \
  "$OUTPUT_DIR/"

if [ ! -s "${OUTPUT_DIR}/server/DocService/docservice" ]; then
  echo "ERROR: Compiled DocService binary is missing or empty." >&2
  exit 1
fi

PACKAGE_ROOT="${BUILD_DIR}/zimbra-onlyoffice"
mkdir -p "${PACKAGE_ROOT}/documentserver"
cp -a "${OUTPUT_DIR}/." "${PACKAGE_ROOT}/documentserver/"
cp -a "${REPO_DIR}/bin" "${PACKAGE_ROOT}/bin"

echo "Creating ${OUT_TARBALL_NAME}..."
tar -czf "${WORKSPACE_DIST}/${OUT_TARBALL_NAME}" \
  -C "$BUILD_DIR" zimbra-onlyoffice

(
  cd "$WORKSPACE_DIST"
  sha256sum "$OUT_TARBALL_NAME" > "${OUT_TARBALL_NAME}.sha256"
)

echo "Generated tarball contents (top-level):"
tar -tzf "${WORKSPACE_DIST}/${OUT_TARBALL_NAME}" | sed -n '1,12p'

echo "Generated artifacts:"
ls -lh "$WORKSPACE_DIST"

# OCI is staging; package jobs still use the public URL in release.env.
if [ -n "${OCI_PAR_URL:-}" ]; then
  DEST_PATH="${CIRCLE_PROJECT_REPONAME:-zm-onlyoffice}/tarballs/${TARGET_OS}/${OUT_TARBALL_NAME}"
  echo "Uploading tarball and checksum to OCI staging: ${DEST_PATH}..."

  curl --fail --silent --show-error --upload-file \
    "${WORKSPACE_DIST}/${OUT_TARBALL_NAME}" \
    "${OCI_PAR_URL%/}/${DEST_PATH}"

  curl --fail --silent --show-error --upload-file \
    "${WORKSPACE_DIST}/${OUT_TARBALL_NAME}.sha256" \
    "${OCI_PAR_URL%/}/${DEST_PATH}.sha256"

  echo "OCI staging upload complete."
else
  echo "OCI_PAR_URL is not set; artifacts are available in ${WORKSPACE_DIST}."
fi

echo "OnlyOffice tarball build completed successfully."
