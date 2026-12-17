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
    LICENSE.txt|3rd-Party.txt|schema/*|branding/*|license/*|\
    scripts/build_onlyoffice_tarball.sh)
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

case "${1:-}" in
  prepare)
    BASE_REVISION="${2:-}"
    MANUAL_COMPILE="${3:-false}"
    VERSION="${4:-}"
    SERVER_BRANCH="${5:-${CIRCLE_BRANCH:-}}"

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
      echo "Decision: compile a new tarball."

      # Upload only from release branches. Feature and test branches keep
      # the tarball in the CircleCI workspace for package jobs.
      case "${CIRCLE_BRANCH:-}" in
        release/*|zimbra/release/*)
          : "${OCI_PAR_URL:?OCI_PAR_URL is required for release tarball upload}"
          echo "Release branch: OCI tarball upload is enabled."
          bash scripts/build_onlyoffice_tarball.sh \
            "$VERSION" "u14" "linux_64" "$SERVER_BRANCH"
          ;;
        *)
          echo "Non-release branch: tarball will stay in the CircleCI workspace."
          env -u OCI_PAR_URL bash scripts/build_onlyoffice_tarball.sh \
            "$VERSION" "u14" "linux_64" "$SERVER_BRANCH"
          ;;
      esac
    else
      echo "Decision: use the existing tarball."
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
      echo "No compiled tarball in workspace; using the existing tarball URL."
      make -f Makefile.build
    fi
    ;;

  *)
    echo "Usage: $0 {prepare|package}" >&2
    exit 2
    ;;
esac
