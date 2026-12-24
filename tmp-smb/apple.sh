#!/usr/bin/env bash
# Mount a share from macOS's own SMB server on this runner. usage: apple.sh up|remount|list
set -euo pipefail
P='Pw-12345-x'; D=/Users/Shared/smbprobe; M="$HOME/smbmnt"
mnt() { mkdir -p "$M"; mount_smbfs "//smbt:${P}@127.0.0.1/probe" "$M"; mount | grep smbfs; }
case "$1" in
  up)
    sw_vers
    sudo sysadminctl -addUser smbt -password "$P" 2>&1 | tail -2
    sudo pwpolicy -u smbt -sethashtypes SMB-NT on || true
    sudo dscl . -passwd /Users/smbt "$P"
    sudo mkdir -p "$D"; sudo chown smbt "$D"; sudo chmod 777 "$D"
    sudo sharing -a "$D" -S probe -n probe
    sudo launchctl enable system/com.apple.smbd
    sudo launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.smbd.plist || true
    sudo launchctl kickstart -k system/com.apple.smbd || true
    sleep 4; mnt; smbutil statshares -m "$M" | head -30 ;;
  remount) umount "$M"; sleep 2; mnt; ls -lO "$M"; echo "--- server side"; ls -lO "$D" ;;
esac
