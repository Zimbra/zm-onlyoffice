#!/usr/bin/env bash
set -euo pipefail

# Usage
#   circleci_tarball_router.sh prepare <base_rev> <force_compile> <version> <server_branch>
#   circleci_tarball_router.sh compile <version> <server_branch>
#   circleci_tarball_router.sh package

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
cd "$REPO_ROOT"

if [[ -f "$REPO_ROOT/release.env" ]]; then
  source "$REPO_ROOT/release.env"
fi

TARGET_OS="u14"
ARCH="linux_64"
OCI_ROOT_DIR="Zimbra/zm-onlyoffice"

CURL_RETRY=(--retry 3 --retry-delay 5)
OUTPUT_DIR="build/dist_tarball"
SOURCE_INFO_FILE="${OUTPUT_DIR}/tarball-source.txt"

resolve_version() {
  VERSION="${1:-${ONLYOFFICE_VERSION:-}}"

  if [[ -z "$VERSION" ]]; then
    echo "tarball-router: ERROR: version is missing" >&2
    exit 1
  fi

  if [[ ! "$VERSION" =~ ^v[0-9]+(\.[0-9]+)+$ ]]; then
    echo "tarball-router: ERROR: invalid version: ${VERSION}" >&2
    exit 1
  fi
}

encode_branch() {
  python3 -c \
    'import sys, urllib.parse as u; print(u.quote(sys.argv[1], safe=""))' \
    "$1"
}

init_oci_paths() {
  : "${CIRCLE_BRANCH:?tarball-router: CIRCLE_BRANCH is required}"
  : "${OCI_PAR_URL:?tarball-router: OCI_PAR_URL is required}"

  NAME="zimbra-onlyoffice-${VERSION}.tar.gz"
  FP_NAME="${NAME}.source_fingerprint"

  OBJECT_DIR="${OCI_ROOT_DIR}/$(encode_branch "$CIRCLE_BRANCH")/${VERSION}"
  BASE="${OCI_PAR_URL%/}/${OBJECT_DIR}"
}

http_download() {
  curl --silent "${CURL_RETRY[@]}" --location --path-as-is \
    --output "$2" --write-out '%{http_code}' "$1" 2>/dev/null
}

# Return 44 only when the tarball is missing.
reuse_oci_tarball() {
  local tarball="${OUTPUT_DIR}/${NAME}"
  local checksum="${tarball}.sha256"
  local code

  mkdir -p "$OUTPUT_DIR" || return 1

  if ! code="$(http_download "${BASE}/${NAME}" "$tarball")"; then
    rm -f "$tarball"
    echo "tarball-router: ERROR: tarball request failed" >&2
    return 1
  fi

  if [[ "$code" == "404" ]]; then
    rm -f "$tarball"
    return 44
  fi

  if [[ "$code" != "200" ]]; then
    rm -f "$tarball"
    echo "tarball-router: ERROR: tarball download HTTP ${code}" >&2
    return 1
  fi

  if ! code="$(http_download "${BASE}/${NAME}.sha256" "$checksum")"; then
    rm -f "$tarball" "$checksum"
    echo "tarball-router: ERROR: checksum request failed" >&2
    return 1
  fi

  if [[ "$code" != "200" ]]; then
    rm -f "$tarball" "$checksum"
    echo "tarball-router: ERROR: checksum download HTTP ${code}" >&2
    return 1
  fi

  if ! (cd "$OUTPUT_DIR" && sha256sum -c "${NAME}.sha256"); then
    rm -f "$tarball" "$checksum"
    echo "tarball-router: ERROR: checksum mismatch" >&2
    return 1
  fi
}

upload_file() {
  curl --fail --silent --show-error \
    "${CURL_RETRY[@]}" --path-as-is \
    --upload-file "${OUTPUT_DIR}/$1" \
    "${BASE}/$1"
}

put_text() {
  local tmp rc=0
  tmp="$(mktemp)" || return 1

  printf '%s\n' "$2" > "$tmp"

  curl --fail --silent --show-error \
    "${CURL_RETRY[@]}" --path-as-is \
    --upload-file "$tmp" "$1" || rc=$?

  rm -f "$tmp"
  return "$rc"
}

write_source_marker() {
  mkdir -p "$OUTPUT_DIR"

  printf '%s|%s/%s\n' \
    "$1" "$OBJECT_DIR" "$NAME" > "$SOURCE_INFO_FILE"
}

# Only changes that affect the tarball should trigger compilation.
needs_new_tarball() {
  case "$1" in
    Makefile|Gruntfile.js|package.json|npm-shrinkwrap.json|\
    Common/package.json|Common/npm-shrinkwrap.json|\
    DocService/package.json|DocService/npm-shrinkwrap.json|\
    FileConverter/package.json|FileConverter/npm-shrinkwrap.json|\
    Metrics/package.json|Metrics/npm-shrinkwrap.json|\
    */sources/*.js|\
    Common/config/*.json|Common/config/log4js/*.json|\
    DocService/public/healthcheck.docx|\
    FileConverter/bin/DoctRenderer.config|\
    Metrics/config/config.js|\
    LICENSE.txt|3rd-Party.txt|schema/*|branding/*|license/*)
      return 0
      ;;

    Makefile.build|pkg-build.pl|\
    scripts/preinst.sh|scripts/postinst.sh|\
    .circleci/*|.github/*|.gitignore|.travis.yml|\
    bin/zmonlyofficeconfig|bin/createdb.sql|bin/jq|bin/process_id.json|\
    Readme.md|CHANGELOG.md|3DPARTY.md|tests/*|\
    3d-party-lic-report/*|\
    SpellChecker/package.json|SpellChecker/npm-shrinkwrap.json)
      return 1
      ;;

    *)
      return 0
      ;;
  esac
}

# Generate a fingerprint from tracked, build-relevant source files.
source_fingerprint() {
  local entry meta path

  {
    printf 'onlyoffice=%s target=%s arch=%s\n' \
      "$VERSION" "$TARGET_OS" "$ARCH"

    git ls-files -s -z | while IFS= read -r -d '' entry; do
      meta="${entry%%$'\t'*}"
      path="${entry#*$'\t'}"

      if needs_new_tarball "$path"; then
        printf '%s\t%s\n' "$meta" "$path"
      fi
    done
  } | sha256sum | awk '{print $1}'
}

# Return 0 for a match, 44 for missing, 45 for changed.
# Other errors must stop the build.
check_source_fingerprint() {
  local current stored tmp code
  current="$(source_fingerprint)" || return 1

  tmp="$(mktemp)" || return 1

  if ! code="$(http_download "${BASE}/${FP_NAME}" "$tmp")"; then
    rm -f "$tmp"
    echo "tarball-router: ERROR: fingerprint request failed" >&2
    return 1
  fi

  if [[ "$code" == "404" ]]; then
    rm -f "$tmp"
    return 44
  fi

  if [[ "$code" != "200" ]]; then
    rm -f "$tmp"
    echo "tarball-router: ERROR: fingerprint download HTTP ${code}" >&2
    return 1
  fi

  stored="$(cat "$tmp")"
  rm -f "$tmp"

  if [[ "$current" != "$stored" ]]; then
    return 45
  fi

  return 0
}

compile_and_publish() {
  local file fingerprint

  # The local checkout represents the selected server branch only
  # when SERVER_BRANCH and CIRCLE_BRANCH are the same.
  if [[ "$SERVER_BRANCH" == "$CIRCLE_BRANCH" ]]; then
    fingerprint="$(source_fingerprint)"
  else
    fingerprint="untracked"
  fi

  # Mark the artifact as incomplete before compilation.
  # This prevents reuse of an old fingerprint after a failed build.
  put_text "${BASE}/${FP_NAME}" "building"

  echo "tarball-router: compiling version=${VERSION} server_branch=${SERVER_BRANCH}"

  mkdir -p "$OUTPUT_DIR"

  bash .circleci/build-orchestration/compile_onlyoffice_on_oci_vm.sh \
    "$VERSION" "$SERVER_BRANCH"

  for file in "$NAME" "${NAME}.sha256"; do
    if [[ ! -s "${OUTPUT_DIR}/${file}" ]]; then
      echo "tarball-router: ERROR: missing compiled file ${file}" >&2
      exit 1
    fi
  done

  (cd "$OUTPUT_DIR" && sha256sum -c "${NAME}.sha256")

  upload_file "$NAME"
  upload_file "${NAME}.sha256"

  put_text "${BASE}/${FP_NAME}" "$fingerprint"

  echo "tarball-router: tarball uploaded to ${OBJECT_DIR}"

  write_source_marker "compiled-this-run"
}

prepare_tarball() {
  local status

  if [[ "$FORCE_COMPILE" == "true" ]]; then
    echo "tarball-router: decision=forced-compile"
    compile_and_publish
    return
  fi

  if [[ "$FORCE_COMPILE" != "false" ]]; then
    echo "tarball-router: ERROR: expected true or false" >&2
    exit 2
  fi

  # A different server branch cannot be compared with the local
  # checkout, so compile instead of reusing an unverified tarball.
  if [[ "$SERVER_BRANCH" != "$CIRCLE_BRANCH" ]]; then
    echo "tarball-router: decision=compile, server branch differs"
    compile_and_publish
    return
  fi

  if check_source_fingerprint; then
    if reuse_oci_tarball; then
      echo "tarball-router: decision=reuse"
      write_source_marker "oci-reused"
      return
    else
      status=$?

      if [[ "$status" -ne 44 ]]; then
        echo "tarball-router: ERROR: unable to reuse tarball" >&2
        exit "$status"
      fi

      echo "tarball-router: decision=compile, tarball missing"
    fi
  else
    status=$?

    case "$status" in
      44)
        echo "tarball-router: decision=compile, fingerprint missing"
        ;;
      45)
        echo "tarball-router: decision=compile, source changed"
        ;;
      *)
        echo "tarball-router: ERROR: fingerprint comparison failed" >&2
        exit "$status"
        ;;
    esac
  fi

  compile_and_publish
}

case "${1:-}" in
  prepare)
    FORCE_COMPILE="${3:-false}"
    resolve_version "${4:-}"
    SERVER_BRANCH="${5:-${CIRCLE_BRANCH:-}}"

    init_oci_paths
    prepare_tarball
    ;;

  compile)
    resolve_version "${2:-}"
    SERVER_BRANCH="${3:-${CIRCLE_BRANCH:-}}"

    init_oci_paths

    echo "tarball-router: decision=forced-compile"
    compile_and_publish
    ;;

  package)
    mapfile -t TARBALLS < <(
      find "$OUTPUT_DIR" -maxdepth 1 -type f \
        -name 'zimbra-onlyoffice-*.tar.gz' 2>/dev/null || true
    )

    if [[ "${#TARBALLS[@]}" -ne 1 ]]; then
      echo "tarball-router: ERROR: expected exactly one tarball" >&2
      exit 1
    fi

    SOURCE_TARBALL="${TARBALLS[0]}"

    if [[ ! -f "${SOURCE_TARBALL}.sha256" ]]; then
      echo "tarball-router: ERROR: checksum missing" >&2
      exit 1
    fi

    if [[ -f "$SOURCE_INFO_FILE" ]]; then
      IFS='|' read -r SOURCE_KIND SOURCE_DETAIL < "$SOURCE_INFO_FILE"
      echo "tarball-router: source=${SOURCE_KIND} ${SOURCE_DETAIL}"
    fi

    LOCAL_DIR=".circleci-tarball-input"
    mkdir -p "$LOCAL_DIR"

    cp "$SOURCE_TARBALL" "${SOURCE_TARBALL}.sha256" "$LOCAL_DIR/"

    echo "tarball-router: creating package"

    make -f Makefile.build \
      ONLY_OFFICE_TARBALL="${LOCAL_DIR}/$(basename "$SOURCE_TARBALL")"
    ;;

  *)
    echo "Usage: $0 {prepare|compile|package}" >&2
    exit 2
    ;;
esac
