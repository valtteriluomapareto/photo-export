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
  check)
    s=fruit; M="$HOME/smb-$s"
    again() { umount -f "$M"; sleep 2; mount_smbfs "//probe:${P}@127.0.0.1:4455/$s" "$M"; }
    hidden() { ls -lO "$M/$1" | awk 'NR>1 && $5 ~ /hidden/{h++} END{print h+0}'; }
    again
    c=$(hidden control); f=$(hidden fixed)
    good=$(stat -f '%B %m %z' "$M"/fixed/*.jpg | grep -c '^1595592000 1595592000 100000$')
    left=$(find "$M" -name '.photo-export-*' | wc -l | tr -d ' ')
    echo "after remount: old code $c of 50 hidden, fixed $f of 50 hidden, fixed with right dates and size $good, leftover stages $left"
    chflags -R nohidden "$M/control"; again
    w=$(hidden control); echo "after chflags -R nohidden and remount: $w hidden"
    [ "$c" -gt 0 ] && [ "$f" = 0 ] && [ "$good" = 50 ] && [ "$left" = 0 ] && [ "$w" = 0 ] ;;
esac
