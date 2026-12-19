#!/bin/bash
# install.sh <tablet-address> — copy build/homepad to the tablet's AppLoad folder over SSH.
#   e.g. ./install.sh 10.11.99.1        (USB cable)   or   ./install.sh 192.168.1.50   (Wi-Fi, after rm-ssh-over-wlan on)
# Installs config.example.qml as config.qml only if the tablet doesn't have one yet, so your settings are never overwritten.
# Afterwards open AppLoad's menu and tap Reload (no need to restart the tablet's UI).
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
TABLET=${1:?usage: ./install.sh <tablet address>}
SSH="ssh ${SSH_OPTS:-} root@$TABLET"
DEST=/home/root/xovi/exthome/appload/homepad
[ -f "$HERE/build/homepad/resources.rcc" ] || "$HERE/build.sh"
$SSH "mkdir -p $DEST"
tar -C "$HERE/build/homepad" -cf - . | $SSH "tar -C $DEST -xf - && chmod 644 $DEST/*"
if ! $SSH "test -f $DEST/config.qml"; then
  $SSH "cat > $DEST/config.qml && chmod 600 $DEST/config.qml" < "$HERE/config.example.qml"
  echo "Installed an example config. Now edit it on the tablet:  ssh root@$TABLET  vi $DEST/config.qml"
fi
echo "Done. On the tablet: AppLoad menu → Reload, then open HomePad."
