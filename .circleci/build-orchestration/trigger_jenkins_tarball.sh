#!/usr/bin/env bash
set -euo pipefail

# Trigger the parameterized Jenkins tarball-compilation job and wait for it.
# Required environment: JENKINS_URL, JENKINS_JOB_PATH, JENKINS_USER,
# JENKINS_API_TOKEN, CIRCLE_BRANCH, CIRCLE_SHA1 (or CIRCLE_COMMIT), CIRCLE_BUILD_NUM.
# Usage: trigger_jenkins_tarball.sh VERSION SERVER_BRANCH

VERSION="${1:?Usage: trigger_jenkins_tarball.sh VERSION SERVER_BRANCH}"
SERVER_BRANCH="${2:?Usage: trigger_jenkins_tarball.sh VERSION SERVER_BRANCH}"

: "${JENKINS_URL:?JENKINS_URL is required}"
: "${JENKINS_JOB_PATH:?JENKINS_JOB_PATH is required}"
: "${JENKINS_USER:?JENKINS_USER is required}"
: "${JENKINS_API_TOKEN:?JENKINS_API_TOKEN is required}"
: "${CIRCLE_BRANCH:?CIRCLE_BRANCH is required}"
CIRCLE_COMMIT="${CIRCLE_COMMIT:-${CIRCLE_SHA1:-}}"
: "${CIRCLE_COMMIT:?CIRCLE_SHA1 (CircleCI commit hash) is required}"
: "${CIRCLE_BUILD_NUM:?CIRCLE_BUILD_NUM is required}"

JENKINS_URL="${JENKINS_URL%/}"
JENKINS_JOB_PATH="${JENKINS_JOB_PATH#/}"
JENKINS_JOB_PATH="${JENKINS_JOB_PATH%/}"
WAIT_TIMEOUT="${JENKINS_WAIT_TIMEOUT_SECONDS:-32400}"
POLL_INTERVAL="${JENKINS_POLL_INTERVAL_SECONDS:-30}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

AUTH=(-u "${JENKINS_USER}:${JENKINS_API_TOKEN}")
QUEUE_HEADERS="${TMP_DIR}/queue.headers"
QUEUE_BODY="${TMP_DIR}/queue.body"
QUEUE_URL_FILE="${TMP_DIR}/queue.url"

echo "jenkins-trigger: requesting build for version=${VERSION} branch=${CIRCLE_BRANCH}"
HTTP_CODE="$(curl --silent --show-error --output "$QUEUE_BODY" --dump-header "$QUEUE_HEADERS" \
  --write-out '%{http_code}' "${AUTH[@]}" --request POST \
  --data-urlencode "ONLYOFFICE_VERSION=${VERSION}" \
  --data-urlencode "SERVER_BRANCH=${SERVER_BRANCH}" \
  --data-urlencode "CIRCLE_BRANCH=${CIRCLE_BRANCH}" \
  --data-urlencode "CIRCLE_COMMIT=${CIRCLE_COMMIT}" \
  --data-urlencode "CIRCLE_BUILD_NUM=${CIRCLE_BUILD_NUM}" \
  "${JENKINS_URL}/${JENKINS_JOB_PATH}/buildWithParameters")"

if [[ "$HTTP_CODE" != 201 && "$HTTP_CODE" != 202 && "$HTTP_CODE" != 302 ]]; then
  echo "jenkins-trigger: ERROR: Jenkins trigger returned HTTP ${HTTP_CODE}" >&2
  if [[ -s "$QUEUE_BODY" ]]; then
    echo "jenkins-trigger: Jenkins response (first 40 lines):" >&2
    sed -n '1,40p' "$QUEUE_BODY" >&2
  fi
  exit 1
fi

awk '/^[Ll]ocation:/ { sub(/\r$/, ""); sub(/^[^:]*:[[:space:]]*/, ""); print; exit }' \
  "$QUEUE_HEADERS" > "$QUEUE_URL_FILE"
QUEUE_URL="$(cat "$QUEUE_URL_FILE")"
if [[ -z "$QUEUE_URL" ]]; then
  echo "jenkins-trigger: ERROR: Jenkins did not return a queue URL" >&2
  exit 1
fi
if [[ "$QUEUE_URL" != http* ]]; then
  QUEUE_URL="${JENKINS_URL}/${QUEUE_URL#/}"
fi

STARTED_AT="$(date +%s)"
BUILD_URL=""
while [[ -z "$BUILD_URL" ]]; do
  if (( $(date +%s) - STARTED_AT >= WAIT_TIMEOUT )); then
    echo "jenkins-trigger: ERROR: timed out waiting for Jenkins to start the queued build" >&2
    exit 1
  fi
  QUEUE_JSON="$(curl --fail --silent --show-error "${AUTH[@]}" "${QUEUE_URL%/}/api/json")"
  BUILD_URL="$(printf '%s' "$QUEUE_JSON" | python3 -c 'import json,sys; print((json.load(sys.stdin).get("executable") or {}).get("url", ""))')"
  if [[ -z "$BUILD_URL" ]]; then
    echo "jenkins-trigger: waiting in Jenkins queue..."
    sleep "$POLL_INTERVAL"
  fi
done

echo "jenkins-trigger: Jenkins build started; waiting for completion"
while true; do
  if (( $(date +%s) - STARTED_AT >= WAIT_TIMEOUT )); then
    echo "jenkins-trigger: ERROR: timed out waiting for Jenkins build completion" >&2
    echo "jenkins-trigger: Jenkins build URL: ${BUILD_URL}" >&2
    exit 1
  fi
  BUILD_JSON="$(curl --fail --silent --show-error "${AUTH[@]}" "${BUILD_URL%/}/api/json?tree=building,result,number")"
  BUILD_STATE="$(printf '%s' "$BUILD_JSON" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(("RUNNING" if d.get("building") else (d.get("result") or "UNKNOWN")) + "|" + str(d.get("number", "")))')"
  IFS='|' read -r STATE BUILD_NUMBER <<< "$BUILD_STATE"
  if [[ "$STATE" == "RUNNING" ]]; then
    echo "jenkins-trigger: build #${BUILD_NUMBER} is still running"
    sleep "$POLL_INTERVAL"
    continue
  fi
  if [[ "$STATE" != "SUCCESS" ]]; then
    echo "jenkins-trigger: ERROR: Jenkins build #${BUILD_NUMBER} finished with ${STATE}" >&2
    echo "jenkins-trigger: Jenkins build URL: ${BUILD_URL}" >&2
    exit 1
  fi
  echo "jenkins-trigger: Jenkins build #${BUILD_NUMBER} succeeded"
  break
done
