#!/usr/bin/env bash
set -euo pipefail

# Fix rhythmic ~6s disconnections (Reason 0x13) on Logitech K380 for Mac (046D:B362)
# caused by kernel/udev/upower sending HIDP GET_REPORT (41 03) on Report ID 3.

readonly TARGET_HEX="850305010906A10205060920"
readonly PATCHED_HEX="850305010906A10205060900"
readonly INPUT_CONF="/etc/bluetooth/input.conf"
readonly MAIN_CONF="/etc/bluetooth/main.conf"
readonly BACKUP_DIR="/var/backups/k380-mac-bt-fix"

fastConnect=false
restoreMode=false

usage() {
  cat << 'USAGE'
Usage: sudo ./fix-k380-mac-bt.sh [OPTIONS]

Options:
  --fast-connect   Also set FastConnectable=true in /etc/bluetooth/main.conf
                   for faster wake-up reconnection from standby.
  --restore        Restore backed-up BlueZ configs and SDP cache files.
  -h, --help       Show this help message.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --fast-connect)
      fastConnect=true
      ;;
    --restore)
      restoreMode=true
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown option '$1'." >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

if [[ $EUID -ne 0 ]]; then
  echo "Error: run this script with sudo." >&2
  exit 1
fi

backupAndEnsureConfig() {
  local confFile="$1" baseName
  baseName="$(basename "$confFile")"
  if [[ -f "$confFile" ]]; then
    if [[ ! -f "${BACKUP_DIR}/${baseName}.bak" && ! -f "${BACKUP_DIR}/${baseName}.absent" ]]; then
      cp -a "$confFile" "${BACKUP_DIR}/${baseName}.bak"
    fi
  else
    if [[ ! -f "${BACKUP_DIR}/${baseName}.bak" && ! -f "${BACKUP_DIR}/${baseName}.absent" ]]; then
      touch "${BACKUP_DIR}/${baseName}.absent"
    fi
    printf "[General]\n" > "$confFile"
    chmod 0644 "$confFile"
  fi
}

setConfigKey() {
  local file="$1" key="$2" value="$3"
  if grep -qE "^[[:space:]]*${key}[[:space:]]*=" "$file"; then
    sed -i -E "s|^[[:space:]]*${key}[[:space:]]*=.*|${key}=${value}|" "$file"
  elif grep -qE "^[[:space:]]*#[[:space:]]*${key}[[:space:]]*=" "$file"; then
    sed -i -E "0,/^[[:space:]]*#[[:space:]]*${key}[[:space:]]*=.*/s||${key}=${value}|" "$file"
  elif grep -qE "^[[:space:]]*\[General\][[:space:]]*$" "$file"; then
    sed -i -E "0,/^[[:space:]]*\[General\][[:space:]]*$/s||&\n${key}=${value}|" "$file"
  else
    printf "\n[General]\n%s=%s\n" "$key" "$value" >> "$file"
  fi
}

checkSolaar() {
  local solaarRunning=false
  local solaarInstalled=false
  local solaarAutostart=false
  local userHome=""
  local userAutostartHidden=false

  if pgrep -x solaar >/dev/null 2>&1 || pgrep -f 'python3?[[:space:]].*/solaar([[:space:]]|$)' >/dev/null 2>&1; then
    solaarRunning=true
  fi

  if command -v solaar >/dev/null 2>&1; then
    solaarInstalled=true
  fi

  if [[ -n "${SUDO_USER:-}" ]]; then
    userHome="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
  fi

  if [[ -n "$userHome" && -f "${userHome}/.config/autostart/solaar.desktop" ]]; then
    if grep -qiE '^[[:space:]]*Hidden[[:space:]]*=[[:space:]]*true' "${userHome}/.config/autostart/solaar.desktop"; then
      userAutostartHidden=true
    else
      solaarAutostart=true
    fi
  fi

  if [[ "$userAutostartHidden" == false && -f "/etc/xdg/autostart/solaar.desktop" ]]; then
    if ! grep -qiE '^[[:space:]]*Hidden[[:space:]]*=[[:space:]]*true' "/etc/xdg/autostart/solaar.desktop"; then
      solaarAutostart=true
    fi
  fi

  if [[ "$solaarRunning" == true || "$solaarInstalled" == true || "$solaarAutostart" == true ]]; then
    echo ""
    echo "WARNING: Solaar detected on this system!"
    [[ "$solaarRunning" == true ]] && echo "  - Running process found in RAM (actively probing /dev/hidraw*)."
    [[ "$solaarInstalled" == true ]] && echo "  - Installed binary found at: $(command -v solaar)"
    [[ "$solaarAutostart" == true ]] && echo "  - Autostart entry is active."
    echo "  Solaar sends Logitech HID++ pings (a2 11 ff 00 1d...) over PSM 19 that also"
    echo "  trigger Reason 0x13 disconnects on the K380 for Mac."
    echo "  Stop and remove it manually if disconnects persist:"
    echo "    pkill -9 -f solaar"
    echo "    sudo apt purge -y solaar && sudo apt autoremove -y"
    echo "    rm -f ~/.config/autostart/solaar.desktop"
    echo ""
  fi
}

restoreBackups() {
  if [[ ! -d "$BACKUP_DIR" ]]; then
    echo "No backups found in ${BACKUP_DIR}." >&2
    exit 1
  fi

  echo "Stopping bluetooth service..."
  systemctl stop bluetooth

  if [[ -f "${BACKUP_DIR}/input.conf.bak" ]]; then
    cp -a "${BACKUP_DIR}/input.conf.bak" "$INPUT_CONF"
    echo "Restored ${INPUT_CONF}"
  elif [[ -f "${BACKUP_DIR}/input.conf.absent" ]]; then
    rm -f "$INPUT_CONF" "${BACKUP_DIR}/input.conf.absent"
    echo "Removed ${INPUT_CONF} (did not exist before fix)"
  fi

  if [[ -f "${BACKUP_DIR}/main.conf.bak" ]]; then
    cp -a "${BACKUP_DIR}/main.conf.bak" "$MAIN_CONF"
    echo "Restored ${MAIN_CONF}"
  elif [[ -f "${BACKUP_DIR}/main.conf.absent" ]]; then
    rm -f "$MAIN_CONF" "${BACKUP_DIR}/main.conf.absent"
    echo "Removed ${MAIN_CONF} (did not exist before fix)"
  fi

  shopt -s nullglob
  local backupFile baseName stripped adapterMac deviceMac targetFile
  for backupFile in "${BACKUP_DIR}"/*__*.cache.bak; do
    baseName="$(basename "$backupFile")"
    stripped="${baseName%.cache.bak}"
    adapterMac="${stripped%%__*}"
    deviceMac="${stripped#*__}"
    targetFile="/var/lib/bluetooth/${adapterMac}/cache/${deviceMac}"
    if [[ -d "$(dirname "$targetFile")" ]]; then
      cp -a "$backupFile" "$targetFile"
      echo "Restored ${targetFile}"
    fi
  done
  shopt -u nullglob

  echo "Restarting bluetooth service..."
  systemctl start bluetooth
  echo "Restore complete. Reconnect your keyboard to apply."
}

if [[ "$restoreMode" == true ]]; then
  restoreBackups
  exit 0
fi

checkSolaar

shopt -s nullglob
cacheFiles=(/var/lib/bluetooth/*/cache/*)
shopt -u nullglob

if [[ ${#cacheFiles[@]} -eq 0 ]]; then
  echo "No BlueZ SDP cache files found. Pair the K380 first." >&2
  exit 1
fi

matchedFiles=()
alreadyPatched=0

for cacheFile in "${cacheFiles[@]}"; do
  [[ -f "$cacheFile" ]] || continue
  if grep -qi "$TARGET_HEX" "$cacheFile"; then
    matchedFiles+=("$cacheFile")
  elif grep -qi "$PATCHED_HEX" "$cacheFile"; then
    alreadyPatched=$((alreadyPatched + 1))
  fi
done

if [[ ${#matchedFiles[@]} -eq 0 ]]; then
  if [[ $alreadyPatched -gt 0 ]]; then
    echo "K380 SDP cache is already patched (${alreadyPatched} device(s))."
  else
    echo "No paired device matching the K380 Report ID 3 battery descriptor was found." >&2
    exit 1
  fi
fi

mkdir -p "$BACKUP_DIR"

echo "Stopping bluetooth service..."
systemctl stop bluetooth

# 1. Ensure UserspaceHID=true and IdleTimeout=0 so BlueZ uses uhid + SDP cache
backupAndEnsureConfig "$INPUT_CONF"
setConfigKey "$INPUT_CONF" "IdleTimeout" "0"
setConfigKey "$INPUT_CONF" "UserspaceHID" "true"
echo "Configured ${INPUT_CONF} (UserspaceHID=true, IdleTimeout=0)."

# 2. Optional: enable FastConnectable=true for faster wake-up from standby
if [[ "$fastConnect" == true ]]; then
  backupAndEnsureConfig "$MAIN_CONF"
  setConfigKey "$MAIN_CONF" "FastConnectable" "true"
  echo "Configured ${MAIN_CONF} (FastConnectable=true)."
fi

# 3. Patch Usage: Battery Strength (09 20) -> Undefined (09 00) on Report ID 3
if [[ ${#matchedFiles[@]} -gt 0 ]]; then
  for cacheFile in "${matchedFiles[@]}"; do
    adapterMac="$(basename "$(dirname "$(dirname "$cacheFile")")")"
    deviceMac="$(basename "$cacheFile")"
    backupFile="${BACKUP_DIR}/${adapterMac}__${deviceMac}.cache.bak"

    [[ -f "$backupFile" ]] || cp -a "$cacheFile" "$backupFile"
    sed -i -E 's/(850305010906[Aa]102050609)20/\100/g' "$cacheFile"
    echo "Patched SDP cache for ${deviceMac} (adapter ${adapterMac})."
  done
fi

echo "Restarting bluetooth service..."
systemctl start bluetooth

echo ""
echo "Done! Press any key on your K380 to reconnect, then verify with:"
echo "  ls -la /sys/class/power_supply/   # should NOT list hid-*-battery"
if [[ "$fastConnect" == true ]]; then
  echo "  sudo btmgmt info | grep 'current settings'   # should include fast-connectable"
fi
