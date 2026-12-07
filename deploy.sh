#!/bin/bash
# Installs build/<App>.ipa on the device through TrollStore Lite.
# Usage: ./deploy.sh ChatGPT|Claude
# Env: IPHONE_HOST (default mobile@192.168.29.234), IPHONE_KEY (default ~/.ssh/id_ed25519_iphone7plus),
#      IPHONE_SUDO_PASS (the mobile account's sudo password; prompted for if unset)
#      IPHONE_ROOT_PASS (instead of sudo: run the install as root over SSH with this password, via sshpass;
#                        for devices where mobile has no known password, e.g. the iPhone SE)
set -euo pipefail
cd "$(dirname "$0")"
A=${1:?app name}
HOST=${IPHONE_HOST:-mobile@192.168.29.234}
KEY=${IPHONE_KEY:-$HOME/.ssh/id_ed25519_iphone7plus}
SSH=(ssh -i "$KEY" -o IdentitiesOnly=yes -o ConnectTimeout=10)
REMOTE=/var/jb/var/mobile/wp
HELPER=/var/jb/Applications/TrollStoreLite.app/trollstorehelper
"${SSH[@]}" "$HOST" "mkdir -p $REMOTE"
scp -q -i "$KEY" -o IdentitiesOnly=yes "build/$A.ipa" "$HOST:$REMOTE/$A.ipa"
if [ -n "${IPHONE_ROOT_PASS:-}" ]; then
  SSHPASS="$IPHONE_ROOT_PASS" sshpass -e ssh -o PubkeyAuthentication=no -o ConnectTimeout=10 "root@${HOST#*@}" \
    "$HELPER install $REMOTE/$A.ipa && rm -f $REMOTE/$A.ipa && echo installed $A"
  exit
fi
if [ -z "${IPHONE_SUDO_PASS:-}" ]; then read -rsp "sudo password for $HOST: " IPHONE_SUDO_PASS; echo; fi
printf '%s\n' "$IPHONE_SUDO_PASS" | "${SSH[@]}" "$HOST" \
  "sudo -S -p '' $HELPER install $REMOTE/$A.ipa && rm -f $REMOTE/$A.ipa && echo installed $A"
