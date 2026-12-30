#!/usr/bin/env bash
set -euo pipefail

# Usage: build_onlyoffice_tarball.sh [version] [target_os] [architecture] [server_branch]

if [[ -f release.env ]]; then
  # shellcheck disable=SC1091
  source release.env
fi

VERSION="${1:-${ONLYOFFICE_VERSION:-}}"
TARGET_OS="${2:-u14}"
ARCH="${3:-linux_64}"
SERVER_BRANCH="${4:-${ZIMBRA_SERVER_BRANCH:-}}"

if [[ -z "$VERSION" ]]; then
  echo "onlyoffice-build: ERROR: version is missing, set ONLYOFFICE_VERSION in release.env" >&2
  exit 1
fi
SERVER_BRANCH="${SERVER_BRANCH:-release/${VERSION}}"

if [[ ! "$VERSION" =~ ^v[0-9]+(\.[0-9]+)+$ ]]; then
  echo "onlyoffice-build: ERROR: invalid version: ${VERSION}" >&2
  exit 1
fi

if [[ ! "$TARGET_OS" =~ ^[a-zA-Z0-9._-]+$ ]]; then
  echo "onlyoffice-build: ERROR: invalid target OS: ${TARGET_OS}" >&2
  exit 1
fi

if [[ "$ARCH" != "linux_64" ]]; then
  echo "onlyoffice-build: ERROR: only linux_64 is supported, got: ${ARCH}" >&2
  exit 1
fi

if ! git check-ref-format --branch "$SERVER_BRANCH" >/dev/null 2>&1; then
  echo "onlyoffice-build: ERROR: invalid server branch: ${SERVER_BRANCH}" >&2
  exit 1
fi

for cmd in git docker python3 tar sha256sum awk tee tail grep curl; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "onlyoffice-build: ERROR: required command not found: ${cmd}" >&2
    exit 1
  }
done

: "${OCI_PAR_URL:?onlyoffice-build: OCI_PAR_URL is required to upload the tarball}"
: "${CIRCLE_BRANCH:?onlyoffice-build: CIRCLE_BRANCH is required to upload the tarball}"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="${REPO_DIR}/build/dist_tarball"
TARBALL_NAME="zimbra-onlyoffice-${VERSION}.tar.gz"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/onlyoffice-build.XXXXXX")"
BUILD_TOOLS_DIR="${BUILD_DIR}/build_tools"
SERVER_DIR="${BUILD_DIR}/server"
BUILD_LOG="${BUILD_DIR}/compile.log"
PHASE_FILE="${BUILD_DIR}/latest-phase.txt"
SOURCE_FILE="${BUILD_DIR}/latest-source.txt"
IMAGE_NAME="zimbra-onlyoffice-builder:${VERSION#v}"
CONTAINER_NAME="zimbra-onlyoffice-build-${CIRCLE_BUILD_NUM:-$$}"
HEARTBEAT_PID=""

# Disk metrics for a local OCI VM run.
DISK_MONITOR_PID=""
DISK_METRICS_FILE="${BUILD_DIR}/disk-usage.tsv"
DISK_PATHS=("$BUILD_DIR" "$REPO_DIR")

if [[ -z "${DOCKER_HOST:-}" || "${DOCKER_HOST:-}" == unix://* ]]; then
  DOCKER_ROOT="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
  if [[ -n "$DOCKER_ROOT" && -d "$DOCKER_ROOT" ]]; then
    DISK_PATHS+=("$DOCKER_ROOT")
  fi
fi

record_disk_usage() {
  df -Pk "${DISK_PATHS[@]}" 2>/dev/null |
    awk -v ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
      NR > 1 && !seen[$1]++ {
        print ts, $1, $2, $3, $4
      }
    ' | tee -a "$DISK_METRICS_FILE" || true
}

disk_monitor() {
  while true; do
    sleep 60
    record_disk_usage
  done
}

stop_disk_monitor() {
  if [[ -n "$DISK_MONITOR_PID" ]]; then
    kill "$DISK_MONITOR_PID" 2>/dev/null || true
    wait "$DISK_MONITOR_PID" 2>/dev/null || true
  fi
  record_disk_usage
  echo "=== Peak disk usage summary ==="
  if [[ -f "$DISK_METRICS_FILE" ]]; then
    awk '
      !seen[$2]++ {
        start[$2] = $5
        minimum[$2] = $5
      }
      $5 < minimum[$2] {
        minimum[$2] = $5
      }
      END {
        for (fs in start) {
          printf "Filesystem: %s\n", fs
          printf "Start free: %.2f GiB\n", start[fs]/1048576
          printf "Minimum free: %.2f GiB\n", minimum[fs]/1048576
          printf "Peak additional usage: %.2f GiB\n", (start[fs]-minimum[fs])/1048576
        }
      }
    ' "$DISK_METRICS_FILE"
  fi
}


cleanup() {
  stop_disk_monitor || true
  [[ -n "$HEARTBEAT_PID" ]] && kill "$HEARTBEAT_PID" 2>/dev/null || true
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  docker image rm "$IMAGE_NAME" >/dev/null 2>&1 || true
  rm -rf "$BUILD_DIR"
}
trap cleanup EXIT

echo "=== Initial disk usage ==="
record_disk_usage
disk_monitor &
DISK_MONITOR_PID=$!

if [[ ! -d "${REPO_DIR}/bin" ]]; then
  echo "onlyoffice-build: ERROR: bin/ not found, run from the zm-onlyoffice repository" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"

echo "onlyoffice-build: version=${VERSION} server_branch=${SERVER_BRANCH} target_os=${TARGET_OS} arch=${ARCH}"

SERVER_COMMIT_EXPECTED="$(
  git ls-remote https://github.com/Zimbra/zm-onlyoffice.git \
    "refs/heads/${SERVER_BRANCH}" | awk '{print $1}'
)"
if [[ -z "$SERVER_COMMIT_EXPECTED" ]]; then
  echo "onlyoffice-build: ERROR: server branch not found: ${SERVER_BRANCH}" >&2
  exit 1
fi

git clone --depth 1 --branch "$VERSION" \
  https://github.com/ONLYOFFICE/build_tools.git "$BUILD_TOOLS_DIR"
echo "onlyoffice-build: build_tools commit=$(git -C "$BUILD_TOOLS_DIR" rev-parse HEAD)"

git clone --depth 1 --no-tags --single-branch --branch "$SERVER_BRANCH" \
  https://github.com/Zimbra/zm-onlyoffice.git "$SERVER_DIR"

SERVER_COMMIT_ACTUAL="$(git -C "$SERVER_DIR" rev-parse HEAD)"
if [[ "$SERVER_COMMIT_ACTUAL" != "$SERVER_COMMIT_EXPECTED" ]]; then
  echo "onlyoffice-build: ERROR: server commit changed during checkout" >&2
  echo "onlyoffice-build: expected=${SERVER_COMMIT_EXPECTED} actual=${SERVER_COMMIT_ACTUAL}" >&2
  exit 1
fi
echo "onlyoffice-build: server commit=${SERVER_COMMIT_ACTUAL}"

# Compatibility patches, applied only to the temporary build_tools checkout.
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
    raise SystemExit(f"ERROR: expected one checkout line in {path}")

path.write_text(text.replace(old, new, 1))
PY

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
    raise SystemExit(f"ERROR: expected one ICU fetch line in {path}")

path.write_text(text.replace(old, new, 1))
PY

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
        raise SystemExit(f"ERROR: found {count} matches for a V8 command in {path}")
    if count == 1:
        text = text.replace(old, new, 1)

path.write_text(text)
PY

# Builder image: pinned git, ninja and node, plus the pkg-fetch Node 14 binary cache.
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
    raise SystemExit(f"ERROR: expected one prerequisite block in {path}")
text = text.replace(old, new, 1)

needle = "WORKDIR /build_tools"
seed = '''ENV PKG_CACHE_PATH=/root/.pkg-cache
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
    chmod 0755 "$cache_file"

WORKDIR /build_tools'''

if text.count(needle) != 1:
    raise SystemExit(f"ERROR: expected one WORKDIR line in {path}")

path.write_text(text.replace(needle, seed, 1))
PY

echo "onlyoffice-build: building builder image"
docker build --pull -t "$IMAGE_NAME" "$BUILD_TOOLS_DIR"

check_min_version() {
  local name="$1" command="$2" minimum="$3" version
  version="$(docker run --rm "$IMAGE_NAME" bash -lc "$command")"
  if ! docker run --rm "$IMAGE_NAME" dpkg --compare-versions "$version" ge "$minimum"; then
    echo "onlyoffice-build: ERROR: builder ${name} ${version} is older than ${minimum}" >&2
    exit 1
  fi
  echo "onlyoffice-build: builder ${name} version=${version}"
}

check_min_version git "git --version | awk '{print \$3}'" 2.46.0
check_min_version ninja "ninja --version" 1.7.2

docker run -d --name "$CONTAINER_NAME" "$IMAGE_NAME" tail -f /dev/null >/dev/null
docker exec "$CONTAINER_NAME" mkdir -p /server
docker cp "${SERVER_DIR}/." "${CONTAINER_NAME}:/server/"
docker exec "$CONTAINER_NAME" git config --global --add safe.directory /server

SERVER_COMMIT_IN_CONTAINER="$(docker exec "$CONTAINER_NAME" git -C /server rev-parse HEAD)"
if [[ "$SERVER_COMMIT_IN_CONTAINER" != "$SERVER_COMMIT_EXPECTED" ]]; then
  echo "onlyoffice-build: ERROR: server commit in the container does not match" >&2
  exit 1
fi

heartbeat() {
  while true; do
    sleep 300
    echo "onlyoffice-build: still compiling at $(date +'%H:%M:%S')"
    [[ -s "$PHASE_FILE" ]] && echo "onlyoffice-build: last phase: $(tail -n 1 "$PHASE_FILE")"
    [[ -s "$SOURCE_FILE" ]] && echo "onlyoffice-build: last source: $(tail -n 1 "$SOURCE_FILE")"
  done
}
heartbeat &
HEARTBEAT_PID=$!

echo "onlyoffice-build: compiling, full log is kept in a temporary file"

if ! docker exec "$CONTAINER_NAME" bash -lc \
  "cd /build_tools/tools/linux && python3 -u ./automate.py server --branch=tags/${VERSION}" \
  2>&1 | tee "$BUILD_LOG" | awk \
    -v phase_file="$PHASE_FILE" \
    -v source_file="$SOURCE_FILE" '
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
          warnings++
          if (line ~ /[.](c|cc|cpp|cxx):[0-9]+/) save_latest(source_file, line)
          next
        }

        if (line ~ /In file included from|In instantiation of|required from here|note:/) next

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

        if (line ~ /Building CXX object|Linking CXX|^\[ *[0-9]+%\]/) {
          print "[compile] " line
          save_latest(phase_file, line)
          fflush()
          next
        }

        if (line ~ /[.](c|cc|cpp|cxx):[0-9]+/) save_latest(source_file, line)
      }
      END {
        if (warnings > 0) printf "[build] %d compiler warning lines suppressed\n", warnings
        fflush()
      }
    '; then
  echo "onlyoffice-build: ERROR: compilation failed, last log lines:" >&2
  tail -n 100 "$BUILD_LOG" >&2
  exit 1
fi

kill "$HEARTBEAT_PID" 2>/dev/null || true
HEARTBEAT_PID=""

echo "onlyoffice-build: compilation finished"
tail -n 30 "$BUILD_LOG"

SERVER_COMMIT_BUILT="$(docker exec "$CONTAINER_NAME" git -C /server rev-parse HEAD)"
if [[ "$SERVER_COMMIT_BUILT" != "$SERVER_COMMIT_EXPECTED" ]]; then
  echo "onlyoffice-build: ERROR: built server commit differs from the expected commit" >&2
  exit 1
fi

HOST_OUTPUT="${BUILD_DIR}/documentserver"
mkdir -p "$HOST_OUTPUT"
docker cp "${CONTAINER_NAME}:/build_tools/out/${ARCH}/onlyoffice/documentserver/." "$HOST_OUTPUT/"

if [[ ! -s "${HOST_OUTPUT}/server/DocService/docservice" ]]; then
  echo "onlyoffice-build: ERROR: docservice binary is missing or empty" >&2
  exit 1
fi

PACKAGE_ROOT="${BUILD_DIR}/zimbra-onlyoffice"
mkdir -p "$PACKAGE_ROOT"
cp -a "$HOST_OUTPUT" "${PACKAGE_ROOT}/documentserver"
cp -a "${REPO_DIR}/bin" "${PACKAGE_ROOT}/bin"

tar -czf "${OUT_DIR}/${TARBALL_NAME}" -C "$BUILD_DIR" zimbra-onlyoffice

tar -tzf "${OUT_DIR}/${TARBALL_NAME}" > "${BUILD_DIR}/tarball.contents"
grep -Fx 'zimbra-onlyoffice/bin/zmonlyofficeconfig' "${BUILD_DIR}/tarball.contents" >/dev/null
grep -Fx 'zimbra-onlyoffice/documentserver/server/DocService/docservice' \
  "${BUILD_DIR}/tarball.contents" >/dev/null

(cd "$OUT_DIR" && sha256sum "$TARBALL_NAME" > "${TARBALL_NAME}.sha256")
ls -lh "${OUT_DIR}/${TARBALL_NAME}"

BRANCH_KEY="$(python3 -c 'import sys, urllib.parse as u; print(u.quote(sys.argv[1], safe=""))' "$CIRCLE_BRANCH")"
DEST_PATH="Zimbra/zm-onlyoffice/${BRANCH_KEY}/${VERSION}/${TARBALL_NAME}"

echo "onlyoffice-build: uploading ${DEST_PATH}"
for file in "$TARBALL_NAME" "${TARBALL_NAME}.sha256"; do
  curl --fail --silent --show-error --path-as-is \
    --upload-file "${OUT_DIR}/${file}" "${OCI_PAR_URL%/}/Zimbra/zm-onlyoffice/${BRANCH_KEY}/${VERSION}/${file}"
done

echo "onlyoffice-build: completed"
