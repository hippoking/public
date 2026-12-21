#!/usr/bin/env bash
set -euo pipefail

# --- Configuration ---
COMMON_PACKAGES=(wget curl git ca-certificates gnupg)
DEFAULT_SWAP_SIZE="2G"
DEFAULT_TIMEZONE="America/New_York"

# Ensure script is run as root
if [[ "$EUID" -ne 0 ]]; then
  echo "Please run this script as root (e.g., sudo $0)." >&2
  exit 1
fi

# Confirmation helper: confirm "Prompt text" [Y|N]
confirm() {
  local prompt="$1"
  local default="${2:-N}"
  local reply

  if [[ "$default" == "Y" ]]; then
    read -r -p "${prompt} [Y/n] " reply
    reply="${reply:-Y}"
  else
    read -r -p "${prompt} [y/N] " reply
    reply="${reply:-N}"
  fi

  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ==============================================================================
# 1. Refresh package lists automatically & ask to upgrade (default: Yes)
# ==============================================================================
echo "=== Refreshing package lists ==="
apt-get update

if confirm "Upgrade installed packages?" "Y"; then
  DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
  apt-get autoremove -y
fi

# ==============================================================================
# 2. Install qemu-guest-agent (default: Yes)
# ==============================================================================
if ! dpkg -s qemu-guest-agent >/dev/null 2>&1; then
  echo -e "\n=== QEMU Guest Agent ==="
  if confirm "Install and enable qemu-guest-agent?" "Y"; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y qemu-guest-agent
    systemctl enable --now qemu-guest-agent
  fi
fi

# ==============================================================================
# 3. Install commonly used packages (default: Yes)
# ==============================================================================
echo -e "\n=== Common Packages ==="
echo "Packages: ${COMMON_PACKAGES[*]}"
if confirm "Install these common packages?" "Y"; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y "${COMMON_PACKAGES[@]}"
fi

# ==============================================================================
# 4. Create swap file if no swap exists (default: No, size default: 2G)
# ==============================================================================
if [[ -z "$(swapon --noheadings --show)" ]]; then
  echo -e "\n=== Swap Configuration ==="
  if confirm "Create a swap file (/swapfile)?" "N"; then
    read -r -p "Enter swap size [${DEFAULT_SWAP_SIZE}]: " swap_size
    swap_size="${swap_size:-$DEFAULT_SWAP_SIZE}"

    if ! fallocate -l "$swap_size" /swapfile 2>/dev/null; then
      echo "fallocate failed; falling back to dd (2048 MB)..."
      dd if=/dev/zero of=/swapfile bs=1M count=2048 status=progress
    fi

    chmod 600 /swapfile
    mkswap /swapfile
    swapon /swapfile

    if ! grep -q '^/swapfile ' /etc/fstab; then
      echo '/swapfile none swap sw 0 0' >> /etc/fstab
    fi

    echo 'The swap file is now active and configured to persist after reboot.'
    echo "Current vm.swappiness: $(sysctl -n vm.swappiness)"
    echo 'The kernel default of 60 is a general-purpose setting, also used on desktops.'
    echo 'A value of 10 reduces the preference for swapping application memory.'
    echo 'This can suit servers with sufficient RAM and slower disk-backed swap.'
    echo 'The best value depends on the workload; 10 is not always better for every server.'

    if confirm "Set vm.swappiness to 10 now and persist across reboots?" "N"; then
      mkdir -p /etc/sysctl.d
      echo 'vm.swappiness = 10' > /etc/sysctl.d/99-swappiness.conf
      sysctl -p /etc/sysctl.d/99-swappiness.conf
    fi
  fi
fi

# ==============================================================================
# 5. Change timezone if currently UTC (default: No, tz default: America/New_York)
# ==============================================================================
CURRENT_TZ="$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone)"
if [[ "$CURRENT_TZ" == "UTC" || "$CURRENT_TZ" == "Etc/UTC" ]]; then
  echo -e "\n=== Timezone Configuration ==="
  echo "Current timezone: ${CURRENT_TZ}"
  if confirm "Change timezone from ${CURRENT_TZ}?" "N"; then
    read -r -p "Enter timezone [${DEFAULT_TIMEZONE}]: " new_tz
    new_tz="${new_tz:-$DEFAULT_TIMEZONE}"

    if timedatectl set-timezone "$new_tz"; then
      echo "Timezone updated to ${new_tz}."
    else
      echo "Invalid timezone '${new_tz}'. Skipping." >&2
    fi
  fi
fi

# ==============================================================================
# 6. SSH Configuration: Port & Password Authentication (default: No)
# ==============================================================================
SSHD_DUMP="$(sshd -T 2>/dev/null || true)"
ACTIVE_SSH_PORT="$(awk '$1=="port" {print $2; exit}' <<< "$SSHD_DUMP")"
ACTIVE_SSH_PORT="${ACTIVE_SSH_PORT:-22}"
CURRENT_PW_AUTH="$(awk '$1=="passwordauthentication" {print $2; exit}' <<< "$SSHD_DUMP")"
CURRENT_PW_AUTH="${CURRENT_PW_AUTH:-no}"

if [[ "$ACTIVE_SSH_PORT" == "22" || "$CURRENT_PW_AUTH" == "no" ]]; then
  echo -e "\n=== SSH Configuration ==="
  SSH_CHANGED=0
  PENDING_SSH_PORT="$ACTIVE_SSH_PORT"
  CHANGED_SSH_FILES=()

  # 6a. Change SSH port if currently 22
  if [[ "$ACTIVE_SSH_PORT" == "22" ]]; then
    if confirm "Change SSH port from 22?" "N"; then
      read -r -p "Enter new SSH port (1024-65535): " new_port
      if [[ "$new_port" =~ ^[0-9]+$ ]] && (( new_port >= 1 && new_port <= 65535 )); then
        mkdir -p /etc/ssh/sshd_config.d
        echo "Port ${new_port}" > /etc/ssh/sshd_config.d/01-custom-port.conf
        CHANGED_SSH_FILES+=("/etc/ssh/sshd_config.d/01-custom-port.conf")
        PENDING_SSH_PORT="$new_port"
        SSH_CHANGED=1
      else
        echo "Invalid port number '${new_port}'. Skipping." >&2
      fi
    fi
  fi

  # 6b. Enable SSH password authentication if currently disabled
  if [[ "$CURRENT_PW_AUTH" == "no" ]]; then
    if confirm "Allow SSH password authentication?" "N"; then
      mkdir -p /etc/ssh/sshd_config.d
      echo "PasswordAuthentication yes" > /etc/ssh/sshd_config.d/00-custom-auth.conf
      CHANGED_SSH_FILES+=("/etc/ssh/sshd_config.d/00-custom-auth.conf")
      SSH_CHANGED=1
    fi
  fi

  # Validate and apply SSH changes once
  if [[ "$SSH_CHANGED" -eq 1 ]]; then
    if sshd -t; then
      systemctl daemon-reload
      if systemctl is-active --quiet ssh.socket; then
        systemctl restart ssh.socket
      else
        systemctl restart ssh
      fi
      ACTIVE_SSH_PORT="$PENDING_SSH_PORT"
      echo "SSH configuration updated (Port: ${ACTIVE_SSH_PORT}). Verify login in a new session before closing this one."
    else
      echo "sshd config test failed! Reverting SSH changes." >&2
      rm -f "${CHANGED_SSH_FILES[@]}"
    fi
  fi
fi

# ==============================================================================
# 7. Install and configure UFW firewall (default: No)
# ==============================================================================
if ! dpkg -s ufw >/dev/null 2>&1; then
  echo -e "\n=== UFW Firewall Configuration ==="
  if confirm "Install and configure UFW firewall?" "N"; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y ufw

    ufw default deny incoming
    ufw default allow outgoing

    # 1. Whitelisted IPs / CIDRs (allow all traffic from these sources)
    read -r -p "Enter whitelisted IPs/CIDRs (space-separated, e.g. '192.168.1.10 10.0.0.0/24', blank to skip): " whitelist_ips
    if [[ -n "$whitelist_ips" ]]; then
      for ip in $whitelist_ips; do
        ufw allow from "$ip" || echo "Warning: failed to add IP rule for '${ip}'." >&2
      done
    fi

    # 2. Prevent SSH lockout by offering to allow the active SSH port from anywhere
    if confirm "Allow active SSH port (${ACTIVE_SSH_PORT}/tcp) from anywhere?" "Y"; then
      ufw allow "${ACTIVE_SSH_PORT}/tcp" comment "SSH"
    fi

    # 3. Allowed ports (e.g. 80/tcp, 443/tcp, 51820/udp, or bare port numbers)
    read -r -p "Enter allowed ports (space-separated, e.g. '80/tcp 443/tcp 51820/udp', blank to skip): " allowed_ports
    if [[ -n "$allowed_ports" ]]; then
      for port in $allowed_ports; do
        ufw allow "$port" || echo "Warning: failed to add port rule for '${port}'." >&2
      done
    fi

    ufw --force enable
    ufw status verbose
  fi
fi

# ==============================================================================
# 8. Expand root partition if unused disk space exists (default: No)
# ==============================================================================
ROOT_DEV="$(findmnt -n -o SOURCE /)"
DEV_TYPE="$(lsblk -no TYPE "$ROOT_DEV" 2>/dev/null || true)"

if [[ "$DEV_TYPE" == "part" ]]; then
  PARENT_NAME="$(lsblk -no PKNAME "$ROOT_DEV")"
  PARENT_DISK="/dev/${PARENT_NAME}"
  PART_NUM="$(cat "/sys/class/block/$(basename "$ROOT_DEV")/partition")"

  DISK_BYTES="$(lsblk -b -dn -o SIZE "$PARENT_DISK")"
  USED_BYTES="$(lsblk -b -n -o SIZE "$PARENT_DISK" | tail -n +2 | awk '{s+=$1} END {print s+0}')"
  FREE_BYTES=$(( DISK_BYTES - USED_BYTES ))

  # Trigger if more than ~100 MB of unallocated space exists
  if (( FREE_BYTES > 104857600 )); then
    FREE_MB=$(( FREE_BYTES / 1024 / 1024 ))
    echo -e "\n=== Disk Space Check ==="
    echo "Detected ~${FREE_MB} MB of unallocated space on ${PARENT_DISK}."
    if confirm "Expand ${ROOT_DEV} to use remaining disk space?" "N"; then
      if ! command -v growpart >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y cloud-guest-utils
      fi

      growpart "$PARENT_DISK" "$PART_NUM"

      FS_TYPE="$(findmnt -n -o FSTYPE /)"
      case "$FS_TYPE" in
        ext2|ext3|ext4) resize2fs "$ROOT_DEV" ;;
        xfs)            xfs_growfs / ;;
        *)              echo "Partition expanded, but automatic resize is not configured for ${FS_TYPE}." ;;
      esac
      df -h /
    fi
  fi
fi

# ==============================================================================
# 9. Disable cloud-init (default: No)
# ==============================================================================
if [[ -d /etc/cloud && ! -f /etc/cloud/cloud-init.disabled ]]; then
  echo -e "\n=== Cloud-Init Configuration ==="
  if confirm "Disable cloud-init on future boots?" "N"; then
    touch /etc/cloud/cloud-init.disabled
    echo "cloud-init disabled (/etc/cloud/cloud-init.disabled created)."
  fi
fi

echo -e "\n=== Initialization complete ==="
