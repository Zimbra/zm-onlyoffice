#!/usr/bin/env bash
set -euo pipefail

# Build Zimbra's OnlyOffice server tarball using matching upstream build_tools.
# Usage: build_onlyoffice_tarball.sh [version] [target_os] [architecture]

if [[ -f release.env ]]; then
  # shellcheck disable=SC1091
  source release.env
fi

VERSION="${1:-${ONLYOFFICE_VERSION:-v7.2.2.56}}"
TARGET_OS="${2:-u14}"
ARCH="${3:-linux_64}"

if [[ ! "$VERSION" =~ ^v[0-9]+(\.[0-9]+)+$ ]]; then
  echo "ERROR: Invalid OnlyOffice version: $VERSION" >&2
  exit 1
fi

for command in git docker python3 tar sha256sum curl; do
  if ! command -v "$command" >/dev/null 2>&1; then
    echo "ERROR: Required command not found: $command" >&2
    exit 1
  fi
done

REPO_DIR="$(pwd)"
OUT_DIR="${REPO_DIR}/build/dist_tarball"
TARBALL_NAME="zimbra-onlyoffice-${VERSION}.tar.gz"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/onlyoffice-build.XXXXXX")"
BUILD_TOOLS_DIR="${BUILD_DIR}/build_tools"
SERVER_DIR="${BUILD_DIR}/server"
IMAGE_NAME="zimbra-onlyoffice-builder:${VERSION#v}"
CONTAINER_NAME="zimbra-onlyoffice-build-${CIRCLE_BUILD_NUM:-$$}"

HEARTBEAT_PID=""

cleanup() {
  if [[ -n "$HEARTBEAT_PID" ]]; then
    kill "$HEARTBEAT_PID" 2>/dev/null || true
  fi
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  docker image rm "$IMAGE_NAME" >/dev/null 2>&1 || true
  rm -rf "$BUILD_DIR"
}
trap cleanup EXIT

mkdir -p "$OUT_DIR"

echo "============================================================"
echo "Building Zimbra OnlyOffice tarball"
echo "Version       : ${VERSION}"
echo "Server branch : release/${VERSION}"
echo "Target OS     : ${TARGET_OS}"
echo "Architecture  : ${ARCH}"
echo "============================================================"

# Resolve the expected Zimbra source revision.
SERVER_COMMIT_EXPECTED="$(
  git ls-remote https://github.com/Zimbra/zm-onlyoffice.git \
    "refs/heads/release/${VERSION}" | awk '{print $1}'
)"

if [[ -z "$SERVER_COMMIT_EXPECTED" ]]; then
  echo "ERROR: Zimbra branch release/${VERSION} was not found." >&2
  exit 1
fi

echo "Expected Zimbra source commit: ${SERVER_COMMIT_EXPECTED}"

echo "Cloning ONLYOFFICE/build_tools at ${VERSION}..."
git clone --depth 1 --branch "$VERSION" \
  https://github.com/ONLYOFFICE/build_tools.git "$BUILD_TOOLS_DIR"

echo "ONLYOFFICE/build_tools commit: $(git -C "$BUILD_TOOLS_DIR" rev-parse HEAD)"

git clone --depth 1 --no-tags --single-branch --branch "release/${VERSION}" \
  https://github.com/Zimbra/zm-onlyoffice.git "$SERVER_DIR"

SERVER_COMMIT_ACTUAL="$(git -C "$SERVER_DIR" rev-parse HEAD)"
if [[ "$SERVER_COMMIT_ACTUAL" != "$SERVER_COMMIT_EXPECTED" ]]; then
  echo "ERROR: Zimbra source commit changed during checkout." >&2
  echo "Expected: ${SERVER_COMMIT_EXPECTED}" >&2
  echo "Actual:   ${SERVER_COMMIT_ACTUAL}" >&2
  exit 1
fi

echo "Checked out Zimbra server commit: ${SERVER_COMMIT_ACTUAL}"

# Patch only the temporary build_tools checkout.
# The upstream ONLYOFFICE/build_tools repository is not modified.
python3 - "$BUILD_TOOLS_DIR/scripts/base.py" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()

old = 'retCheckout = cmd("git", ["checkout", "-f", config.option("branch")], True)'
new = '''branch = config.option("branch")
    if repo == "server" and branch.startswith("tags/"):
      branch = "release/" + branch[len("tags/"):]
    retCheckout = cmd("git", ["checkout", "-f", branch], True)'''

count = text.count(old)
if count != 1:
    raise SystemExit(
        f"ERROR: Expected exactly one git checkout line in {path}; found {count}. "
        "Review this build_tools version before compiling."
    )

path.write_text(text.replace(old, new, 1))
print(f"Patched temporary build_tools file: {path}")
PY

# Replace the old ICU SVN export with a shallow Git checkout of the same ICU tag.
python3 - "$BUILD_TOOLS_DIR/scripts/core_common/modules/icu.py" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()

old = 'base.cmd("svn", ["export", "https://github.com/unicode-org/icu/tags/release-" + icu_major + "-" + icu_minor + "/icu4c", "./icu", "--non-interactive", "--trust-server-cert"])'

new = '''base.cmd("git", ["clone", "--depth", "1", "--branch", "release-" + icu_major + "-" + icu_minor, "https://github.com/unicode-org/icu.git", "./icu2"])
  base.copy_dir("./icu2/icu4c", "./icu")
  base.delete_dir_with_access_error("./icu2")'''

count = text.count(old)
if count != 1:
    raise SystemExit(
        f"ERROR: Expected one ICU SVN fetch line in {path}; found {count}. "
        "Stopped before building so the wrong source is not patched."
    )

path.write_text(text.replace(old, new, 1))
print(f"Patched temporary ICU fetch: {path}")
PY

# Use absolute paths for V8 depot_tools commands where this pinned version uses them.
python3 - "$BUILD_TOOLS_DIR/scripts/core_common/modules/v8_89.py" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()

fetch_old = 'base.cmd("./depot_tools/fetch", ["v8"], True)'
fetch_new = 'base.cmd(os.path.join(base_dir, "depot_tools", "fetch"), ["v8"], True)'

fetch_count = text.count(fetch_old)
if fetch_count != 1:
    raise SystemExit(
        f"ERROR: Expected one V8 fetch command in {path}; found {fetch_count}. "
        "Stopped before building."
    )

text = text.replace(fetch_old, fetch_new, 1)

gclient_old = 'base.cmd("./depot_tools/gclient", ["sync", "-r", v8_branch_version], True)'
gclient_new = 'base.cmd(os.path.join(base_dir, "depot_tools", "gclient"), ["sync", "-r", v8_branch_version], True)'

gclient_count = text.count(gclient_old)
if gclient_count == 1:
    text = text.replace(gclient_old, gclient_new, 1)
elif gclient_count > 1:
    raise SystemExit(
        f"ERROR: Found {gclient_count} direct V8 gclient commands in {path}; "
        "stopped before building."
    )
else:
    print("No direct relative gclient command found; it will use depot_tools from PATH.")

path.write_text(text)
print(f"Patched V8 depot_tools paths: {path}")
PY

# Add the builder tools required by V8/depot_tools.
# Git 2.46.0 is built from its pinned source tarball because Ubuntu 16.04's
# apt Git package is too old for current depot_tools.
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
                       ca-certificates \\
                       xz-utils \\
                       unzip \\
                       build-essential \\
                       libcurl4-openssl-dev \\
                       libssl-dev \\
                       libexpat1-dev \\
                       zlib1g-dev \\
                       gettext \\
                       perl \\
                       pkg-config \\
                       ninja-build
RUN set -eux; \\
    git_version=2.46.0; \\
    git_sha256=7f123462a28b7ca3ebe2607485f7168554c2b10dfc155c7ec46300666ac27f95; \\
    cd /tmp; \\
    curl -fsSL --retry 3 "https://www.kernel.org/pub/software/scm/git/git-${git_version}.tar.xz" -o git.tar.xz; \\
    echo "${git_sha256}  git.tar.xz" | sha256sum -c -; \\
    tar -xJf git.tar.xz; \\
    cd "git-${git_version}"; \\
    make -j"$(nproc)" prefix=/usr/local NO_GETTEXT=YesPlease NO_TCLTK=YesPlease NO_PERL=YesPlease all; \\
    make prefix=/usr/local NO_GETTEXT=YesPlease NO_TCLTK=YesPlease NO_PERL=YesPlease install; \\
    cd /; \\
    rm -rf "/tmp/git-${git_version}" /tmp/git.tar.xz; \\
    hash -r; \\
    git --version; \\
    git_installed_version="$(git --version | awk '{print $3}')"; \\
    dpkg --compare-versions "$git_installed_version" ge "$git_version"
RUN set -eux; \\
    ninja_version=1.12.1; \\
    ninja_sha256=6f98805688d19672bd699fbbfa2c2cf0fc054ac3df1f0e6a47664d963d530255; \\
    cd /tmp; \\
    curl -fsSL --retry 3 "https://github.com/ninja-build/ninja/releases/download/v${ninja_version}/ninja-linux.zip" -o ninja-linux.zip; \\
    echo "${ninja_sha256}  ninja-linux.zip" | sha256sum -c -; \\
    unzip -p ninja-linux.zip ninja > /usr/local/bin/ninja; \\
    chmod 0755 /usr/local/bin/ninja; \\
    rm -f ninja-linux.zip; \\
    ninja --version
RUN set -eux; \\
    node_version=14.21.3; \\
    curl -fsSLO "https://nodejs.org/dist/v${node_version}/node-v${node_version}-linux-x64.tar.xz"; \\
    curl -fsSLO "https://nodejs.org/dist/v${node_version}/SHASUMS256.txt"; \\
    grep " node-v${node_version}-linux-x64.tar.xz$" SHASUMS256.txt | sha256sum -c -; \\
    tar -xJf "node-v${node_version}-linux-x64.tar.xz" -C /usr/local --strip-components=1; \\
    rm -f "node-v${node_version}-linux-x64.tar.xz" SHASUMS256.txt; \\
    node --version; \\
    npm --version'''

count = text.count(old)
if count != 1:
    raise SystemExit(
        f"ERROR: Expected one prerequisite block in {path}; found {count}. "
        "Review the pinned Dockerfile before building."
    )

path.write_text(text.replace(old, new, 1))
print(f"Patched temporary build_tools Dockerfile: {path}")
PY

echo "Building the documented OnlyOffice builder image..."
docker build --pull -t "$IMAGE_NAME" "$BUILD_TOOLS_DIR"

# Confirm the image has the required Git and Ninja versions.
BUILDER_GIT_VERSION="$(
  docker run --rm "$IMAGE_NAME" bash -lc "git --version | awk '{print \$3}'"
)"
if ! docker run --rm "$IMAGE_NAME" \
  dpkg --compare-versions "$BUILDER_GIT_VERSION" ge 2.46.0; then
  echo "ERROR: Builder image Git is too old: ${BUILDER_GIT_VERSION}" >&2
  exit 1
fi

BUILDER_NINJA_VERSION="$(
  docker run --rm "$IMAGE_NAME" bash -lc "ninja --version"
)"
if ! docker run --rm "$IMAGE_NAME" \
  dpkg --compare-versions "$BUILDER_NINJA_VERSION" ge 1.7.2; then
  echo "ERROR: Builder image Ninja is too old: ${BUILDER_NINJA_VERSION}" >&2
  exit 1
fi

echo "Builder Git version: ${BUILDER_GIT_VERSION}"
echo "Builder Ninja version: ${BUILDER_NINJA_VERSION}"

# Start the builder, then copy the Zimbra checkout into /server.
# This avoids relying on bind mounts through CircleCI Remote Docker.
docker run -d \
  --name "$CONTAINER_NAME" \
  "$IMAGE_NAME" \
  tail -f /dev/null >/dev/null

docker exec "$CONTAINER_NAME" mkdir -p /server
docker cp "${SERVER_DIR}/." "${CONTAINER_NAME}:/server/"

# docker cp can preserve a different numeric owner. Trust this checkout
# inside this disposable build container so Git commands can inspect it.
docker exec "$CONTAINER_NAME" \
  git config --global --add safe.directory /server

SERVER_COMMIT_IN_CONTAINER="$(
  docker exec "$CONTAINER_NAME" git -C /server rev-parse HEAD
)"
if [[ "$SERVER_COMMIT_IN_CONTAINER" != "$SERVER_COMMIT_EXPECTED" ]]; then
  echo "ERROR: Zimbra source commit in build container does not match." >&2
  echo "Expected: ${SERVER_COMMIT_EXPECTED}" >&2
  echo "Actual:   ${SERVER_COMMIT_IN_CONTAINER}" >&2
  exit 1
fi

heartbeat() {
  while true; do
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] OnlyOffice compilation is still running..."
    sleep 300
  done
}
heartbeat &
HEARTBEAT_PID=$!

echo "Running automate.py for Zimbra release branch release/${VERSION}..."
docker exec "$CONTAINER_NAME" bash -lc \
  "cd /build_tools/tools/linux && python3 ./automate.py server --branch=tags/${VERSION}"

kill "$HEARTBEAT_PID" 2>/dev/null || true
HEARTBEAT_PID=""

SERVER_COMMIT_BUILT="$(
  docker exec "$CONTAINER_NAME" git -C /server rev-parse HEAD
)"
if [[ "$SERVER_COMMIT_BUILT" != "$SERVER_COMMIT_EXPECTED" ]]; then
  echo "ERROR: Built server commit differs from the expected Zimbra release commit." >&2
  echo "Expected: ${SERVER_COMMIT_EXPECTED}" >&2
  echo "Actual:   ${SERVER_COMMIT_BUILT}" >&2
  exit 1
fi

CONTAINER_OUTPUT="/build_tools/out/${ARCH}/onlyoffice/documentserver"
HOST_OUTPUT="${BUILD_DIR}/documentserver"
mkdir -p "$HOST_OUTPUT"

docker cp \
  "${CONTAINER_NAME}:${CONTAINER_OUTPUT}/." \
  "$HOST_OUTPUT/"

if [[ ! -s "${HOST_OUTPUT}/server/DocService/docservice" ]]; then
  echo "ERROR: Compiled DocService binary is missing or empty." >&2
  exit 1
fi

# Archive layout expected by Makefile.build.
PACKAGE_ROOT="${BUILD_DIR}/zimbra-onlyoffice"
mkdir -p "$PACKAGE_ROOT"
cp -a "$HOST_OUTPUT" "${PACKAGE_ROOT}/documentserver"

if [[ ! -d "${REPO_DIR}/bin" ]]; then
  echo "ERROR: ${REPO_DIR}/bin directory is missing." >&2
  exit 1
fi
cp -a "${REPO_DIR}/bin" "${PACKAGE_ROOT}/bin"

tar -czf "${OUT_DIR}/${TARBALL_NAME}" \
  -C "$BUILD_DIR" zimbra-onlyoffice

(
  cd "$OUT_DIR"
  sha256sum "$TARBALL_NAME" > "${TARBALL_NAME}.sha256"
)

echo "Generated tarball:"
ls -lh "${OUT_DIR}/${TARBALL_NAME}" "${OUT_DIR}/${TARBALL_NAME}.sha256"

# Optional OCI staging upload. Normal package builds continue using the URL
# configured in release.env.
if [[ -n "${OCI_PAR_URL:-}" ]]; then
  PROJECT_NAME="${CIRCLE_PROJECT_REPONAME:-zm-onlyoffice}"
  DEST_PATH="${PROJECT_NAME}/tarballs/${TARGET_OS}/${TARBALL_NAME}"

  echo "Uploading tarball to OCI staging: ${DEST_PATH}"
  curl --fail --silent --show-error \
    --upload-file "${OUT_DIR}/${TARBALL_NAME}" \
    "${OCI_PAR_URL%/}/${DEST_PATH}"

  curl --fail --silent --show-error \
    --upload-file "${OUT_DIR}/${TARBALL_NAME}.sha256" \
    "${OCI_PAR_URL%/}/${DEST_PATH}.sha256"

  echo "OCI staging upload completed."
else
  echo "OCI_PAR_URL is not set; tarball and checksum remain in ${OUT_DIR}."
fi

echo "============================================================"
echo "OnlyOffice tarball build completed."
echo "============================================================"
