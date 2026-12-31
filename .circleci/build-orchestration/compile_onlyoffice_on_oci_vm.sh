#!/usr/bin/env bash
set -euo pipefail

# Creates a temporary OCI VM, compiles OnlyOffice on it, copies the tarball
# back and destroys the VM.

VERSION="${1:?Usage: compile_onlyoffice_on_oci_vm.sh VERSION SERVER_BRANCH}"
SERVER_BRANCH="${2:?Usage: compile_onlyoffice_on_oci_vm.sh VERSION SERVER_BRANCH}"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_ID="${CIRCLE_BUILD_NUM:-local}"
TF_REPO_DIR="${TMPDIR:-/tmp}/zm-terraform-poc-${BUILD_ID}"
SSH_DIR="${TMPDIR:-/tmp}/onlyoffice-ssh-${BUILD_ID}"
REMOTE_DIR="/tmp/onlyoffice-compile-${BUILD_ID}"
MODULE_DIR="${TF_REPO_DIR}/oci_terraform/onlyoffice_compilation_vm"
TF_REPO_BRANCH="${TF_REPO_BRANCH:-ZCICD-50}"
TERRAFORM_VERSION="1.9.8"

OCI_KEY_FILE="${SSH_DIR}/oci_api_key.pem"
SSH_KEY_FILE="${SSH_DIR}/compile_vm_key"

cleanup() {
  local status=$?
  trap - EXIT INT TERM

  if [[ -d "$MODULE_DIR" ]] && command -v terraform >/dev/null 2>&1; then
    echo "onlyoffice-vm: destroying the temporary OCI VM"
    terraform -chdir="$MODULE_DIR" destroy -input=false -auto-approve \
      -var="build_id=${BUILD_ID}" || {
        echo "onlyoffice-vm: ERROR: terraform destroy failed, check OCI for a running VM" >&2
        status=1
      }
  fi

  rm -rf "$TF_REPO_DIR" "$SSH_DIR"
  exit "$status"
}
trap cleanup EXIT INT TERM

for var in GITHUB_ACCESS_TOKEN OCI_API_PRIVATE_KEY_PEM OCI_SSH_PRIVATE_KEY \
           OCI_PAR_URL CIRCLE_BRANCH \
           TF_VAR_compartment_ocid TF_VAR_availability_domain TF_VAR_subnet_id \
           TF_VAR_source_id TF_VAR_ssh_public_keys TF_VAR_tenancy_ocid \
           TF_VAR_user_ocid TF_VAR_fingerprint TF_VAR_region; do
  if [[ -z "${!var:-}" ]]; then
    echo "onlyoffice-vm: ERROR: ${var} is required" >&2
    exit 1
  fi
done

if ! command -v terraform >/dev/null 2>&1; then

  if ! command -v curl >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1; then
    sudo apt-get update
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y curl unzip
  fi

  TERRAFORM_TMP="$(mktemp -d)"
  curl -fsSL \
    "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_amd64.zip" \
    -o "${TERRAFORM_TMP}/terraform.zip"
  unzip -q "${TERRAFORM_TMP}/terraform.zip" -d "$TERRAFORM_TMP"
  sudo install -m 0755 "${TERRAFORM_TMP}/terraform" /usr/local/bin/terraform
  rm -rf "$TERRAFORM_TMP"
fi

mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"

# Rebuilds a private key from a CircleCI secret that may have lost its newlines.
# Arguments: secret variable name, output file, accepted key types.
write_private_key() {
  python3 - "$1" "$2" "$3" <<'PY'
import base64
import os
import re
import sys
import textwrap

env_name, out_file, key_types = sys.argv[1:4]

value = os.environ.get(env_name, "").replace("\r\n", "\n").replace("\r", "\n").strip()

begin = re.search(rf"-----BEGIN ({key_types})?PRIVATE KEY-----", value)
if not begin:
    sys.exit(f"ERROR: {env_name} has no PRIVATE KEY BEGIN marker; use the private key, not the .pub file.")

key_type = begin.group(1) or ""
end_marker = f"-----END {key_type}PRIVATE KEY-----"
end_pos = value.find(end_marker, begin.end())
if end_pos < 0:
    sys.exit(f"ERROR: {env_name} has no matching END marker.")

body = re.sub(r"[^A-Za-z0-9+/=]", "", value[begin.end():end_pos])
if not body:
    sys.exit(f"ERROR: {env_name} has no key data between the markers.")

try:
    base64.b64decode(body, validate=True)
except Exception:
    sys.exit(f"ERROR: {env_name} key data is not valid Base64.")

with open(out_file, "w", encoding="utf-8") as f:
    f.write(f"-----BEGIN {key_type}PRIVATE KEY-----\n")
    f.write("\n".join(textwrap.wrap(body, 64)))
    f.write(f"\n{end_marker}\n")
PY
}

write_private_key OCI_API_PRIVATE_KEY_PEM "$OCI_KEY_FILE" "RSA "
write_private_key OCI_SSH_PRIVATE_KEY "$SSH_KEY_FILE" "OPENSSH |RSA |EC "
chmod 600 "$OCI_KEY_FILE" "$SSH_KEY_FILE"

if ! openssl pkey -in "$OCI_KEY_FILE" -noout >/dev/null 2>&1; then
  echo "onlyoffice-vm: ERROR: OCI API key cannot be parsed, check it is the full unencrypted PEM" >&2
  exit 1
fi

if ! ssh-keygen -y -f "$SSH_KEY_FILE" >/dev/null 2>&1; then
  echo "onlyoffice-vm: ERROR: SSH private key cannot be parsed, check it is the full private key" >&2
  exit 1
fi

export TF_VAR_private_key_path="$OCI_KEY_FILE"

git clone --depth 1 --branch "$TF_REPO_BRANCH" \
  "https://${GITHUB_ACCESS_TOKEN}:@github.com/Zimbra/zm-terraform-poc.git" "$TF_REPO_DIR"

if [[ ! -d "$MODULE_DIR" ]]; then
  echo "onlyoffice-vm: ERROR: terraform module not found at ${MODULE_DIR}" >&2
  exit 1
fi

echo "onlyoffice-vm: creating the OCI VM"
terraform -chdir="$MODULE_DIR" init -input=false
terraform -chdir="$MODULE_DIR" apply -input=false -auto-approve -var="build_id=${BUILD_ID}"

VM_IP="$(terraform -chdir="$MODULE_DIR" output -raw public_ip)"
if [[ -z "$VM_IP" ]]; then
  echo "onlyoffice-vm: ERROR: terraform did not return public_ip" >&2
  exit 1
fi

SSH_OPTS=(
  -i "$SSH_KEY_FILE"
  -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=accept-new
  -o ConnectTimeout=30
  -o ServerAliveInterval=60
  -o ServerAliveCountMax=20
)
SSH=(ssh "${SSH_OPTS[@]}" "ubuntu@${VM_IP}")
SCP=(scp "${SSH_OPTS[@]}")

wait_for_vm() {
  echo "onlyoffice-vm: waiting for cloud-init and docker"
  ready=false
  for ((attempt = 1; attempt <= 60; attempt++)); do
    if "${SSH[@]}" 'cloud-init status --wait >/dev/null 2>&1 && docker info >/dev/null 2>&1'; then
      ready=true
      break
    fi
    if (( attempt % 5 == 0 )); then
      echo "onlyoffice-vm: waiting for VM (${attempt}/60)"
    fi
    sleep 20
  done

  if [[ "$ready" != true ]]; then
    echo "onlyoffice-vm: ERROR: VM was not ready within 20 minutes" >&2
    exit 1
  fi
}

wait_for_vm

copy_source() {
  tar -czf "${SSH_DIR}/zm-onlyoffice.tar.gz" \
    --exclude='./build' \
    --exclude='./node_modules' \
    --exclude='./.circleci-tarball-input' \
    -C "$REPO_DIR" .

  "${SSH[@]}" "mkdir -p '${REMOTE_DIR}'"
  "${SCP[@]}" "${SSH_DIR}/zm-onlyoffice.tar.gz" "ubuntu@${VM_IP}:${REMOTE_DIR}/source.tar.gz"
  "${SSH[@]}" "tar -xzf '${REMOTE_DIR}/source.tar.gz' -C '${REMOTE_DIR}' \
    && cd '${REMOTE_DIR}' && git init -q && git add -A"
}

copy_source

compile_on_vm() {
  echo "onlyoffice-vm: compiling on the VM"
  printf -v REMOTE_OCI_PAR_URL '%q' "$OCI_PAR_URL"
  printf -v REMOTE_CIRCLE_BRANCH '%q' "$CIRCLE_BRANCH"
  "${SSH[@]}" "cd '${REMOTE_DIR}' \
    && OCI_PAR_URL=${REMOTE_OCI_PAR_URL} \
       CIRCLE_BRANCH=${REMOTE_CIRCLE_BRANCH} \
       CIRCLE_BUILD_NUM='${BUILD_ID}' \
       bash .circleci/build-orchestration/build_onlyoffice_tarball.sh '${VERSION}' u14 linux_64 '${SERVER_BRANCH}'"
}

compile_on_vm

copy_artifacts() {
  mkdir -p "${REPO_DIR}/build/dist_tarball"
  for file in "zimbra-onlyoffice-${VERSION}.tar.gz" "zimbra-onlyoffice-${VERSION}.tar.gz.sha256"; do
    "${SCP[@]}" "ubuntu@${VM_IP}:${REMOTE_DIR}/build/dist_tarball/${file}" "${REPO_DIR}/build/dist_tarball/"
  done
}

copy_artifacts
