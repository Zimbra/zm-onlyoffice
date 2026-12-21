#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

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
    bin/zmonlyofficeconfig|\
    bin/createdb.sql|bin/jq|bin/process_id.json|\
    .circleci/*|.github/*|.gitignore|.travis.yml|\
    Readme.md|CHANGELOG.md|3DPARTY.md|tests/*|\
    3d-party-lic-report/*|\
    SpellChecker/package.json|SpellChecker/npm-shrinkwrap.json)
      return 1
      ;;

    *)
      echo "Unmapped path; using the safe new-tarball route: $1"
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

oci_object_url() {
  local version="$1"
  local branch="$2"
  local branch_key
  local name

  : "${OCI_PAR_URL:?OCI_PAR_URL is required for OCI tarball access}"

  branch_key="$(encode_branch "$branch")"
  name="$(tarball_name "$version")"

  printf '%s/Zimbra/zm-onlyoffice/tarballs/branches/%s/%s/%s' \
    "${OCI_PAR_URL%/}" "$branch_key" "$version" "$name"
}

download_tarball() {
  local version="$1"
  local branch="$2"
  local url="$3"
  local output_dir="build/dist_tarball"
  local name
  local tarball
  local checksum

  name="$(tarball_name "$version")"
  tarball="${output_dir}/${name}"
  checksum="${tarball}.sha256"

  mkdir -p "$output_dir"

  echo "Downloading branch tarball from OCI: $url"
  curl --fail --silent --show-error --location --path-as-is \
    "$url" -o "$tarball"

  echo "Downloading tarball checksum from OCI."
  curl --fail --silent --show-error --location --path-as-is \
    "${url}.sha256" -o "$checksum"

  (
    cd "$output_dir"
    sha256sum -c "${name}.sha256"
  )

  echo "Reusing OCI tarball for branch ${branch}: ${tarball}"
}

case "${1:-}" in
  prepare)
    BASE_REVISION="${2:-}"
    MANUAL_COMPILE="${3:-false}"
    VERSION="${4:-}"
    SERVER_BRANCH="${5:-${CIRCLE_BRANCH:-}}"

    if [[ -z "$VERSION" ]]; then
      echo "ERROR: OnlyOffice version is required." >&2
      exit 1
    fi

    if [[ -z "$SERVER_BRANCH" ]]; then
      echo "ERROR: CircleCI branch is empty; cannot select a tarball." >&2
      exit 1
    fi

    if [[ "$MANUAL_COMPILE" == "true" ]]; then
      echo "Manual compile workflow will handle compilation."
      exit 0
    fi

    COMPILE=false

    if [[ -z "$BASE_REVISION" ]] || \
       ! git cat-file -e "${BASE_REVISION}^{commit}" 2>/dev/null; then
      echo "No usable base commit; using the safe new-tarball route."
      COMPILE=true
    else
      while IFS= read -r path; do
        [[ -z "$path" ]] && continue
        if needs_new_tarball "$path"; then
          COMPILE=true
        fi
      done < <(git diff --name-only "$BASE_REVISION" HEAD)
    fi

    if [[ "$COMPILE" == "true" ]]; then
      echo "Decision: compile a new tarball for branch ${SERVER_BRANCH}."
      : "${OCI_PAR_URL:?OCI_PAR_URL is required to store the branch tarball}"

      bash scripts/build_onlyoffice_tarball.sh \
        "$VERSION" "u14" "linux_64" "$SERVER_BRANCH"
    else
      echo "Decision: reuse the latest tarball for branch ${SERVER_BRANCH}."
      URL="$(oci_object_url "$VERSION" "$SERVER_BRANCH")"
      download_tarball "$VERSION" "$SERVER_BRANCH" "$URL"
    fi
    ;;

  package)
    mapfile -t TARBALLS < <(
      find build/dist_tarball -maxdepth 1 -type f \
        -name 'zimbra-onlyoffice-*.tar.gz' -print 2>/dev/null || true
    )

    if [[ "${#TARBALLS[@]}" -gt 1 ]]; then
      echo "ERROR: More than one compiled tarball found." >&2
      exit 1
    fi

    if [[ "${#TARBALLS[@]}" -eq 1 ]]; then
      SOURCE_TARBALL="${TARBALLS[0]}"
      test -f "${SOURCE_TARBALL}.sha256" || {
        echo "ERROR: Compiled tarball checksum is missing." >&2
        exit 1
      }

      LOCAL_DIR=".circleci-tarball-input"
      mkdir -p "$LOCAL_DIR"
      cp "$SOURCE_TARBALL" "$LOCAL_DIR/"
      cp "${SOURCE_TARBALL}.sha256" "$LOCAL_DIR/"

      LOCAL_TARBALL="$LOCAL_DIR/$(basename "$SOURCE_TARBALL")"
      echo "Packaging with compiled tarball: $LOCAL_TARBALL"
      make -f Makefile.build ONLY_OFFICE_TARBALL="$LOCAL_TARBALL"
    else
      echo "ERROR: No tarball is available. Run prepare first so the branch tarball is downloaded." >&2
      exit 1
    fi
    ;;

  *)
    echo "Usage: $0 {prepare|package}" >&2
    exit 2
    ;;
esac
