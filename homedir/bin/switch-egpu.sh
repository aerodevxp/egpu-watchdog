#!/bin/bash
if [ "$EUID" -ne 0 ]; then
    exec sudo -E bash "$0" "$@"
fi

EGPU_ID="$1"
NO_APPLY=false

for arg in "$@"; do
    [ "$arg" = "--no-apply" ] && NO_APPLY=true
done

[ -z "$EGPU_ID" ] && { echo "Usage: $0 <EGPU_PCI_ID> [--no-apply]"; exit 1; }

USER_NAME=$(getent passwd 1000 | cut -d: -f1)
USER_HOME=$(getent passwd 1000 | cut -d: -f6)
[ -z "$USER_NAME" ] && { echo "Could not find user with UID 1000"; exit 1; }

# Rewritten by install.sh to wherever docksettings actually lives
DOCK_SCRIPT="$USER_HOME/.docksettings/docksettings.sh"

systemctl stop display-manager

systemctl --machine="${USER_NAME}@.host" --user stop sunshine
pkill sunshine

if [ -f "$USER_HOME/bin/all-ways-egpu" ]; then
    "$USER_HOME/bin/all-ways-egpu" set-compositor-primary egpu
else
    echo "WARNING: all-ways-egpu not found, skipping compositor primary switch"
fi

systemctl --machine="${USER_NAME}@.host" --user set-environment MESA_VK_DEVICE_SELECT="${EGPU_ID}"
sleep 1

# audio — change this sink for your eGPU (pactl list short sinks)
sudo -i -u "$USER_NAME" pactl set-default-sink alsa_output.pci-0000_08_00.1.hdmi-stereo-extra3

if [ "$NO_APPLY" = false ]; then
    if [ -f "$DOCK_SCRIPT" ]; then
        sudo -i -u "$USER_NAME" "$DOCK_SCRIPT" -g egpu || echo "WARNING: docksettings failed"
    else
        echo "WARNING: docksettings not found at $DOCK_SCRIPT"
    fi
fi

echo 0 | tee /sys/class/backlight/*/brightness

systemctl restart display-manager

sleep 30
systemctl --machine="${USER_NAME}@.host" --user start sunshine
