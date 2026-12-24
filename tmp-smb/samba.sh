#!/usr/bin/env bash
# Run a stock Linux Samba in Docker and probe shares set up like various NAS boxes.
set -euo pipefail
P='Pw-12345-x'; SHARES="${SHARES:-plain fruit netatalk nolease}"
mnt() { for s in $SHARES; do mkdir -p "$HOME/smb-$s"; mount_smbfs "//probe:${P}@127.0.0.1:4455/$s" "$HOME/smb-$s"; done; }
case "$1" in
  up)
    sw_vers
    docker run -d --name samba -p 4455:445 -v smbdata:/data debian:trixie sleep infinity
    docker exec -i samba bash -e <<EOF
apt-get -qq update && apt-get -qq install -y samba samba-vfs-modules attr >/dev/null
smbd --version
useradd -M probe; printf '$P\n$P\n' | smbpasswd -s -a probe
for s in $SHARES; do mkdir -p /data/\$s; chown probe /data/\$s; chmod 777 /data/\$s; done
cat > /etc/samba/smb.conf <<CONF
[global]
security = user
disable spoolss = yes
read only = no
[plain]
path = /data/plain
[fruit]
path = /data/fruit
vfs objects = catia fruit streams_xattr
fruit:metadata = stream
force create mode = 0777
[netatalk]
path = /data/netatalk
vfs objects = catia fruit streams_xattr acl_xattr
fruit:metadata = netatalk
fruit:resource = file
force create mode = 0777
[nolease]
path = /data/nolease
oplocks = no
level2 oplocks = no
[nodosattr]
path = /data/nodosattr
store dos attributes = no
[mapped]
path = /data/mapped
store dos attributes = no
map hidden = yes
force create mode = 0777
CONF
smbd -D
EOF
    sleep 3; mnt; mount | grep smbfs ;;
  probe)
    swiftc -o "$RUNNER_TEMP/matrix" tmp-smb/matrix.swift
    for s in $SHARES; do
      echo "=== $s"; "$RUNNER_TEMP/matrix" "$HOME/smb-$s"
      umount -f "$HOME/smb-$s"; sleep 2
      mount_smbfs "//probe:${P}@127.0.0.1:4455/$s" "$HOME/smb-$s"
      echo "--- $s: after a fresh mount, hidden / wrong date / total"
      for d in "$HOME/smb-$s"/*/; do
        ls -lOT "$d" | awk -v d="$(basename "$d")" 'NR>1{t++; if ($5 ~ /hidden/) h++; if ($0 !~ /Jul 24 .* 2020/) b++} END{printf "%-26s %d / %d / %d\n", d, h, b, t}'
      done
    done ;;
esac
