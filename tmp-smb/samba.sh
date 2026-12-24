#!/usr/bin/env bash
# Run a stock Linux Samba in Docker and mount its shares. usage: samba.sh up|remount
set -euo pipefail
P='Pw-12345-x'
mnt() { for s in plain fruit; do mkdir -p "$HOME/smb-$s"; mount_smbfs "//probe:${P}@127.0.0.1:4455/$s" "$HOME/smb-$s"; done; mount | grep smbfs; }
case "$1" in
  up)
    sw_vers
    docker run -d --name samba -p 4455:445 -v smbdata:/data debian:trixie sleep infinity
    docker exec -i samba bash -e <<EOF
apt-get -qq update && apt-get -qq install -y samba samba-vfs-modules attr >/dev/null
smbd --version
useradd -M probe; printf '$P\n$P\n' | smbpasswd -s -a probe
mkdir -p /data/plain /data/fruit; chown probe /data/*; chmod 777 /data/*
cat > /etc/samba/smb.conf <<CONF
[global]
security = user
disable spoolss = yes
[plain]
path = /data/plain
read only = no
[fruit]
path = /data/fruit
read only = no
vfs objects = catia fruit streams_xattr
fruit:metadata = stream
CONF
smbd -D
EOF
    sleep 3; mnt; smbutil statshares -a | head -80 ;;
  remount)
    for s in plain fruit; do umount "$HOME/smb-$s"; done; sleep 2; mnt
    for s in plain fruit; do
      echo "--- $s: client after remount"; ls -lO "$HOME/smb-$s"
      echo "--- $s: server attribute"
      docker exec samba bash -c "cd /data/$s && for f in *; do echo \"\$f \$(getfattr --only-values -n user.DOSATTRIB \"\$f\" 2>/dev/null | od -An -tx1 | tr -d '\n')\"; done"
    done ;;
esac
