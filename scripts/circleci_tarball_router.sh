#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if [[ -f release.env ]]; then
  # shellcheck disable=SC1091
  source release.env
fi

TARGET_OS="u14"
ARCH="linux_64"

# OCI path:
# Zimbra/zm-onlyoffice/<branch>/<version>/
OCI_ROOT_DIR="Zimbra/zm-onlyoffice"

CURL_RETRY=(--retry 3 --retry-delay 5)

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
    scripts/circleci_tarball_router.sh|\
    scripts/compile_onlyoffice_on_oci_vm.sh|\
    scripts/build_onlyoffice_tarball.sh|\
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
  python3 - "$1" <<'PY'
from urllib.parse import quote
import sys
print(quote(sys.argv[1], safe=""))
PY
}

tarball_name() {
  printf 'zimbra-onlyoffice-%s.tar.gz' "$1"
}

fingerprint_name() {
  printf '%s.source_fingerprint' "$1"
}

oci_folder_url() {
  local version="$1"
  local branch_key

  : "${OCI_PAR_URL:?OCI_PAR_URL is required for OCI tarball access}"
  : "${CIRCLE_BRANCH:?CIRCLE_BRANCH is required to find the branch tarball}"

  branch_key="$(encode_branch "$CIRCLE_BRANCH")"
  printf '%s/%s/%s/%s' \
    "${OCI_PAR_URL%/}" "$OCI_ROOT_DIR" "$branch_key" "$version"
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
  local version="$1"
  local entry meta path

  {
    printf 'onlyoffice=%s target=%s arch=%s\n' \
      "$version" "$TARGET_OS" "$ARCH"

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
  local base="$1" name="$2" tmp code value=""

  tmp="$(mktemp)"
  code="$(http_download "${base}/${name}.source_fingerprint" "$tmp")"

  if [[ "$code" == "200" ]]; then
    value="$(tr -d '[:space:]' < "$tmp")"
  fi

  rm -f "$tmp"
  printf '%s' "$value"
}

reuse_oci_tarball() {
  local base="$1" name="$2" object_key="$3"
  local out="build/dist_tarball"

  rm -rf "$out"
  mkdir -p "$out"

  echo "tarball-router: reuse-source=OCI"
  echo "tarball-router: downloading-object=${object_key}"

  if [[ "$(http_download "${base}/${name}" "${out}/${name}")" != "200" ]] ||
     [[ "$(http_download "${base}/${name}.sha256" "${out}/${name}.sha256")" != "200" ]]; then
    echo "tarball-router: reuse-failed: OCI tarball or checksum download failed"
    rm -rf "$out"
    return 1
  fi

  if ! (cd "$out" && sha256sum -c "${name}.sha256"); then
    echo "tarball-router: reuse-failed: checksum mismatch"
    rm -rf "$out"
    return 1
  fi

  echo "tarball-router: checksum=OK"
  echo "tarball-router: reused-for-packaging=${out}/${name}"
}

compile_and_publish() {
  local version="$1" server_branch="$2" fingerprint="$3"
  local base name fingerprint_object

  base="$(oci_folder_url "$version")"
  name="$(tarball_name "$version")"
  fingerprint_object="$(fingerprint_name "$name")"

  echo "tarball-router: invalidating-fingerprint: ${OCI_ROOT_DIR}/$(encode_branch "$CIRCLE_BRANCH")/${version}/${fingerprint_object}"

  if ! put_text "${base}/${fingerprint_object}" "building"; then
    echo "tarball-router: ERROR: cannot write to OCI, check OCI_PAR_URL" >&2
    exit 1
  fi

  rm -rf build/dist_tarball

  echo "tarball-router: compiling: version=${version} server_branch=${server_branch}"
  bash scripts/compile_onlyoffice_on_oci_vm.sh "$version" "$server_branch"

  # The OCI VM has no PAR credentials. Publish the returned build output from
  # CircleCI into the branch/version location used by the reuse route.
  test -s "build/dist_tarball/${name}" || {
    echo "tarball-router: ERROR: compiled tarball was not returned from OCI VM" >&2
    exit 1
  }
  test -s "build/dist_tarball/${name}.sha256" || {
    echo "tarball-router: ERROR: compiled tarball checksum was not returned from OCI VM" >&2
    exit 1
  }

  echo "tarball-router: uploading-compiled-tarball=${OCI_ROOT_DIR}/$(encode_branch "$CIRCLE_BRANCH")/${version}/${name}"
  curl --fail --silent --show-error "${CURL_RETRY[@]}" --path-as-is \
    --upload-file "build/dist_tarball/${name}" "${base}/${name}"
  curl --fail --silent --show-error "${CURL_RETRY[@]}" --path-as-is \
    --upload-file "build/dist_tarball/${name}.sha256" "${base}/${name}.sha256"
  echo "tarball-router: compiled-tarball-upload-completed"

  if [[ "$server_branch" == "$CIRCLE_BRANCH" ]]; then
    if ! put_text "${base}/${fingerprint_object}" "$fingerprint"; then
      echo "tarball-router: ERROR: could not save source fingerprint to OCI" >&2
      exit 1
    fi

    echo "tarball-router: fingerprint-saved: ${fingerprint}"
    echo "tarball-router: fingerprint-object=${fingerprint_object}"
  else
    echo "tarball-router: fingerprint-skipped: server branch differs from pipeline branch"
  fi
}

resolve_version() {
  VERSION="${1:-${ONLYOFFICE_VERSION:-}}"

  if [[ -z "$VERSION" ]]; then
    echo "tarball-router: ERROR: OnlyOffice version is missing; set ONLYOFFICE_VERSION in release.env or provide an override." >&2
    exit 1
  fi

  if [[ ! "$VERSION" =~ ^v[0-9]+(\.[0-9]+)+$ ]]; then
    echo "tarball-router: ERROR: invalid OnlyOffice version: $VERSION" >&2
    exit 1
  fi
}

case "${1:-}" in
  prepare)
    MANUAL_COMPILE="${3:-false}"
    resolve_version "${4:-}"

    SERVER_BRANCH="${5:-}"
    SERVER_BRANCH="${SERVER_BRANCH:-${CIRCLE_BRANCH:-}}"

    if [[ "$MANUAL_COMPILE" == "true" ]]; then
      echo "tarball-router: skipped: manual compile workflow handles compilation"
      exit 0
    fi

    : "${CIRCLE_BRANCH:?CIRCLE_BRANCH is empty; cannot select a tarball.}"
    : "${OCI_PAR_URL:?OCI_PAR_URL is required to store and reuse the branch tarball}"

    BASE="$(oci_folder_url "$VERSION")"
    NAME="$(tarball_name "$VERSION")"
    BRANCH_KEY="$(encode_branch "$CIRCLE_BRANCH")"
    OBJECT_KEY="${OCI_ROOT_DIR}/${BRANCH_KEY}/${VERSION}/${NAME}"
    SOURCE_INFO_FILE="build/dist_tarball/tarball-source.txt"

    FINGERPRINT="$(source_fingerprint "$VERSION")"
    STORED="$(stored_fingerprint "$BASE" "$NAME")"

    echo "tarball-router: branch=${CIRCLE_BRANCH} version=${VERSION}"
    echo "tarball-router: oci-prefix=${OCI_ROOT_DIR}/${BRANCH_KEY}/${VERSION}/"
    echo "tarball-router: fingerprint-current=${FINGERPRINT}"
    echo "tarball-router: fingerprint-oci=${STORED:-none}"

    if [[ -n "$STORED" && "$STORED" == "$FINGERPRINT" ]]; then
      echo "tarball-router: source-status=unchanged; fingerprints match"

      if reuse_oci_tarball "$BASE" "$NAME" "$OBJECT_KEY"; then
        echo "tarball-router: decision=reuse"
        printf 'oci-reused|%s\n' "$OBJECT_KEY" > "$SOURCE_INFO_FILE"
      else
        echo "tarball-router: decision=compile; OCI reuse failed"
        compile_and_publish "$VERSION" "$SERVER_BRANCH" "$FINGERPRINT"
        printf 'compiled-this-run|%s\n' "$OBJECT_KEY" > "$SOURCE_INFO_FILE"
      fi
    else
      echo "tarball-router: source-status=changed or no stored fingerprint"
      echo "tarball-router: decision=compile"
      compile_and_publish "$VERSION" "$SERVER_BRANCH" "$FINGERPRINT"
      printf 'compiled-this-run|%s\n' "$OBJECT_KEY" > "$SOURCE_INFO_FILE"
    fi
    ;;

  compile)
    resolve_version "${2:-}"

    SERVER_BRANCH="${3:-}"
    SERVER_BRANCH="${SERVER_BRANCH:-${CIRCLE_BRANCH:-}}"

    : "${CIRCLE_BRANCH:?CIRCLE_BRANCH is empty; cannot store the tarball.}"
    : "${OCI_PAR_URL:?OCI_PAR_URL is required to store the branch tarball}"

    FINGERPRINT="$(source_fingerprint "$VERSION")"
    echo "tarball-router: decision=forced-compile"
    compile_and_publish "$VERSION" "$SERVER_BRANCH" "$FINGERPRINT"

    NAME="$(tarball_name "$VERSION")"
    BRANCH_KEY="$(encode_branch "$CIRCLE_BRANCH")"
    OBJECT_KEY="${OCI_ROOT_DIR}/${BRANCH_KEY}/${VERSION}/${NAME}"
    printf 'compiled-this-run|%s\n' "$OBJECT_KEY" \
      > "build/dist_tarball/tarball-source.txt"
    ;;

  package)
    mapfile -t TARBALLS < <(
      find build/dist_tarball -maxdepth 1 -type f \
        -name 'zimbra-onlyoffice-*.tar.gz' -print 2>/dev/null || true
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
    test -f "${SOURCE_TARBALL}.sha256" || {
      echo "tarball-router: ERROR: tarball checksum is missing" >&2
      exit 1
    }

    SOURCE_INFO_FILE="build/dist_tarball/tarball-source.txt"
    if [[ -f "$SOURCE_INFO_FILE" ]]; then
      IFS='|' read -r SOURCE_KIND SOURCE_DETAIL < "$SOURCE_INFO_FILE"

      case "$SOURCE_KIND" in
        compiled-this-run)
          echo "Using OnlyOffice tarball compiled in this CircleCI run: ${SOURCE_DETAIL}"
          ;;
        oci-reused)
          echo "Using existing OnlyOffice tarball from OCI: ${SOURCE_DETAIL}"
          ;;
        *)
          echo "Using OnlyOffice tarball; source marker is unrecognized."
          ;;
      esac
    else
      echo "Using OnlyOffice tarball; source marker was not found."
    fi

    LOCAL_DIR=".circleci-tarball-input"
    mkdir -p "$LOCAL_DIR"
    cp "$SOURCE_TARBALL" "$LOCAL_DIR/"
    cp "${SOURCE_TARBALL}.sha256" "$LOCAL_DIR/"

    LOCAL_TARBALL="$LOCAL_DIR/$(basename "$SOURCE_TARBALL")"
    echo "tarball-router: packaging: ${LOCAL_TARBALL}"
    make -f Makefile.build ONLY_OFFICE_TARBALL="$LOCAL_TARBALL"
    ;;

  *)
    echo "Usage: $0 {prepare|compile|package}" >&2
    exit 2
    ;;
esac
