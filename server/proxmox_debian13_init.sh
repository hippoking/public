#!/usr/bin/env bash
set -euo pipefail

# --- Configuration ---
COMMON_PACKAGES=(wget curl git vim htop net-tools ca-certificates gnupg)
DEFAULT_SWAP_SIZE="2G"
DEFAULT_TIMEZONE="America/New_York"

APT_UPDATED=0

# --- Helpers ---
require_debian_or_ubuntu() {
  if [[ ! -r /etc/os-release ]]; then
    echo "Unsupported OS: /etc/os-release not found. This script only supports Debian and Ubuntu." >&2
    exit 1
  fi

  local ID="" PRETTY_NAME=""
  # shellcheck disable=SC1091
  source /etc/os-release

  case "${ID,,}" in
    debian|ubuntu)
      ;;
    *)
      echo "Unsupported OS detected: ${PRETTY_NAME:-${ID:-unknown}}." >&2
      echo "This script only supports Debian and Ubuntu (requires apt, dpkg, and Debian/Ubuntu system paths). Halting." >&2
      exit 1
      ;;
  esac
}

require_root() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "Please run this script as root (e.g., sudo $0)." >&2
    exit 1
  fi
}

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

ensure_apt_updated() {
  if [[ "$APT_UPDATED" -eq 0 ]]; then
    apt-get update
    APT_UPDATED=1
  fi
}

get_active_ssh_port() {
  local port
  port="$(sshd -T 2>/dev/null | awk '$1=="port" {print $2; exit}' || true)"
  echo "${port:-22}"
}

# ==============================================================================
# 1. Refresh package lists automatically & ask to upgrade (default: Yes)
# ==============================================================================
task_apt_update_upgrade() {
  echo "=== Refreshing package lists ==="
  apt-get update
  APT_UPDATED=1

  if confirm "Upgrade installed packages?" "Y"; then
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
    apt-get autoremove -y
  fi
}

# ==============================================================================
# 2. Install qemu-guest-agent (default: Yes)
# ==============================================================================
task_qemu_guest_agent() {
  if ! dpkg -s qemu-guest-agent >/dev/null 2>&1; then
    echo -e "\n=== QEMU Guest Agent ==="
    if confirm "Install and enable qemu-guest-agent?" "Y"; then
      ensure_apt_updated
      DEBIAN_FRONTEND=noninteractive apt-get install -y qemu-guest-agent
      systemctl enable --now qemu-guest-agent
    fi
  fi
}

# ==============================================================================
# 3. Install commonly used packages (default: Yes)
# ==============================================================================
task_common_packages() {
  echo -e "\n=== Common Packages ==="
  echo "Packages: ${COMMON_PACKAGES[*]}"
  if confirm "Install these common packages?" "Y"; then
    ensure_apt_updated
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${COMMON_PACKAGES[@]}"
  fi
}

# ==============================================================================
# 4. Create swap file if no swap exists (default: No, size default: 2G)
# ==============================================================================
task_swap() {
  if [[ -z "$(swapon --noheadings --show)" ]]; then
    echo -e "\n=== Swap Configuration ==="
    if confirm "Create a swap file (/swapfile)?" "N"; then
      local swap_size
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
}

# ==============================================================================
# 5. Change timezone if currently UTC (default: No, tz default: America/New_York)
# ==============================================================================
task_timezone() {
  local current_tz new_tz
  current_tz="$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone)"
  if [[ "$current_tz" == "UTC" || "$current_tz" == "Etc/UTC" ]]; then
    echo -e "\n=== Timezone Configuration ==="
    echo "Current timezone: ${current_tz}"
    if confirm "Change timezone from ${current_tz}?" "N"; then
      read -r -p "Enter timezone [${DEFAULT_TIMEZONE}]: " new_tz
      new_tz="${new_tz:-$DEFAULT_TIMEZONE}"

      if timedatectl set-timezone "$new_tz"; then
        echo "Timezone updated to ${new_tz}."
      else
        echo "Invalid timezone '${new_tz}'. Skipping." >&2
      fi
    fi
  fi
}

# ==============================================================================
# 6. SSH Configuration: Port & Password Authentication (default: No)
# ==============================================================================
task_ssh() {
  local sshd_dump active_ssh_port current_pw_auth
  local ssh_changed=0 pending_ssh_port new_port
  local changed_ssh_files=()

  sshd_dump="$(sshd -T 2>/dev/null || true)"
  active_ssh_port="$(awk '$1=="port" {print $2; exit}' <<< "$sshd_dump")"
  active_ssh_port="${active_ssh_port:-22}"
  current_pw_auth="$(awk '$1=="passwordauthentication" {print $2; exit}' <<< "$sshd_dump")"
  current_pw_auth="${current_pw_auth:-no}"

  if [[ "$active_ssh_port" == "22" || "$current_pw_auth" == "no" ]]; then
    echo -e "\n=== SSH Configuration ==="
    pending_ssh_port="$active_ssh_port"

    # 6a. Change SSH port if currently 22
    if [[ "$active_ssh_port" == "22" ]]; then
      if confirm "Change SSH port from 22?" "N"; then
        read -r -p "Enter new SSH port (1024-65535): " new_port
        if [[ "$new_port" =~ ^[0-9]+$ ]] && (( new_port >= 1 && new_port <= 65535 )); then
          mkdir -p /etc/ssh/sshd_config.d
          echo "Port ${new_port}" > /etc/ssh/sshd_config.d/01-custom-port.conf
          changed_ssh_files+=("/etc/ssh/sshd_config.d/01-custom-port.conf")
          pending_ssh_port="$new_port"
          ssh_changed=1
        else
          echo "Invalid port number '${new_port}'. Skipping." >&2
        fi
      fi
    fi

    # 6b. Enable SSH password authentication if currently disabled
    if [[ "$current_pw_auth" == "no" ]]; then
      if confirm "Allow SSH password authentication?" "N"; then
        mkdir -p /etc/ssh/sshd_config.d
        echo "PasswordAuthentication yes" > /etc/ssh/sshd_config.d/00-custom-auth.conf
        changed_ssh_files+=("/etc/ssh/sshd_config.d/00-custom-auth.conf")
        ssh_changed=1
      fi
    fi

    # Validate and apply SSH changes once
    if [[ "$ssh_changed" -eq 1 ]]; then
      if sshd -t; then
        systemctl daemon-reload
        if systemctl is-active --quiet ssh.socket; then
          systemctl restart ssh.socket
        else
          systemctl restart ssh
        fi
        active_ssh_port="$pending_ssh_port"
        echo "SSH configuration updated (Port: ${active_ssh_port}). Verify login in a new session before closing this one."
      else
        echo "sshd config test failed! Reverting SSH changes." >&2
        rm -f "${changed_ssh_files[@]}"
      fi
    fi
  fi
}

# ==============================================================================
# 7. Install and configure UFW firewall (default: No)
# ==============================================================================
task_ufw() {
  if ! dpkg -s ufw >/dev/null 2>&1; then
    echo -e "\n=== UFW Firewall Configuration ==="
    if confirm "Install and configure UFW firewall?" "N"; then
      local active_ssh_port whitelist_ips allowed_ports ip port
      active_ssh_port="$(get_active_ssh_port)"

      ensure_apt_updated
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
      if confirm "Allow active SSH port (${active_ssh_port}/tcp) from anywhere?" "Y"; then
        ufw allow "${active_ssh_port}/tcp" comment "SSH"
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
}

# ==============================================================================
# 8. Expand root partition if unused disk space exists (default: No)
# ==============================================================================
task_expand_disk() {
  local root_dev dev_type parent_name parent_disk part_num
  local disk_bytes used_bytes free_bytes free_mb fs_type

  root_dev="$(findmnt -n -o SOURCE /)"
  dev_type="$(lsblk -no TYPE "$root_dev" 2>/dev/null || true)"

  if [[ "$dev_type" == "part" ]]; then
    parent_name="$(lsblk -no PKNAME "$root_dev")"
    parent_disk="/dev/${parent_name}"
    part_num="$(cat "/sys/class/block/$(basename "$root_dev")/partition")"

    disk_bytes="$(lsblk -b -dn -o SIZE "$parent_disk")"
    used_bytes="$(lsblk -b -n -o SIZE "$parent_disk" | tail -n +2 | awk '{s+=$1} END {print s+0}')"
    free_bytes=$(( disk_bytes - used_bytes ))

    # Trigger if more than ~100 MB of unallocated space exists
    if (( free_bytes > 104857600 )); then
      free_mb=$(( free_bytes / 1024 / 1024 ))
      echo -e "\n=== Disk Space Check ==="
      echo "Detected ~${free_mb} MB of unallocated space on ${parent_disk}."
      if confirm "Expand ${root_dev} to use remaining disk space?" "N"; then
        if ! command -v growpart >/dev/null 2>&1; then
          ensure_apt_updated
          DEBIAN_FRONTEND=noninteractive apt-get install -y cloud-guest-utils
        fi

        growpart "$parent_disk" "$part_num"

        fs_type="$(findmnt -n -o FSTYPE /)"
        case "$fs_type" in
          ext2|ext3|ext4) resize2fs "$root_dev" ;;
          xfs)            xfs_growfs / ;;
          *)              echo "Partition expanded, but automatic resize is not configured for ${fs_type}." ;;
        esac
        df -h /
      fi
    fi
  fi
}

# ==============================================================================
# 9. Disable cloud-init (default: No)
# ==============================================================================
task_disable_cloud_init() {
  if [[ -d /etc/cloud && ! -f /etc/cloud/cloud-init.disabled ]]; then
    echo -e "\n=== Cloud-Init Configuration ==="
    if confirm "Disable cloud-init on future boots?" "N"; then
      touch /etc/cloud/cloud-init.disabled
      echo "cloud-init disabled (/etc/cloud/cloud-init.disabled created)."
    fi
  fi
}

# ==============================================================================
# Main Execution (comment out any task you don't need)
# ==============================================================================
require_debian_or_ubuntu
require_root

task_apt_update_upgrade
task_qemu_guest_agent
task_common_packages
task_swap
task_timezone
task_ssh
task_ufw
task_expand_disk
task_disable_cloud_init

echo -e "\n=== Initialization complete ==="
