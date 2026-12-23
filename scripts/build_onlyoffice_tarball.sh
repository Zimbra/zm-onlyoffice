#!/usr/bin/env bash
set -euo pipefail

# Build Zimbra's OnlyOffice server tarball.
# Usage: build_onlyoffice_tarball.sh [version] [target_os] [architecture] [server_branch]

if [[ -f release.env ]]; then
  # shellcheck disable=SC1091
  source release.env
fi

VERSION="${1:-${ONLYOFFICE_VERSION:-}}"
if [[ -z "$VERSION" ]]; then
  echo "ERROR: OnlyOffice version is missing; set ONLYOFFICE_VERSION in release.env or pass it as the first argument." >&2
  exit 1
fi
TARGET_OS="${2:-u14}"
ARCH="${3:-linux_64}"
SERVER_BRANCH="${4:-${ZIMBRA_SERVER_BRANCH:-}}"
if [[ -z "$SERVER_BRANCH" ]]; then
  SERVER_BRANCH="release/${VERSION}"
fi

if [[ ! "$VERSION" =~ ^v[0-9]+(\.[0-9]+)+$ ]]; then
  echo "ERROR: Invalid OnlyOffice version: $VERSION" >&2
  exit 1
fi

if [[ ! "$TARGET_OS" =~ ^[a-zA-Z0-9._-]+$ ]]; then
  echo "ERROR: Invalid target OS label: $TARGET_OS" >&2
  exit 1
fi

if [[ "$ARCH" != "linux_64" ]]; then
  echo "ERROR: This build script supports linux_64 only; got: $ARCH" >&2
  exit 1
fi

if ! git check-ref-format --branch "$SERVER_BRANCH" >/dev/null 2>&1; then
  echo "ERROR: Invalid Zimbra server branch: $SERVER_BRANCH" >&2
  exit 1
fi

for command in git docker python3 tar sha256sum awk tee tail grep; do
  if ! command -v "$command" >/dev/null 2>&1; then
    echo "ERROR: Required command not found: $command" >&2
    exit 1
  fi
done

if [[ -n "${OCI_PAR_URL:-}" ]] && ! command -v curl >/dev/null 2>&1; then
  echo "ERROR: curl is required when OCI_PAR_URL is set." >&2
  exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${REPO_DIR}/build/dist_tarball"
TARBALL_NAME="zimbra-onlyoffice-${VERSION}.tar.gz"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/onlyoffice-build.XXXXXX")"
BUILD_TOOLS_DIR="${BUILD_DIR}/build_tools"
SERVER_DIR="${BUILD_DIR}/server"
BUILD_LOG="${BUILD_DIR}/compile.log"
BUILD_PHASE_FILE="${BUILD_DIR}/latest-phase.txt"
BUILD_SOURCE_FILE="${BUILD_DIR}/latest-source.txt"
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

if [[ ! -d "${REPO_DIR}/bin" ]]; then
  echo "ERROR: Run this script from the zm-onlyoffice repository root; bin/ is missing." >&2
  exit 1
fi

mkdir -p "$OUT_DIR"

echo "============================================================"
echo "Building Zimbra OnlyOffice tarball"
echo "Version       : ${VERSION}"
echo "Server branch : ${SERVER_BRANCH}"
echo "Target OS     : ${TARGET_OS}"
echo "Architecture  : ${ARCH}"
echo "============================================================"

# Record the Zimbra release commit before cloning, then verify the checkout.
SERVER_COMMIT_EXPECTED="$(
  git ls-remote https://github.com/Zimbra/zm-onlyoffice.git \
    "refs/heads/${SERVER_BRANCH}" | awk '{print $1}'
)"

if [[ -z "$SERVER_COMMIT_EXPECTED" ]]; then
  echo "ERROR: Zimbra branch ${SERVER_BRANCH} was not found." >&2
  exit 1
fi

echo "Expected Zimbra source commit: ${SERVER_COMMIT_EXPECTED}"

echo "Cloning ONLYOFFICE/build_tools at ${VERSION}..."
git clone --depth 1 --branch "$VERSION" \
  https://github.com/ONLYOFFICE/build_tools.git "$BUILD_TOOLS_DIR"

echo "ONLYOFFICE/build_tools commit: $(git -C "$BUILD_TOOLS_DIR" rev-parse HEAD)"

git clone --depth 1 --no-tags --single-branch \
  --branch "$SERVER_BRANCH" \
  https://github.com/Zimbra/zm-onlyoffice.git "$SERVER_DIR"

SERVER_COMMIT_ACTUAL="$(git -C "$SERVER_DIR" rev-parse HEAD)"
if [[ "$SERVER_COMMIT_ACTUAL" != "$SERVER_COMMIT_EXPECTED" ]]; then
  echo "ERROR: Zimbra source commit changed during checkout." >&2
  echo "Expected: ${SERVER_COMMIT_EXPECTED}" >&2
  echo "Actual:   ${SERVER_COMMIT_ACTUAL}" >&2
  exit 1
fi

echo "Checked out Zimbra server commit: ${SERVER_COMMIT_ACTUAL}"

# Apply compatibility fixes only to the temporary build_tools checkout.
python3 - "$BUILD_TOOLS_DIR/scripts/base.py" "$SERVER_BRANCH" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
server_branch = sys.argv[2]
text = path.read_text()

old = 'retCheckout = cmd("git", ["checkout", "-f", config.option("branch")], True)'
new = f'''branch = config.option("branch")
    if repo == "server":
      branch = {server_branch!r}
    retCheckout = cmd("git", ["checkout", "-f", branch], True)'''

if text.count(old) != 1:
    raise SystemExit(f"ERROR: Expected one checkout line in {path}; stopped.")

path.write_text(text.replace(old, new, 1))
print(f"Patched temporary build_tools file: {path}")
PY

# Replace the ICU SVN export with a shallow clone of the matching ICU tag.
python3 - "$BUILD_TOOLS_DIR/scripts/core_common/modules/icu.py" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()

old = 'base.cmd("svn", ["export", "https://github.com/unicode-org/icu/tags/release-" + icu_major + "-" + icu_minor + "/icu4c", "./icu", "--non-interactive", "--trust-server-cert"])'
new = '''base.cmd("git", ["clone", "--depth", "1", "--branch",
                   "release-" + icu_major + "-" + icu_minor,
                   "https://github.com/unicode-org/icu.git", "./icu2"])
  base.copy_dir("./icu2/icu4c", "./icu")
  base.delete_dir_with_access_error("./icu2")'''

if text.count(old) != 1:
    raise SystemExit(f"ERROR: Expected one ICU SVN fetch line in {path}; stopped.")

path.write_text(text.replace(old, new, 1))
print(f"Patched temporary ICU fetch: {path}")
PY

# Use absolute depot_tools paths in this build_tools version.
python3 - "$BUILD_TOOLS_DIR/scripts/core_common/modules/v8_89.py" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()

replacements = {
    'base.cmd("./depot_tools/fetch", ["v8"], True)':
    'base.cmd(os.path.join(base_dir, "depot_tools", "fetch"), ["v8"], True)',
    'base.cmd("./depot_tools/gclient", ["sync", "-r", v8_branch_version], True)':
    'base.cmd(os.path.join(base_dir, "depot_tools", "gclient"), ["sync", "-r", v8_branch_version], True)',
}

for old, new in replacements.items():
    count = text.count(old)
    if count > 1:
        raise SystemExit(f"ERROR: Found {count} matching V8 commands in {path}; stopped.")
    if count == 1:
        text = text.replace(old, new, 1)

path.write_text(text)
print(f"Patched temporary V8 depot_tools paths: {path}")
PY

# Install the pinned builder tools in the temporary Ubuntu 16.04 image.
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
                       pkg-config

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

if text.count(old) != 1:
    raise SystemExit(f"ERROR: Expected one builder prerequisite block in {path}; stopped.")

path.write_text(text.replace(old, new, 1))
print(f"Patched temporary build_tools Dockerfile: {path}")
PY

# Seed pkg-fetch's Node 14.20.0 Linux x64 base binary in the cache location
# used by pkg 5.8.1. This avoids the source-build fallback that failed in the
# previous run inside pkg-fetch's progress logger.
python3 - "$BUILD_TOOLS_DIR/Dockerfile" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()
needle = "WORKDIR /build_tools"
replacement = '''ENV PKG_CACHE_PATH=/root/.pkg-cache
RUN set -eux; \\
    pkg_fetch_version=3.4; \\
    node_version=14.20.0; \\
    node_sha256=f3149f4772c6bc41180017d325e27b1465213acd684164e26fbc64e1f2f97dcf; \\
    cache_dir="${PKG_CACHE_PATH}/v${pkg_fetch_version}"; \\
    cache_file="${cache_dir}/fetched-v${node_version}-linux-x64"; \\
    mkdir -p "$cache_dir"; \\
    curl -fsSL --retry 3 \\
      "https://github.com/vercel/pkg-fetch/releases/download/v${pkg_fetch_version}/node-v${node_version}-linux-x64" \\
      -o "$cache_file"; \\
    echo "${node_sha256}  ${cache_file}" | sha256sum -c -; \\
    chmod 0755 "$cache_file"; \\
    echo "Seeded pkg-fetch Node ${node_version} Linux x64 binary cache"

WORKDIR /build_tools'''

if text.count(needle) != 1:
    raise SystemExit(f"ERROR: Expected one WORKDIR line in {path}; stopped.")

path.write_text(text.replace(needle, replacement, 1))
print(f"Seeded pkg-fetch Node 14 base binary in temporary Dockerfile: {path}")
PY

echo "Building the OnlyOffice builder image..."
docker build --pull -t "$IMAGE_NAME" "$BUILD_TOOLS_DIR"

BUILDER_GIT_VERSION="$(
  docker run --rm "$IMAGE_NAME" bash -lc "git --version | awk '{print \$3}'"
)"
if ! docker run --rm "$IMAGE_NAME" \
  dpkg --compare-versions "$BUILDER_GIT_VERSION" ge 2.46.0; then
  echo "ERROR: Builder Git is too old: ${BUILDER_GIT_VERSION}" >&2
  exit 1
fi

BUILDER_NINJA_VERSION="$(
  docker run --rm "$IMAGE_NAME" bash -lc "ninja --version"
)"
if ! docker run --rm "$IMAGE_NAME" \
  dpkg --compare-versions "$BUILDER_NINJA_VERSION" ge 1.7.2; then
  echo "ERROR: Builder Ninja is too old: ${BUILDER_NINJA_VERSION}" >&2
  exit 1
fi

echo "Builder Git version   : ${BUILDER_GIT_VERSION}"
echo "Builder Ninja version : ${BUILDER_NINJA_VERSION}"

# Copy the Zimbra checkout into the build container.
docker run -d \
  --name "$CONTAINER_NAME" \
  "$IMAGE_NAME" \
  tail -f /dev/null >/dev/null

docker exec "$CONTAINER_NAME" mkdir -p /server
docker cp "${SERVER_DIR}/." "${CONTAINER_NAME}:/server/"
docker exec "$CONTAINER_NAME" git config --global --add safe.directory /server

SERVER_COMMIT_IN_CONTAINER="$(
  docker exec "$CONTAINER_NAME" git -C /server rev-parse HEAD
)"
if [[ "$SERVER_COMMIT_IN_CONTAINER" != "$SERVER_COMMIT_EXPECTED" ]]; then
  echo "ERROR: Zimbra source commit in the build container does not match." >&2
  exit 1
fi

heartbeat() {
  while true; do
    sleep 300
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] OnlyOffice compilation is still running."
    if [[ -s "$BUILD_PHASE_FILE" ]]; then
      echo "  Latest build activity: $(tail -n 1 "$BUILD_PHASE_FILE")"
    fi
    if [[ -s "$BUILD_SOURCE_FILE" ]]; then
      echo "  Latest C/C++ source seen: $(tail -n 1 "$BUILD_SOURCE_FILE")"
    fi
  done
}
heartbeat &
HEARTBEAT_PID=$!

echo "Compiling OnlyOffice; build phases will stream here and warning-heavy output will be kept in a temporary log."

if ! docker exec "$CONTAINER_NAME" bash -lc \
  "cd /build_tools/tools/linux && python3 -u ./automate.py server --branch=tags/${VERSION}" \
  2>&1 | tee "$BUILD_LOG" | awk \
    -v phase_file="$BUILD_PHASE_FILE" \
    -v source_file="$BUILD_SOURCE_FILE" '
      function save_latest(path, value) {
        if (length(value) > 220) value = substr(value, 1, 217) "..."
        print value > path
        close(path)
      }
      {
        line = $0

        if (line ~ /(fatal error:|error:|ERROR:|FAILED:)/) {
          print "[build error] " line
          fflush()
          next
        }

        if (line ~ /warning:/) {
          warning_count++
          if (line ~ /[.](c|cc|cpp|cxx):[0-9]+/)
            save_latest(source_file, line)
          next
        }

        if (line ~ /In file included from|In instantiation of|required from here|note:/)
          next

        if (index(line, "[git] update:") == 1 ||
            index(line, "[fetch & build]:") == 1 ||
            line ~ /^BUILD_PLATFORM:/ ||
            line ~ /^build (branch|modules):/ ||
            line ~ /^make file:/ ||
            line ~ /^install (dependencies|qt)/ ||
            line ~ /^gn gen / ||
            line ~ /branch does not exist|switching to master/ ||
            line == "OK") {
          print "[build] " line
          save_latest(phase_file, line)
          fflush()
          next
        }

        if (line ~ /Building CXX object|Linking CXX|[0-9]+%/) {
          print "[compile] " line
          save_latest(phase_file, line)
          fflush()
          next
        }

        if (line ~ /[.](c|cc|cpp|cxx):[0-9]+/)
          save_latest(source_file, line)
      }
      END {
        if (warning_count > 0)
          printf "[build] Suppressed %d compiler warning lines; full log was captured temporarily.\n", warning_count
        fflush()
      }
    '; then
  echo "ERROR: OnlyOffice compilation failed. Last build log lines:" >&2
  tail -n 100 "$BUILD_LOG" >&2
  exit 1
fi

kill "$HEARTBEAT_PID" 2>/dev/null || true
HEARTBEAT_PID=""

echo "Compilation finished. Last build log lines:"
tail -n 30 "$BUILD_LOG"

SERVER_COMMIT_BUILT="$(
  docker exec "$CONTAINER_NAME" git -C /server rev-parse HEAD
)"
if [[ "$SERVER_COMMIT_BUILT" != "$SERVER_COMMIT_EXPECTED" ]]; then
  echo "ERROR: Built server commit differs from the expected Zimbra release commit." >&2
  exit 1
fi

CONTAINER_OUTPUT="/build_tools/out/${ARCH}/onlyoffice/documentserver"
HOST_OUTPUT="${BUILD_DIR}/documentserver"

mkdir -p "$HOST_OUTPUT"
docker cp "${CONTAINER_NAME}:${CONTAINER_OUTPUT}/." "$HOST_OUTPUT/"

if [[ ! -s "${HOST_OUTPUT}/server/DocService/docservice" ]]; then
  echo "ERROR: Compiled DocService binary is missing or empty." >&2
  exit 1
fi

# Package layout expected by Makefile.build.
PACKAGE_ROOT="${BUILD_DIR}/zimbra-onlyoffice"
mkdir -p "$PACKAGE_ROOT"
cp -a "$HOST_OUTPUT" "${PACKAGE_ROOT}/documentserver"
cp -a "${REPO_DIR}/bin" "${PACKAGE_ROOT}/bin"

tar -czf "${OUT_DIR}/${TARBALL_NAME}" \
  -C "$BUILD_DIR" zimbra-onlyoffice

# Verify the archive before publishing it as an artifact.
ARCHIVE_LIST="${BUILD_DIR}/tarball.contents"
tar -tzf "${OUT_DIR}/${TARBALL_NAME}" > "$ARCHIVE_LIST"
grep -Fx 'zimbra-onlyoffice/bin/zmonlyofficeconfig' "$ARCHIVE_LIST" >/dev/null
grep -Fx 'zimbra-onlyoffice/documentserver/server/DocService/docservice' \
  "$ARCHIVE_LIST" >/dev/null
(
  cd "$OUT_DIR"
  sha256sum "$TARBALL_NAME" > "${TARBALL_NAME}.sha256"
)

echo "Generated tarball:"
ls -lh "${OUT_DIR}/${TARBALL_NAME}" "${OUT_DIR}/${TARBALL_NAME}.sha256"

# Upload the branch/version tarball to OCI for later pipeline reuse.
if [[ -n "${OCI_PAR_URL:-}" ]]; then
  : "${CIRCLE_BRANCH:?CIRCLE_BRANCH is required for OCI tarball upload}"
  BRANCH_KEY="$(
    python3 - "$CIRCLE_BRANCH" <<'PY'
from urllib.parse import quote
import sys
print(quote(sys.argv[1], safe=""))
PY
  )"

  DEST_PATH="Zimbra/zm-onlyoffice/${BRANCH_KEY}/${VERSION}/${TARBALL_NAME}"
  echo "Uploading branch tarball to OCI: ${DEST_PATH}"
  curl --fail --silent --show-error --path-as-is \
    --upload-file "${OUT_DIR}/${TARBALL_NAME}" \
    "${OCI_PAR_URL%/}/${DEST_PATH}"

  curl --fail --silent --show-error --path-as-is \
    --upload-file "${OUT_DIR}/${TARBALL_NAME}.sha256" \
    "${OCI_PAR_URL%/}/${DEST_PATH}.sha256"

  echo "OCI branch tarball upload completed."
else
  echo "ERROR: OCI_PAR_URL is required to persist branch tarballs for later reuse." >&2
  exit 1
fi

echo "============================================================"
echo "OnlyOffice tarball build completed."
echo "============================================================"
