#!/bin/bash
set -u

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; }
tty_read() { read -rp "$1" "$2" < /dev/tty; }

BASE_URL="https://raw.githubusercontent.com/aerodevxp/egpu-watchdog/refs/heads/main"

if [ "$EUID" -ne 0 ]; then
    error "Run as root: curl -fsSL $BASE_URL/install.sh | sudo bash"
    exit 1
fi

for cmd in lspci systemctl getent sed; do
    command -v "$cmd" >/dev/null 2>&1 || { error "Required command not found: $cmd"; exit 1; }
done

if command -v curl >/dev/null 2>&1; then
    FETCH_CMD="curl -fsSL"
elif command -v wget >/dev/null 2>&1; then
    FETCH_CMD="wget -qO-"
else
    error "curl or wget is required"
    exit 1
fi

# ============================================================
# Target user
# ============================================================
if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    USER_NAME="$SUDO_USER"
else
    USER_NAME=$(getent passwd 1000 | cut -d: -f1)
fi
[ -z "$USER_NAME" ] && { error "Could not determine target user"; exit 1; }
USER_HOME=$(getent passwd "$USER_NAME" | cut -d: -f6)
[ -z "$USER_HOME" ] && { error "No home directory for $USER_NAME"; exit 1; }
info "Primary user: ${CYAN}$USER_NAME${NC} (${CYAN}$USER_HOME${NC})"

# ============================================================
# Exec location
# /usr/local/bin is normal, but rpm-ostree images (Bazzite,
# Silverblue, Kinoite) keep /usr immutable. Fall back to /var/lib.
# ============================================================
is_ro() {
    command -v findmnt >/dev/null 2>&1 || return 1
    findmnt -no OPTIONS -T "$1" 2>/dev/null | tr ',' '\n' | grep -qx ro
}

if [ ! -d /usr/local/bin ] || is_ro /usr/local/bin; then
    EXEC_DIR="/var/lib/egpu-watcher"
    EXEC_MODE="varlib"
    warn "/usr/local/bin is missing or read-only (immutable root image)."
    warn "Installing the watcher to $EXEC_DIR instead."
else
    EXEC_DIR="/usr/local/bin"
    EXEC_MODE="usr"
fi
EXEC_PATH="$EXEC_DIR/egpu-watcher.sh"
STATE_FILE="/var/lib/egpu-watcher.state"
info "Exec location: ${CYAN}$EXEC_PATH${NC}"

# ============================================================
# Existing install — reuse values so a re-run needs no hardware
# ============================================================
EXISTING_WATCHER=""
for p in /var/lib/egpu-watcher/egpu-watcher.sh /usr/local/bin/egpu-watcher.sh; do
    [ -f "$p" ] && { EXISTING_WATCHER="$p"; break; }
done

CUR_EGPU_ID=""; CUR_IGPU_ID=""; CUR_DOCK=""; CUR_AWE=""
if [ -n "$EXISTING_WATCHER" ]; then
    CUR_EGPU_ID=$(sed -n 's/^EGPU_ID="\([^"]*\)".*/\1/p' "$EXISTING_WATCHER" | head -1)
    CUR_IGPU_ID=$(sed -n 's/^IGPU_ID="\([^"]*\)".*/\1/p' "$EXISTING_WATCHER" | head -1)
fi
for s in "$USER_HOME/bin/switch-egpu.sh" "$USER_HOME/bin/switch-internal.sh"; do
    [ -f "$s" ] || continue
    d=$(sed -n 's/^DOCK_SCRIPT="\([^"]*\)".*/\1/p' "$s" | head -1)
    [ -n "$d" ] && CUR_DOCK="$d"
    a=$(grep -oE '"[^"]*all-ways-egpu"' "$s" | head -1 | tr -d '"')
    [ -n "$a" ] && CUR_AWE="$a"
done

if [ -n "$EXISTING_WATCHER" ]; then
    info "Found existing install: ${CYAN}$EXISTING_WATCHER${NC}"
    [ -n "$CUR_EGPU_ID" ] && info "  current eGPU ID: $CUR_EGPU_ID"
    [ -n "$CUR_IGPU_ID" ] && info "  current iGPU ID: $CUR_IGPU_ID"
    [ -n "$CUR_DOCK" ]    && info "  current docksettings: $CUR_DOCK"
fi

systemctl stop egpu-watcher.service 2>/dev/null || true

# ============================================================
# Download
# ============================================================
TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

info "Downloading scripts..."
$FETCH_CMD "$BASE_URL/usr/local/bin/egpu-watcher.sh"        > "$TMPDIR/egpu-watcher.sh"   || { error "Failed: egpu-watcher.sh"; exit 1; }
$FETCH_CMD "$BASE_URL/homedir/bin/switch-egpu.sh"           > "$TMPDIR/switch-egpu.sh"    || { error "Failed: switch-egpu.sh"; exit 1; }
$FETCH_CMD "$BASE_URL/homedir/bin/switch-internal.sh"       > "$TMPDIR/switch-internal.sh" || { error "Failed: switch-internal.sh"; exit 1; }
$FETCH_CMD "$BASE_URL/etc/systemd/system/egpu-watcher.service" > "$TMPDIR/egpu-watcher.service" || { error "Failed: unit file"; exit 1; }
info "Downloaded."

# ============================================================
# Docksettings
# ============================================================
echo ""
echo -e "${CYAN}=== Dock Settings ===${NC}"
echo "Docksettings swaps tracked configs and shader caches per GPU."
echo ""

DOCKSETTINGS_INPUT=""
DOCKSETTINGS_SCRIPT=""
DOCKSETTINGS_DIR=""

if [ -n "$CUR_DOCK" ] && [ -f "$CUR_DOCK" ]; then
    echo "  1. Enter a path to change it"
    echo "  2. Press Enter to keep the current one"
    echo "  3. Type 'clone' to re-clone to ~/.docksettings"
    echo "  4. Type 'skip'"
    tty_read "Choice [Enter=keep]: " DOCKSETTINGS_INPUT || true
    if [ -z "$DOCKSETTINGS_INPUT" ]; then
        DOCKSETTINGS_SCRIPT="$CUR_DOCK"
        DOCKSETTINGS_DIR="$(dirname "$CUR_DOCK")"
        info "Keeping ${CYAN}$CUR_DOCK${NC}"
    fi
else
    echo "  1. Enter a path to your docksettings directory or script"
    echo "  2. Press Enter to clone from GitHub to ~/.docksettings"
    echo "  3. Type 'skip' to skip (game settings won't be switched)"
    tty_read "Choice [Enter=clone/skip]: " DOCKSETTINGS_INPUT || true
fi

if [ "$DOCKSETTINGS_INPUT" = "skip" ]; then
    warn "Docksettings skipped."
elif [ "$DOCKSETTINGS_INPUT" = "clone" ] ||
     { [ -z "$DOCKSETTINGS_INPUT" ] && [ -z "$DOCKSETTINGS_SCRIPT" ]; }; then
    DOCKSETTINGS_DIR="$USER_HOME/.docksettings"
    command -v git >/dev/null 2>&1 || { error "git required to clone"; exit 1; }
    if [ -d "$DOCKSETTINGS_DIR/.git" ]; then
        info "Updating existing clone..."
        sudo -u "$USER_NAME" git -C "$DOCKSETTINGS_DIR" pull --ff-only ||
            warn "Pull failed; using working tree as-is."
    else
        info "Cloning to ${CYAN}$DOCKSETTINGS_DIR${NC}..."
        sudo -u "$USER_NAME" git clone https://github.com/aerodevxp/egpudocksettings "$DOCKSETTINGS_DIR" ||
            { error "Clone failed"; exit 1; }
    fi
elif [ -n "$DOCKSETTINGS_INPUT" ]; then
    DOCKSETTINGS_INPUT="${DOCKSETTINGS_INPUT/#\~/$USER_HOME}"
    if [ -f "$DOCKSETTINGS_INPUT" ] && [ "${DOCKSETTINGS_INPUT##*.}" = "sh" ]; then
        DOCKSETTINGS_SCRIPT="$DOCKSETTINGS_INPUT"
        DOCKSETTINGS_DIR="$(dirname "$DOCKSETTINGS_INPUT")"
    else
        DOCKSETTINGS_DIR="$DOCKSETTINGS_INPUT"
    fi
fi

if [ -n "$DOCKSETTINGS_DIR" ] && [ -z "$DOCKSETTINGS_SCRIPT" ]; then
    if [ -f "$DOCKSETTINGS_DIR/docksettings.sh" ]; then
        DOCKSETTINGS_SCRIPT="$DOCKSETTINGS_DIR/docksettings.sh"
    else
        DOCKSETTINGS_SCRIPT=$(find "$DOCKSETTINGS_DIR" -name docksettings.sh -type f 2>/dev/null | head -1)
    fi
    if [ -z "$DOCKSETTINGS_SCRIPT" ]; then
        warn "No docksettings.sh under $DOCKSETTINGS_DIR — settings switch disabled."
    fi
fi
[ -n "$DOCKSETTINGS_SCRIPT" ] && DOCKSETTINGS_SCRIPT="$(readlink -f "$DOCKSETTINGS_SCRIPT")"

# ============================================================
# all-ways-egpu
# ============================================================
echo ""
echo -e "${CYAN}=== all-ways-egpu ===${NC}"
ALL_WAYS_EGPU=""
if [ -n "$CUR_AWE" ]; then
    case "$CUR_AWE" in
        '$USER_HOME'*) ALL_WAYS_EGPU="${CUR_AWE/\$USER_HOME/$USER_HOME}" ;;
        *)             ALL_WAYS_EGPU="$CUR_AWE" ;;
    esac
    [ -f "$ALL_WAYS_EGPU" ] || ALL_WAYS_EGPU=""
fi
[ -z "$ALL_WAYS_EGPU" ] && ALL_WAYS_EGPU=$(command -v all-ways-egpu 2>/dev/null || true)
for path in "$USER_HOME/bin/all-ways-egpu" /usr/local/bin/all-ways-egpu /usr/bin/all-ways-egpu; do
    [ -z "$ALL_WAYS_EGPU" ] && [ -f "$path" ] && ALL_WAYS_EGPU="$path"
done

if [ -n "$ALL_WAYS_EGPU" ]; then
    info "Using all-ways-egpu: ${CYAN}$ALL_WAYS_EGPU${NC}"
else
    warn "all-ways-egpu not found — compositor primary switch will be skipped."
    warn "MESA_VK_DEVICE_SELECT still handles Vulkan device selection."
    warn "Install from: https://github.com/ewagner12/all-ways-egpu"
fi

# ============================================================
# GPU IDs
# ============================================================
echo ""
echo -e "${CYAN}=== GPU Detection ===${NC}"
echo "Detected GPUs:"
lspci -nn | grep -E 'VGA|3D|Display' || true
echo ""
[ -z "$CUR_EGPU_ID" ] &&
    warn "No eGPU on the bus and no previous value — dock it, or type the ID if you know it."

EGPU_ID=""
tty_read "Enter your eGPU PCI ID${CUR_EGPU_ID:+ [$CUR_EGPU_ID]}: " EGPU_ID || true
EGPU_ID="${EGPU_ID:-$CUR_EGPU_ID}"
[ -z "$EGPU_ID" ] && { error "eGPU PCI ID is required"; exit 1; }

DETECTED_IGPU=""
while read -r id; do
    [ "$id" = "$EGPU_ID" ] && continue
    DETECTED_IGPU="$id"
    break
done < <(lspci -nn | grep -E 'VGA|3D|Display' |
         grep -oE '\[[0-9a-f]{4}:[0-9a-f]{4}\]' | tr -d '[]')

IGPU_DEFAULT="${CUR_IGPU_ID:-$DETECTED_IGPU}"
IGPU_ID=""
tty_read "Enter your iGPU PCI ID${IGPU_DEFAULT:+ [$IGPU_DEFAULT]}: " IGPU_ID || true
IGPU_ID="${IGPU_ID:-$IGPU_DEFAULT}"
[ -z "$IGPU_ID" ] && { error "iGPU PCI ID is required"; exit 1; }

# ============================================================
# Summary
# ============================================================
echo ""
echo -e "${CYAN}=== Summary ===${NC}"
echo "  User:          $USER_NAME"
echo "  Home:          $USER_HOME"
echo "  eGPU ID:       $EGPU_ID"
echo "  iGPU ID:       $IGPU_ID"
echo "  Watcher:       $EXEC_PATH ($EXEC_MODE)"
echo "  State file:    $STATE_FILE"
echo "  Dock Settings: ${DOCKSETTINGS_SCRIPT:-skipped}"
echo "  all-ways-egpu: ${ALL_WAYS_EGPU:-NOT FOUND}"
echo "  Service runs:  as root"
echo ""

CONFIRM=""
tty_read "Proceed? (y/N): " CONFIRM || true
case "$CONFIRM" in y|Y) ;; *) echo "Aborted."; exit 0 ;; esac

# ============================================================
# Patch
# ============================================================
info "Patching..."

WATCHER="$TMPDIR/egpu-watcher.sh"
SW_EGPU="$TMPDIR/switch-egpu.sh"
SW_INT="$TMPDIR/switch-internal.sh"
SERVICE="$TMPDIR/egpu-watcher.service"
ALL_FILES=("$WATCHER" "$SW_EGPU" "$SW_INT")

sed -i "s/^EGPU_ID=\"[^\"]*\".*/EGPU_ID=\"$EGPU_ID\"/" "$WATCHER"
sed -i "s/^IGPU_ID=\"[^\"]*\".*/IGPU_ID=\"$IGPU_ID\"/" "$WATCHER"
sed -i '/^systemctl stop display-manager$/d' "$WATCHER"
sed -i "s|^STATE_FILE=.*|STATE_FILE=\"$STATE_FILE\"|" "$WATCHER"
sed -i 's|sudo "$USER_HOME/bin/switch-egpu.sh"|"$USER_HOME/bin/switch-egpu.sh"|' "$WATCHER"
sed -i 's|sudo "$USER_HOME/bin/switch-internal.sh"|"$USER_HOME/bin/switch-internal.sh"|' "$WATCHER"
sed -i 's|sudo tee|tee|g' "$WATCHER"

if [ -n "$DOCKSETTINGS_SCRIPT" ]; then
    for f in "${ALL_FILES[@]}"; do
        sed -i "s|^DOCK_SCRIPT=.*|DOCK_SCRIPT=\"$DOCKSETTINGS_SCRIPT\"|" "$f"
    done
    for f in "${ALL_FILES[@]}"; do
        grep -qF "DOCK_SCRIPT=\"$DOCKSETTINGS_SCRIPT\"" "$f" ||
            { error "DOCK_SCRIPT patch failed in $(basename "$f")"; exit 1; }
    done
    info "DOCK_SCRIPT set in all three scripts."
else
    info "Docksettings skipped — DOCK_SCRIPT left at the default (guarded, no-op)."
fi

if [ -n "$ALL_WAYS_EGPU" ] && [ "$ALL_WAYS_EGPU" != "$USER_HOME/bin/all-ways-egpu" ]; then
    for f in "$SW_EGPU" "$SW_INT"; do
        sed -i "s|\"\$USER_HOME/bin/all-ways-egpu\"|\"$ALL_WAYS_EGPU\"|g" "$f"
    done
    info "all-ways-egpu path rewritten."
fi

sed -i '/^User=/d;/^Group=/d;/^Environment=/d' "$SERVICE"
sed -i "s|^ExecStart=.*|ExecStart=$EXEC_PATH|" "$SERVICE"

for f in "${ALL_FILES[@]}"; do
    bash -n "$f" || { error "Syntax error in $(basename "$f")"; exit 1; }
done
info "Syntax OK."

# ============================================================
# Install
# ============================================================
mkdir -p "$USER_HOME/bin"
chown "$USER_NAME":"$USER_NAME" "$USER_HOME/bin"

mkdir -p "$EXEC_DIR"
cp "$WATCHER" "$EXEC_PATH"
chmod 755 "$EXEC_PATH"
chown root:root "$EXEC_PATH"

if [ "$EXEC_MODE" = "varlib" ]; then
    if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled; then
        if command -v semanage >/dev/null 2>&1; then
            semanage fcontext -a -t bin_t "$EXEC_DIR(/.*)?" 2>/dev/null ||
                semanage fcontext -m -t bin_t "$EXEC_DIR(/.*)?" 2>/dev/null
            restorecon -Rv "$EXEC_DIR" 2>/dev/null
            info "SELinux label bin_t set (persistent)."
        else
            chcon -t bin_t "$EXEC_PATH"
            warn "Used chcon (not persistent). For a persistent label install policycoreutils-python-utils."
        fi
    fi
fi

cp "$SW_EGPU" "$USER_HOME/bin/switch-egpu.sh"
chmod 755 "$USER_HOME/bin/switch-egpu.sh"
chown "$USER_NAME":"$USER_NAME" "$USER_HOME/bin/switch-egpu.sh"

cp "$SW_INT" "$USER_HOME/bin/switch-internal.sh"
chmod 755 "$USER_HOME/bin/switch-internal.sh"
chown "$USER_NAME":"$USER_NAME" "$USER_HOME/bin/switch-internal.sh"

cp "$SERVICE" /etc/systemd/system/egpu-watcher.service
chmod 644 /etc/systemd/system/egpu-watcher.service

# ============================================================
# Sudoers
# ============================================================
SUDOERS_FILE=/etc/sudoers.d/egpu-watcher
{
    echo "# eGPU watcher — passwordless switch invocation"
    for s in "$USER_HOME/bin/switch-egpu.sh" "$USER_HOME/bin/switch-internal.sh"; do
        echo "$USER_NAME ALL=(ALL) NOPASSWD: $s"
        echo "$USER_NAME ALL=(ALL) NOPASSWD: /usr/bin/bash $s"
    done
    [ -n "$ALL_WAYS_EGPU" ] && echo "$USER_NAME ALL=(ALL) NOPASSWD: $ALL_WAYS_EGPU"
} > "$SUDOERS_FILE"
chmod 440 "$SUDOERS_FILE"

if command -v visudo >/dev/null 2>&1; then
    visudo -cf "$SUDOERS_FILE" >/dev/null 2>&1 &&
        info "Sudoers validated." ||
        { warn "Sudoers invalid, removing."; rm -f "$SUDOERS_FILE"; }
fi

# ============================================================
# Enable
# ============================================================
systemctl daemon-reload
systemctl enable egpu-watcher.service

echo ""
info "=== Installed ==="
echo "  $EXEC_PATH"
echo "  $USER_HOME/bin/switch-egpu.sh"
echo "  $USER_HOME/bin/switch-internal.sh"
echo "  /etc/systemd/system/egpu-watcher.service"
echo "  $SUDOERS_FILE"
echo ""
echo "  eGPU $EGPU_ID / iGPU $IGPU_ID"
echo "  docksettings: ${DOCKSETTINGS_SCRIPT:-skipped}"
echo "  all-ways-egpu: ${ALL_WAYS_EGPU:-NOT FOUND}"
echo ""
[ "$EXEC_MODE" = "varlib" ] && echo "NOTE: immutable root — installed to $EXEC_DIR, ExecStart rewritten."
[ -z "$ALL_WAYS_EGPU" ] && echo "NOTE: no all-ways-egpu; compositor switch disabled."
echo ""
echo "Start with: systemctl start egpu-watcher.service"
echo "Watch with: tail -f /var/log/egpu-watcher.log"
echo "Audio sink is hardcoded in switch-egpu.sh — check with: pactl list short sinks"
