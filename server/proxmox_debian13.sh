#!/usr/bin/env bash
set -euo pipefail

# --- Configuration ---
VMID=9000
NAME="debian13-official-${BUILD_DATE}"
STORAGE="local-lvm"          # e.g., local-lvm, local-zfs, or a pool name
BRIDGE="vmbr0"
BASE_URL="https://cloud.debian.org/images/cloud/trixie/latest"
IMG_NAME="debian-13-generic-amd64.qcow2"
SUM_NAME="SHA512SUMS"
IMPORT_DIR="/var/lib/vz/import"
IMG_FILE="${IMPORT_DIR}/${IMG_NAME}"
SUM_FILE="${IMPORT_DIR}/${SUM_NAME}"
BUILD_DATE="$(date +%Y%m%d)"
DESC="Build on ${BUILD_DATE}"
FORCE=0

usage() {
  echo "Usage: $0 [--force|-f]" >&2
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--force)
      FORCE=1
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage
      ;;
  esac
done

cleanup() {
  rm -f "$IMG_FILE" "$SUM_FILE"
}
trap cleanup EXIT

# 0. Guard against existing VMID before downloading or creating anything
if qm status "$VMID" >/dev/null 2>&1; then
  if [[ "$FORCE" -eq 1 ]]; then
    echo "VMID ${VMID} already exists; --force set, destroying existing VM/template..." >&2
    qm stop "$VMID" --skiplock 1 >/dev/null 2>&1 || true
    qm destroy "$VMID" --purge --skiplock 1
  elif [[ -t 0 ]]; then
    echo "VMID ${VMID} already exists." >&2
    read -r -p "Destroy and replace VMID ${VMID} with a new template? [y/N] " reply
    case "$reply" in
      [yY]|[yY][eE][sS])
        qm stop "$VMID" --skiplock 1 >/dev/null 2>&1 || true
        qm destroy "$VMID" --purge --skiplock 1
        ;;
      *)
        echo "Aborting: VMID ${VMID} was left untouched." >&2
        exit 1
        ;;
    esac
  else
    echo "Error: VMID ${VMID} already exists (non-interactive shell; pass --force to replace)." >&2
    exit 1
  fi
fi

# 1. Download Debian 13 generic cloud image and SHA512SUMS into /var/lib/vz/import
mkdir -p "$IMPORT_DIR"
rm -f "$IMG_FILE" "$SUM_FILE"
curl -fL -o "$IMG_FILE" "${BASE_URL}/${IMG_NAME}"
curl -fL -o "$SUM_FILE" "${BASE_URL}/${SUM_NAME}"

# 2. Verify SHA512 checksum against the downloaded image
(
  cd "$IMPORT_DIR"
  grep -E "[[:space:]]\*?${IMG_NAME}$" "$SUM_NAME" | sha512sum -c -
)

# 3. Create VM with UEFI (OVMF) + q35 + VirtIO SCSI single + build date description
qm create "$VMID" \
  --name "$NAME" \
  --machine q35 \
  --bios ovmf \
  --efidisk0 "${STORAGE}:0,efitype=4m,pre-enrolled-keys=0" \
  --memory 1024 \
  --cores 1 \
  --sockets 1 \
  --cpu host \
  --scsihw virtio-scsi-single \
  --net0 "virtio,bridge=${BRIDGE},firewall=1" \
  --agent enabled=1 \
  --serial0 socket \
  --onboot 1 \
  --ostype l26
#  --vga std \
#  --description "$DESC" \

# 4. Import and attach the OS disk with SSD emulation, discard, and IO thread
qm set "$VMID" \
  --scsi0 "${STORAGE}:0,import-from=${IMG_FILE},discard=on,iothread=1,ssd=1" \

# 5. Attach Cloud-Init drive and set defaults (ciupgrade disabled, DNS resolvers)
qm set "$VMID" \
  --ide2 "${STORAGE}:cloudinit" \
  --ciupgrade 0 \
  --ipconfig0 ip=dhcp \
  --searchdomain "debian.org" \
  --nameserver "8.8.8.8 1.1.1.1"

# 6. Set boot
qm set "$VMID" \
  --boot order=scsi0

# 7. Convert to template (trap also removes the downloaded qcow2 and SHA512SUMS)
qm template "$VMID"

# 8. Post-build verification
#CFG="$(qm config "$VMID")"
#echo "--- Template Verification (VMID ${VMID}) ---"
#printf '%s\n' "$CFG" | grep -E '^(name|description|template|ciupgrade|nameserver|ipconfig0|boot|ide2|scsi0):' || true

#grep -qx 'template: 1' <<< "$CFG" \
#  || { echo "VERIFY FAIL: VMID ${VMID} is not marked as a template." >&2; exit 1; }

#grep -qx 'ciupgrade: 0' <<< "$CFG" \
#  || { echo "VERIFY FAIL: ciupgrade is not set to 0." >&2; exit 1; }

#grep -qx 'nameserver: 8\.8\.8\.8 1\.1\.1\.1' <<< "$CFG" \
#  || { echo "VERIFY FAIL: nameserver is not '8.8.8.8 1.1.1.1'." >&2; exit 1; }

#grep -qE '^ide2: .+,media=cdrom' <<< "$CFG" \
#  || { echo "VERIFY FAIL: Cloud-Init drive (ide2) is missing." >&2; exit 1; }

#[[ ! -e "$IMG_FILE" && ! -e "$SUM_FILE" ]] \
#  || { echo "VERIFY FAIL: temporary image/checksum files still exist." >&2; exit 1; }

#echo "VERIFY OK: Template ${VMID} (${NAME}) passed all checks."
