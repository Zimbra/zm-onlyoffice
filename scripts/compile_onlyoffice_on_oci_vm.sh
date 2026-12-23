#!/usr/bin/env bash
set -euo pipefail

# Provision a temporary OCI VM, compile OnlyOffice on it, retrieve the
# tarball, then destroy the VM.

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_ID="${CIRCLE_BUILD_NUM:-local}"
TF_REPO_DIR="${TMPDIR:-/tmp}/zm-terraform-poc-${BUILD_ID}"
SSH_DIR="${TMPDIR:-/tmp}/onlyoffice-ssh-${BUILD_ID}"
REMOTE_DIR="/tmp/onlyoffice-compile-${BUILD_ID}"
MODULE_DIR="${TF_REPO_DIR}/oci_terraform/onlyoffice_compilation_vm"
TF_REPO_BRANCH="${TF_REPO_BRANCH:-test}"

VERSION="${1:?Usage: compile_onlyoffice_on_oci_vm.sh VERSION SERVER_BRANCH}"
SERVER_BRANCH="${2:?Usage: compile_onlyoffice_on_oci_vm.sh VERSION SERVER_BRANCH}"

cleanup() {
  local status=$?
  trap - EXIT INT TERM

  if [[ -d "$MODULE_DIR" ]] && command -v terraform >/dev/null 2>&1; then
    echo "Destroying temporary OCI compilation VM..."
    terraform -chdir="$MODULE_DIR" destroy \
      -input=false \
      -auto-approve \
      -var="build_id=${BUILD_ID}" || {
        echo "ERROR: Terraform destroy failed. Check OCI for a VM that may still be running." >&2
        status=1
      }
  fi

  rm -rf "$TF_REPO_DIR" "$SSH_DIR"
  exit "$status"
}
trap cleanup EXIT INT TERM

: "${GITHUB_ACCESS_TOKEN:?GITHUB_ACCESS_TOKEN is required to clone zm-terraform-poc}"
: "${OCI_API_PRIVATE_KEY_PEM:?OCI_API_PRIVATE_KEY_PEM is required}"
: "${OCI_SSH_PRIVATE_KEY:?OCI_SSH_PRIVATE_KEY is required}"
: "${TF_VAR_compartment_ocid:?TF_VAR_compartment_ocid is required}"
: "${TF_VAR_availability_domain:?TF_VAR_availability_domain is required}"
: "${TF_VAR_subnet_id:?TF_VAR_subnet_id is required}"
: "${TF_VAR_source_id:?TF_VAR_source_id is required}"
: "${TF_VAR_ssh_public_keys:?TF_VAR_ssh_public_keys is required}"
: "${TF_VAR_tenancy_ocid:?TF_VAR_tenancy_ocid is required}"
: "${TF_VAR_user_ocid:?TF_VAR_user_ocid is required}"
: "${TF_VAR_fingerprint:?TF_VAR_fingerprint is required}"
: "${TF_VAR_region:?TF_VAR_region is required}"
: "${OCI_PAR_URL:?OCI_PAR_URL is required for tarball publication}"

if ! command -v terraform >/dev/null 2>&1; then
  echo "Installing Terraform CLI in the temporary CircleCI job..."

  if ! command -v curl >/dev/null 2>&1 || ! command -v unzip >/dev/null 2>&1; then
    sudo apt-get update
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y curl unzip
  fi

  TERRAFORM_VERSION="1.9.8"
  TERRAFORM_TMP="${TMPDIR:-/tmp}/terraform-${TERRAFORM_VERSION}-$$"
  mkdir -p "$TERRAFORM_TMP"

  curl -fsSL \
    "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_amd64.zip" \
    -o "$TERRAFORM_TMP/terraform.zip"

  unzip -q "$TERRAFORM_TMP/terraform.zip" -d "$TERRAFORM_TMP"
  sudo install -m 0755 "$TERRAFORM_TMP/terraform" /usr/local/bin/terraform
  rm -rf "$TERRAFORM_TMP"
fi

mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"

OCI_KEY_FILE="$SSH_DIR/oci_api_key.pem"
SSH_KEY_FILE="$SSH_DIR/compile_vm_key"

# Normalize the OCI API private key without printing its contents.
# Supports regular multiline PEM or a flattened secret value.
python3 - "$OCI_KEY_FILE" <<'PY'
import base64
import os
import re
import sys
import textwrap

value = os.environ.get("OCI_API_PRIVATE_KEY_PEM", "")
if not value:
    raise SystemExit("ERROR: OCI_API_PRIVATE_KEY_PEM is empty.")

value = value.replace("\r\n", "\n").replace("\r", "\n").strip()

begin = re.search(r"-----BEGIN (RSA )?PRIVATE KEY-----", value)
if not begin:
    raise SystemExit(
        "ERROR: OCI API PEM BEGIN marker is missing from the CircleCI secret."
    )

key_type = begin.group(1) or ""
end_marker = f"-----END {key_type}PRIVATE KEY-----"
end_pos = value.find(end_marker, begin.end())

if end_pos < 0:
    raise SystemExit(
        "ERROR: OCI API PEM END marker is missing or does not match."
    )

body = value[begin.end():end_pos]
body = re.sub(r"[^A-Za-z0-9+/=]", "", body)

if not body:
    raise SystemExit("ERROR: No Base64 key data found between the PEM markers.")

try:
    base64.b64decode(body, validate=True)
except Exception:
    raise SystemExit(
        "ERROR: OCI API private-key Base64 data is invalid."
    )

pem = (
    f"-----BEGIN {key_type}PRIVATE KEY-----\n"
    + "\n".join(textwrap.wrap(body, 64))
    + f"\n{end_marker}\n"
)

with open(sys.argv[1], "w", encoding="utf-8") as key_file:
    key_file.write(pem)
PY

# Normalize the SSH private key without printing its contents.
# Supports OpenSSH, RSA, and EC private-key formats.
python3 - "$SSH_KEY_FILE" <<'PY'
import base64
import os
import re
import sys
import textwrap

value = os.environ.get("OCI_SSH_PRIVATE_KEY", "")
if not value:
    raise SystemExit("ERROR: OCI_SSH_PRIVATE_KEY is empty.")

value = value.replace("\r\n", "\n").replace("\r", "\n").strip()

begin = re.search(
    r"-----BEGIN (OPENSSH |RSA |EC )?PRIVATE KEY-----",
    value
)
if not begin:
    raise SystemExit(
        "ERROR: SSH private-key BEGIN marker is missing. "
        "Use the private key, not the .pub file."
    )

key_type = begin.group(1) or ""
end_marker = f"-----END {key_type}PRIVATE KEY-----"
end_pos = value.find(end_marker, begin.end())

if end_pos < 0:
    raise SystemExit(
        "ERROR: SSH private-key END marker is missing or does not match."
    )

body = value[begin.end():end_pos]
body = re.sub(r"[^A-Za-z0-9+/=]", "", body)

if not body:
    raise SystemExit("ERROR: No key data found between SSH key markers.")

try:
    base64.b64decode(body, validate=True)
except Exception:
    raise SystemExit("ERROR: SSH private-key data is not valid Base64.")

key = (
    f"-----BEGIN {key_type}PRIVATE KEY-----\n"
    + "\n".join(textwrap.wrap(body, 64))
    + f"\n{end_marker}\n"
)

with open(sys.argv[1], "w", encoding="utf-8") as key_file:
    key_file.write(key)
PY

chmod 600 "$OCI_KEY_FILE" "$SSH_KEY_FILE"

echo "Checking OCI API private-key input (secret contents will not be printed)..."

if [[ ! -s "$OCI_KEY_FILE" ]]; then
  echo "ERROR: OCI API key file is empty." >&2
  exit 1
fi

OCI_KEY_BYTES="$(wc -c < "$OCI_KEY_FILE" | tr -d ' ')"
OCI_KEY_LINES="$(wc -l < "$OCI_KEY_FILE" | tr -d ' ')"
echo "OCI API key file: ${OCI_KEY_BYTES} bytes, ${OCI_KEY_LINES} lines"

if LC_ALL=C grep -q $'\r' "$OCI_KEY_FILE"; then
  echo "ERROR: OCI API key still contains carriage-return characters." >&2
  exit 1
fi

if ! grep -Eq '^-----BEGIN (RSA )?PRIVATE KEY-----$' "$OCI_KEY_FILE"; then
  echo "ERROR: OCI API PEM BEGIN marker is missing or malformed." >&2
  exit 1
fi

if ! grep -Eq '^-----END (RSA )?PRIVATE KEY-----$' "$OCI_KEY_FILE"; then
  echo "ERROR: OCI API PEM END marker is missing or malformed." >&2
  exit 1
fi

if ! command -v openssl >/dev/null 2>&1; then
  echo "ERROR: OpenSSL is unavailable; cannot validate the OCI key file." >&2
  exit 1
fi

if ! openssl pkey -in "$OCI_KEY_FILE" -noout >/dev/null 2>&1; then
  echo "ERROR: PEM markers exist, but OpenSSL cannot parse this private key." >&2
  echo "Check that the complete, unencrypted OCI API private PEM was entered." >&2
  exit 1
fi

echo "OCI API private-key PEM structure and OpenSSL parsing: OK"

echo "Checking SSH private-key input (secret contents will not be printed)..."

if [[ ! -s "$SSH_KEY_FILE" ]]; then
  echo "ERROR: OCI_SSH_PRIVATE_KEY is empty." >&2
  exit 1
fi

if ! command -v ssh-keygen >/dev/null 2>&1; then
  echo "ERROR: ssh-keygen is unavailable; cannot validate the SSH private key." >&2
  exit 1
fi

if ! ssh-keygen -y -f "$SSH_KEY_FILE" >/dev/null 2>&1; then
  echo "ERROR: OCI_SSH_PRIVATE_KEY cannot be parsed by ssh-keygen." >&2
  echo "Check that the full SSH private key was entered, not its .pub file." >&2
  exit 1
fi

echo "SSH private-key parsing: OK"

export TF_VAR_private_key_path="$OCI_KEY_FILE"

echo "Checking out Terraform VM module (branch: ${TF_REPO_BRANCH})..."
git clone --depth 1 --branch "$TF_REPO_BRANCH" \
  "https://${GITHUB_ACCESS_TOKEN}:@github.com/Zimbra/zm-terraform-poc.git" \
  "$TF_REPO_DIR"

if [[ ! -d "$MODULE_DIR" ]]; then
  echo "ERROR: Terraform module not found at ${MODULE_DIR}." >&2
  exit 1
fi

echo "Provisioning temporary OCI compilation VM..."
terraform -chdir="$MODULE_DIR" init -input=false
terraform -chdir="$MODULE_DIR" apply -input=false -auto-approve \
  -var="build_id=${BUILD_ID}"

VM_IP="$(terraform -chdir="$MODULE_DIR" output -raw public_ip)"
if [[ -z "$VM_IP" ]]; then
  echo "ERROR: Terraform did not return public_ip." >&2
  exit 1
fi

SSH=(
  ssh
  -i "$SSH_KEY_FILE"
  -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=accept-new
  -o ConnectTimeout=30
  -o ServerAliveInterval=60
  -o ServerAliveCountMax=20
)

SCP=(
  scp
  -i "$SSH_KEY_FILE"
  -o IdentitiesOnly=yes
  -o StrictHostKeyChecking=accept-new
  -o ConnectTimeout=30
  -o ServerAliveInterval=60
  -o ServerAliveCountMax=20
)

echo "Waiting for cloud-init and Docker on the compilation VM..."
ready=false

for attempt in $(seq 1 60); do
  if "${SSH[@]}" "ubuntu@${VM_IP}" \
    'cloud-init status --wait >/dev/null 2>&1 && docker info >/dev/null 2>&1'; then
    ready=true
    break
  fi

  echo "VM setup is still running (${attempt}/60)."
  sleep 20
done

if [[ "$ready" != true ]]; then
  echo "ERROR: VM did not become ready within 20 minutes." >&2
  exit 1
fi

echo "Preparing build source on the OCI VM..."
tar -czf "$SSH_DIR/zm-onlyoffice.tar.gz" \
  --exclude='./build' \
  --exclude='./node_modules' \
  --exclude='./.circleci-tarball-input' \
  -C "$REPO_DIR" .

"${SSH[@]}" "ubuntu@${VM_IP}" "mkdir -p '${REMOTE_DIR}'"
"${SCP[@]}" "$SSH_DIR/zm-onlyoffice.tar.gz" \
  "ubuntu@${VM_IP}:${REMOTE_DIR}/source.tar.gz"

"${SSH[@]}" "ubuntu@${VM_IP}" \
  "tar -xzf '${REMOTE_DIR}/source.tar.gz' -C '${REMOTE_DIR}' \
   && cd '${REMOTE_DIR}' \
   && git init -q \
   && git add -A"

echo "Running OnlyOffice compilation on OCI VM..."
printf -v REMOTE_OCI_PAR_URL '%q' "$OCI_PAR_URL"
printf -v REMOTE_CIRCLE_BRANCH '%q' "${CIRCLE_BRANCH:?CIRCLE_BRANCH is required for OCI tarball upload}"
"${SSH[@]}" "ubuntu@${VM_IP}" \
  "cd '${REMOTE_DIR}' \
   && OCI_PAR_URL=${REMOTE_OCI_PAR_URL} \
      CIRCLE_BRANCH=${REMOTE_CIRCLE_BRANCH} \
      CIRCLE_BUILD_NUM='${BUILD_ID}' \
      bash scripts/build_onlyoffice_tarball.sh \
        '${VERSION}' u14 linux_64 '${SERVER_BRANCH}'"

mkdir -p "$REPO_DIR/build/dist_tarball"

"${SCP[@]}" \
  "ubuntu@${VM_IP}:${REMOTE_DIR}/build/dist_tarball/zimbra-onlyoffice-${VERSION}.tar.gz" \
  "$REPO_DIR/build/dist_tarball/"

"${SCP[@]}" \
  "ubuntu@${VM_IP}:${REMOTE_DIR}/build/dist_tarball/zimbra-onlyoffice-${VERSION}.tar.gz.sha256" \
  "$REPO_DIR/build/dist_tarball/"

echo "OCI compilation completed; tarball and checksum are back in the CircleCI workspace."
