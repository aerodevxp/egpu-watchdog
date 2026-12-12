#!/bin/bash

if [ "$EUID" -ne 0 ]; then
    exec sudo -E bash "$0" "$@"
fi

# Accept IGPU_ID as first argument (e.g., 1002:1638)
IGPU_ID="$1"
[ -z "$IGPU_ID" ] && { echo "Usage: $0 <IGPU_PCI_ID> (e.g., 1002:1638)"; exit 1; }

# Resolve the primary user (first user with UID 1000)
USER_NAME=$(getent passwd 1000 | cut -d: -f1)
USER_HOME=$(getent passwd 1000 | cut -d: -f6)
[ -z "$USER_NAME" ] && { echo "Could not find user with UID 1000"; exit 1; }

# Rewritten by install.sh to wherever docksettings actually lives
DOCK_SCRIPT="$USER_HOME/.docksettings/docksettings.sh"

systemctl stop display-manager
systemctl --machine="${USER_NAME}@.host" --user stop sunshine
pkill sunshine

if [ -f "$USER_HOME/bin/all-ways-egpu" ]; then
    "$USER_HOME/bin/all-ways-egpu" set-compositor-primary internal
else
    echo "WARNING: all-ways-egpu not found, skipping compositor primary switch"
fi

systemctl --machine="${USER_NAME}@.host" --user set-environment MESA_VK_DEVICE_SELECT="$IGPU_ID"

if command -v cardwire >/dev/null 2>&1; then
    sudo -i -u "$USER_NAME" cardwire debug refresh-gpu
else
    echo "WARNING: cardwire not found, skipping GPU refresh"
fi

echo 30000 | sudo tee /sys/class/backlight/*/brightness
udevadm trigger #to avoid duplicate input

if [ -f "$DOCK_SCRIPT" ]; then
    sudo -i -u "$USER_NAME" "$DOCK_SCRIPT" -g igpu || echo "WARNING: docksettings failed"
else
    echo "WARNING: docksettings not found at $DOCK_SCRIPT"
fi

systemctl restart display-manager
sleep 15
systemctl --machine="${USER_NAME}@.host" --user start sunshine
