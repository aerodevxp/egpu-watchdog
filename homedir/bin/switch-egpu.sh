#!/bin/bash
if [ "$EUID" -ne 0 ]; then
    exec sudo -E bash "$0" "$@"
fi

EGPU_ID="$1"
NO_APPLY=false

# Check for --no-apply flag
for arg in "$@"; do
    [ "$arg" = "--no-apply" ] && NO_APPLY=true
done

[ -z "$EGPU_ID" ] && { echo "Usage: $0 <EGPU_PCI_ID> [--no-apply]"; exit 1; }

USER_NAME=$(getent passwd 1000 | cut -d: -f1)
USER_HOME=$(getent passwd 1000 | cut -d: -f6)
[ -z "$USER_NAME" ] && { echo "Could not find user with UID 1000"; exit 1; }

systemctl stop display-manager

#HARDWARE SWITCH
systemctl --machine="${USER_NAME}@.host" --user stop sunshine
pkill sunshine
#For supported versions
sudo "$USER_HOME/bin/all-ways-egpu" set-compositor-primary egpu
#For all the rest
systemctl --machine="${USER_NAME}@.host" --user set-environment MESA_VK_DEVICE_SELECT="${EGPU_ID}"
sleep 1

# audio
sudo -i -u "$USER_NAME" pactl set-default-sink alsa_output.pci-0000_08_00.1.hdmi-stereo-extra3

#SETTINGS (CHANGE THIS PATH TO YOUR DOCKSETTINGS LOCATION)
if [ "$NO_APPLY" = false ]; then
    sudo -i -u "$USER_NAME" "$USER_HOME/bin/egpudocksettings-main/docksettings.sh" -g egpu
fi

echo 0 | sudo tee /sys/class/backlight/*/brightness

systemctl restart display-manager

# sunshine
sleep 30
systemctl --machine="${USER_NAME}@.host" --user start sunshine
