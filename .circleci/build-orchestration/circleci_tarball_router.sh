#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   circleci_tarball_router.sh prepare <base_rev> <manual_compile> <version> <server_branch>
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
SOURCE_INFO_FILE="build/dist_tarball/tarball-source.txt"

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
    .circleci/build-orchestration/circleci_tarball_router.sh|\
    .circleci/build-orchestration/compile_onlyoffice_on_oci_vm.sh|\
    .circleci/build-orchestration/build_onlyoffice_tarball.sh|\
    bin/zmonlyofficeconfig|\
    bin/createdb.sql|bin/jq|bin/process_id.json|\
    .circleci/*|.github/*|.gitignore|.travis.yml|\
    Readme.md|CHANGELOG.md|3DPARTY.md|tests/*|\
    3d-party-lic-report/*|\
    SpellChecker/package.json|SpellChecker/npm-shrinkwrap.json)
      return 1
      ;;

    *)
      echo "tarball-router: unmapped-path; using safe compile route: $1"
      return 0
      ;;
  esac
}

encode_branch() {
  python3 -c 'import sys, urllib.parse as u; print(u.quote(sys.argv[1], safe=""))' "$1"
}

resolve_version() {
  VERSION="${1:-${ONLYOFFICE_VERSION:-}}"

  if [[ -z "$VERSION" ]]; then
    echo "tarball-router: ERROR: version is missing, set ONLYOFFICE_VERSION in release.env or pass an override" >&2
    exit 1
  fi

  if [[ ! "$VERSION" =~ ^v[0-9]+(\.[0-9]+)+$ ]]; then
    echo "tarball-router: ERROR: invalid version: ${VERSION}" >&2
    exit 1
  fi
}

init_oci_paths() {
  : "${CIRCLE_BRANCH:?tarball-router: CIRCLE_BRANCH is empty, cannot select a tarball}"
  : "${OCI_PAR_URL:?tarball-router: OCI_PAR_URL is required to store and reuse the tarball}"

  NAME="zimbra-onlyoffice-${VERSION}.tar.gz"
  FP_NAME="${NAME}.source_fingerprint"
  OBJECT_DIR="${OCI_ROOT_DIR}/$(encode_branch "$CIRCLE_BRANCH")/${VERSION}"
  BASE="${OCI_PAR_URL%/}/${OBJECT_DIR}"
}

http_download() {
  local code
  code="$(curl --silent "${CURL_RETRY[@]}" --location --path-as-is \
    --output "$2" --write-out '%{http_code}' "$1" 2>/dev/null || true)"
  printf '%s' "${code:-000}"
}

put_text() {
  local tmp rc=0
  tmp="$(mktemp)"
  printf '%s\n' "$2" > "$tmp"
  curl --fail --silent --show-error "${CURL_RETRY[@]}" --path-as-is \
    --upload-file "$tmp" "$1" || rc=$?
  rm -f "$tmp"
  return "$rc"
}

source_fingerprint() {
  local entry meta path

  {
    printf 'onlyoffice=%s target=%s arch=%s\n' "$VERSION" "$TARGET_OS" "$ARCH"

    while IFS= read -r -d '' entry; do
      meta="${entry%%$'\t'*}"
      path="${entry#*$'\t'}"

      if needs_new_tarball "$path"; then
        printf '%s\t%s\n' "$meta" "$path"
      fi
    done < <(git ls-files -s -z)
  } | sha256sum | awk '{print $1}'
}

stored_fingerprint() {
  local tmp value=""

  tmp="$(mktemp)"
  if [[ "$(http_download "${BASE}/${FP_NAME}" "$tmp")" == "200" ]]; then
    value="$(tr -d '[:space:]' < "$tmp")"
  fi

  rm -f "$tmp"
  printf '%s' "$value"
}

reuse_oci_tarball() {
  local out="build/dist_tarball"

  rm -rf "$out"
  mkdir -p "$out"

  echo "tarball-router: downloading ${OBJECT_DIR}/${NAME}"

  if [[ "$(http_download "${BASE}/${NAME}" "${out}/${NAME}")" != "200" ]] ||
     [[ "$(http_download "${BASE}/${NAME}.sha256" "${out}/${NAME}.sha256")" != "200" ]]; then
    echo "tarball-router: reuse failed, tarball or checksum download failed"
    rm -rf "$out"
    return 1
  fi

  if ! (cd "$out" && sha256sum -c "${NAME}.sha256"); then
    echo "tarball-router: reuse failed, checksum mismatch"
    rm -rf "$out"
    return 1
  fi
}

upload_file() {
  curl --fail --silent --show-error "${CURL_RETRY[@]}" --path-as-is \
    --upload-file "build/dist_tarball/$1" "${BASE}/$1"
}

compile_and_publish() {
  echo "tarball-router: marking source fingerprint as building"
  if ! put_text "${BASE}/${FP_NAME}" "building"; then
    echo "tarball-router: ERROR: cannot write to OCI, check OCI_PAR_URL" >&2
    exit 1
  fi

  rm -rf build/dist_tarball

  echo "tarball-router: compiling version=${VERSION} server_branch=${SERVER_BRANCH}"
  bash .circleci/build-orchestration/compile_onlyoffice_on_oci_vm.sh "$VERSION" "$SERVER_BRANCH"

  for file in "$NAME" "${NAME}.sha256"; do
    if [[ ! -s "build/dist_tarball/${file}" ]]; then
      echo "tarball-router: ERROR: ${file} was not returned from the OCI VM" >&2
      exit 1
    fi
  done

  upload_file "$NAME"
  upload_file "${NAME}.sha256"
  echo "tarball-router: tarball uploaded to ${OBJECT_DIR}"

  if [[ "$SERVER_BRANCH" == "$CIRCLE_BRANCH" ]]; then
    if ! put_text "${BASE}/${FP_NAME}" "$FINGERPRINT"; then
      echo "tarball-router: ERROR: could not save source fingerprint to OCI" >&2
      exit 1
    fi
    echo "tarball-router: fingerprint saved: ${FINGERPRINT}"
  else
    echo "tarball-router: fingerprint not saved, server branch differs from pipeline branch"
  fi
}

write_source_marker() {
  mkdir -p build/dist_tarball
  printf '%s|%s/%s\n' "$1" "$OBJECT_DIR" "$NAME" > "$SOURCE_INFO_FILE"
}

case "${1:-}" in
  prepare)
    MANUAL_COMPILE="${3:-false}"
    resolve_version "${4:-}"
    SERVER_BRANCH="${5:-${CIRCLE_BRANCH:-}}"

    if [[ "$MANUAL_COMPILE" == "true" ]]; then
      echo "tarball-router: skipped, manual compile workflow handles compilation"
      exit 0
    fi

    init_oci_paths
    FINGERPRINT="$(source_fingerprint)"
    STORED="$(stored_fingerprint)"

    echo "tarball-router: branch=${CIRCLE_BRANCH} version=${VERSION} oci-path=${OBJECT_DIR}/"
    echo "tarball-router: fingerprint current=${FINGERPRINT} oci=${STORED:-none}"

    if [[ -n "$STORED" && "$STORED" == "$FINGERPRINT" ]] && reuse_oci_tarball; then
      echo "tarball-router: decision=reuse, source unchanged"
      write_source_marker "oci-reused"
    else
      echo "tarball-router: decision=compile"
      compile_and_publish
      write_source_marker "compiled-this-run"
    fi
    ;;

  compile)
    resolve_version "${2:-}"
    SERVER_BRANCH="${3:-${CIRCLE_BRANCH:-}}"

    init_oci_paths
    FINGERPRINT="$(source_fingerprint)"

    echo "tarball-router: decision=forced-compile"
    compile_and_publish
    write_source_marker "compiled-this-run"
    ;;

  package)
    mapfile -t TARBALLS < <(
      find build/dist_tarball -maxdepth 1 -type f \
        -name 'zimbra-onlyoffice-*.tar.gz' 2>/dev/null || true
    )

    if [[ "${#TARBALLS[@]}" -gt 1 ]]; then
      echo "tarball-router: ERROR: more than one tarball found" >&2
      exit 1
    fi

    if [[ "${#TARBALLS[@]}" -ne 1 ]]; then
      echo "tarball-router: ERROR: no tarball available, run prepare first" >&2
      exit 1
    fi

    SOURCE_TARBALL="${TARBALLS[0]}"
    if [[ ! -f "${SOURCE_TARBALL}.sha256" ]]; then
      echo "tarball-router: ERROR: tarball checksum is missing" >&2
      exit 1
    fi

    if [[ -f "$SOURCE_INFO_FILE" ]]; then
      IFS='|' read -r SOURCE_KIND SOURCE_DETAIL < "$SOURCE_INFO_FILE"
      echo "tarball-router: tarball source=${SOURCE_KIND} ${SOURCE_DETAIL}"
    fi

    LOCAL_DIR=".circleci-tarball-input"
    mkdir -p "$LOCAL_DIR"
    cp "$SOURCE_TARBALL" "${SOURCE_TARBALL}.sha256" "$LOCAL_DIR/"

    echo "tarball-router: packaging ${LOCAL_DIR}/$(basename "$SOURCE_TARBALL")"
    make -f Makefile.build ONLY_OFFICE_TARBALL="${LOCAL_DIR}/$(basename "$SOURCE_TARBALL")"
    ;;

  *)
    echo "Usage: $0 {prepare|compile|package}" >&2
    exit 2
    ;;
esac
