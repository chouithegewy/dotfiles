#!/usr/bin/env bash
# Post-install setup for Debian on an Intel Chromebook running MrChromebox UEFI
# firmware: a lightweight i3 desktop (no display manager) plus a pentest
# toolkit. Tested targets: Acer R11 CB5-132T (CYAN), Toshiba CB35-B (SWANKY).
#
# Start from a minimal Debian install ("standard system utilities" only), log
# in at the text console as your normal user, then:
#   bash setup-chromebook.sh                       # i3 + all tools + dotfiles
#   bash setup-chromebook.sh --tools recon,wireless --no-dotfiles
#   bash setup-chromebook.sh --desktop none --tools all --kali
#   bash setup-chromebook.sh --help
#
# Safe to re-run: every step checks before changing anything twice.
set -euo pipefail

# ---------------------------------------------------------------- defaults --
DESKTOP=i3                 # i3 | none
TOOLS=all                  # comma list of groups, or all / none
MOD=auto                   # alt | super | auto (dotfiles' choice, else super)
KEYMAP=auto                # legacy | none | auto (detect)
DOTFILES_SRC=https://github.com/chouithegewy/dotfiles.git   # URL, path, or none
DOTFILES_DIR="$HOME/dotfiles"
BROWSER=firefox-esr        # firefox-esr | chromium | none
ZRAM=auto                  # on | off | auto (on below 8 GB RAM)
COUNTRY=""                 # two-letter Wi-Fi country code, e.g. US
AUTOLOGIN=0
REMOVE_DESKTOP=0
KALI=0
UPGRADE=1

# Files linked from the dotfiles repo (repo-relative -> home-relative).
# The i3 config is copied and adapted instead, because the big machines use
# a terminal and touchpad settings these Chromebooks don't have.
DOTFILE_LINKS=(
  "dotfiles/x/.Xresources:.Xresources"
  "dotfiles/i3status/config:.config/i3status/config"
  "dotfiles/tmux/.tmux.conf:.tmux.conf"
  "dotfiles/git/.gitconfig:.gitconfig"
  "dotfiles/inputrc/.inputrc:.inputrc"
)

# ------------------------------------------------------------- tool groups --
declare -A TOOL_GROUPS=(
  [recon]="nmap masscan arp-scan netdiscover tcpdump tshark netcat-openbsd socat dnsutils whois traceroute mtr-tiny"
  [mitm]="ettercap-text-only bettercap"
  [wireless]="aircrack-ng hcxdumptool hcxtools reaver bully pixiewps mdk4 iw wireless-tools rfkill wavemon macchanger"
  [bluetooth]="bluez bluez-tools"
  [web]="sqlmap gobuster ffuf nikto whatweb"
  [passwords]="hydra john hashcat wordlists"
  [python]="python3-impacket python3-scapy python3-pip pipx"
)
GROUP_ORDER=(recon mitm wireless bluetooth web passwords python)

usage() {
  cat <<EOF
Usage: bash $0 [options]

  --desktop i3|none        Desktop to set up (default: $DESKTOP). "none" = console only.
  --tools LIST             Comma list of tool groups, or all / none (default: $TOOLS).
                           Groups: ${GROUP_ORDER[*]}
  --list-tools             Show what each tool group installs, then exit.
  --kali                   Also create a Kali container (distrobox, ~3-4 GB of disk).
  --mod alt|super          i3 modifier key. Default: whatever your dotfiles use (Alt),
                           or Super (the Search key) without dotfiles.
  --keymap legacy|none     Top-row key mapping. Default: detected (legacy = top row
                           sends F1-F10; it gets mapped to the printed actions).
  --dotfiles URL|PATH      Dotfiles repo to take i3/X/tmux/git config from
                           (default: $DOTFILES_SRC).
  --no-dotfiles            Use stock configs instead.
  --browser NAME|none      firefox-esr (default), chromium, or none.
  --zram on|off            Compressed swap in RAM (default: on when RAM < 8 GB).
  --country CC             Wi-Fi country code (e.g. US). Without it Linux uses a
                           cautious default and may not see some router channels.
  --remove-desktop         Remove an existing desktop (Xfce, GNOME, KDE, LXQt...) and its
                           login screen, so tty1 + startx/i3 is all that's left.
                           Run it from a text console (Ctrl+Alt+F2) or SSH, not
                           inside the desktop: removing it ends that session.
  --autologin              Log in automatically on tty1 (straight into i3).
  --no-upgrade             Skip the final apt full-upgrade.
  -h, --help               This help.
EOF
}

die() { echo "error: $*" >&2; exit 1; }
say() { echo; echo "[*] $*"; }
note() { echo "    $*"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --desktop)     DESKTOP=${2:?}; shift ;;
    --tools)       TOOLS=${2:?}; shift ;;
    --list-tools)  for g in "${GROUP_ORDER[@]}"; do printf '%-10s %s\n' "$g" "${TOOL_GROUPS[$g]}"; done; exit 0 ;;
    --kali)        KALI=1 ;;
    --mod)         MOD=${2:?}; shift ;;
    --keymap)      KEYMAP=${2:?}; shift ;;
    --dotfiles)    DOTFILES_SRC=${2:?}; shift ;;
    --no-dotfiles) DOTFILES_SRC=none ;;
    --browser)     BROWSER=${2:?}; shift ;;
    --zram)        ZRAM=${2:?}; shift ;;
    --country)     COUNTRY=${2:?}; shift ;;
    --autologin)   AUTOLOGIN=1 ;;
    --remove-desktop) REMOVE_DESKTOP=1 ;;
    --no-upgrade)  UPGRADE=0 ;;
    -h|--help)     usage; exit 0 ;;
    *)             usage; die "unknown option: $1" ;;
  esac
  shift
done

[[ $DESKTOP =~ ^(i3|none)$ ]]      || die "--desktop must be i3 or none"
[[ $MOD =~ ^(alt|super|auto)$ ]]   || die "--mod must be alt or super"
[[ $KEYMAP =~ ^(legacy|none|auto)$ ]] || die "--keymap must be legacy or none"
[[ $ZRAM =~ ^(on|off|auto)$ ]]     || die "--zram must be on or off"
[[ -z $COUNTRY || $COUNTRY =~ ^[A-Za-z]{2}$ ]] || die "--country must be a two-letter code like US"
COUNTRY=${COUNTRY^^}
[[ $EUID -ne 0 ]] || die "run as your normal user (it uses sudo where needed), not root"
if [[ $REMOVE_DESKTOP == 1 ]]; then
  [[ $DESKTOP == i3 ]] || die "--remove-desktop needs --desktop i3 (or you'd be left with no desktop at all)"
  if [[ -n ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
    die "--remove-desktop can't run inside the desktop it removes. Press Ctrl+Alt+F2, log in there, and run it again."
  fi
fi
command -v sudo >/dev/null || die "sudo is missing: as root run 'apt install sudo && adduser $(id -un) sudo', then log in again"

# Resolve the tool list
SELECTED_GROUPS=()
case "$TOOLS" in
  all)  SELECTED_GROUPS=("${GROUP_ORDER[@]}") ;;
  none) ;;
  *)    IFS=, read -ra SELECTED_GROUPS <<<"$TOOLS"
        for g in "${SELECTED_GROUPS[@]}"; do
          [[ -n ${TOOL_GROUPS[$g]+x} ]] || die "unknown tool group '$g' (groups: ${GROUP_ORDER[*]})"
        done ;;
esac

USER_NAME=$(id -un)
BOARD=$(tr '[:upper:]' '[:lower:]' </sys/class/dmi/id/product_name 2>/dev/null || echo unknown)
MEM_GB=$(awk '/MemTotal:/ {printf "%d", ($2/1048576)+0.5}' /proc/meminfo)

echo "Chromebook setup"
echo "  board:   $BOARD   RAM: ${MEM_GB} GB   disk free: $(df -h --output=avail / | tail -1 | tr -d ' ')"
echo "  desktop: $DESKTOP   tools: ${SELECTED_GROUPS[*]:-none}   kali: $KALI"
echo "  dotfiles: $DOTFILES_SRC   browser: $BROWSER   autologin: $AUTOLOGIN"

# Installs only the packages that exist in this Debian release, so one missing
# package doesn't abort the run.
install_available() {
  local ok=() p
  for p in "$@"; do
    if apt-cache show "$p" >/dev/null 2>&1; then ok+=("$p"); else note "skip (not in repo): $p"; fi
  done
  [[ ${#ok[@]} -gt 0 ]] || return 0
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${ok[@]}"
}

# Appends an i3 binding unless that key is already bound, so the dotfiles' own
# bindings always win and i3 never sees a duplicate.
i3_bind() {
  local cfg=$1 key=$2 cmd=$3
  grep -qE "^\s*bindsym\s+${key//+/\\+}\s" "$cfg" || echo "bindsym $key $cmd" >>"$cfg"
}

# ------------------------------------------------------------------- base --
say "Enabling contrib / non-free / non-free-firmware"
if [[ -f /etc/apt/sources.list ]]; then
  sudo sed -i -E '/^deb /{/non-free-firmware/!s/ main( |$)/ main contrib non-free non-free-firmware\1/}' /etc/apt/sources.list
fi
if compgen -G "/etc/apt/sources.list.d/*.sources" >/dev/null; then
  sudo sed -i -E '/^Components:/{/non-free-firmware/!s/$/ contrib non-free non-free-firmware/}' /etc/apt/sources.list.d/*.sources
fi
sudo apt-get update

say "Firmware (Intel Wi-Fi, Bay Trail/Braswell audio, microcode)"
install_available firmware-iwlwifi firmware-intel-sound firmware-sof-signed firmware-misc-nonfree intel-microcode

say "Base tools"
install_available sudo git git-lfs curl wget ca-certificates tmux htop less vim-tiny \
  network-manager pipewire-audio wireplumber pulseaudio-utils alsa-ucm-conf alsa-utils \
  brightnessctl stow unzip
sudo systemctl enable --now NetworkManager
sudo usermod -aG video "$USER_NAME"    # brightnessctl without sudo
if grep -qE '^\s*(allow-hotplug|auto)\s+wl' /etc/network/interfaces 2>/dev/null; then
  note "Wi-Fi is set up in /etc/network/interfaces by the installer. It keeps working."
  note "To manage it with nmtui/nm-applet instead, comment out its wlan lines and reboot."
fi

if [[ -n $COUNTRY ]]; then
  say "Wi-Fi country: $COUNTRY"
  install_available iw wireless-regdb
  echo "options cfg80211 ieee80211_regdom=$COUNTRY" | sudo tee /etc/modprobe.d/regdom.conf >/dev/null
  sudo iw reg set "$COUNTRY" 2>/dev/null || true
fi

if [[ $ZRAM == on || ( $ZRAM == auto && $MEM_GB -lt 8 ) ]]; then
  say "Compressed swap in RAM (zram, zstd, 50% of RAM)"
  install_available zram-tools
  if [[ -f /etc/default/zramswap ]]; then
    sudo sed -i -E 's/^#?\s*ALGO=.*/ALGO=zstd/; s/^#?\s*PERCENT=.*/PERCENT=50/' /etc/default/zramswap
    sudo systemctl restart zramswap || true
  fi
fi

# ----------------------------------------------------------------- keymap --
if [[ $KEYMAP == auto ]]; then
  # Newer ("vivaldi") Chromebook keyboards describe their top row in sysfs and
  # already send media keys; older ones (like CYAN and SWANKY) send F1-F10.
  if find /sys/devices -name function_row_physmap 2>/dev/null | grep -q .; then KEYMAP=none; else KEYMAP=legacy; fi
fi
if [[ $KEYMAP == legacy ]]; then
  say "Top-row keys via keyd (hold Search for real F1-F10)"
  if apt-cache show keyd >/dev/null 2>&1; then
    install_available keyd
    sudo mkdir -p /etc/keyd
    sudo tee /etc/keyd/default.conf >/dev/null <<'EOF'
[ids]
*

[main]
f1 = back
f2 = forward
f3 = refresh
f4 = f11
f5 = scale
f6 = brightnessdown
f7 = brightnessup
f8 = mute
f9 = volumedown
f10 = volumeup
leftmeta = layer(meta)

[meta]
f1 = f1
f2 = f2
f3 = f3
f4 = f4
f5 = f5
f6 = f6
f7 = f7
f8 = f8
f9 = f9
f10 = f10
backspace = delete
up = pageup
down = pagedown
left = home
right = end
EOF
    sudo systemctl enable keyd
    sudo systemctl restart keyd
  else
    note "keyd isn't in this Debian release (needs 13+); top row stays F1-F10"
  fi
fi

# --------------------------------------------------------------- dotfiles --
HAVE_DOTFILES=0
if [[ $DOTFILES_SRC != none ]]; then
  say "Dotfiles from $DOTFILES_SRC"
  if [[ -d $DOTFILES_SRC/.git ]]; then
    DOTFILES_DIR=$DOTFILES_SRC
  elif [[ -d $DOTFILES_DIR/.git ]]; then
    git -C "$DOTFILES_DIR" pull --ff-only || note "couldn't update $DOTFILES_DIR; using it as it is"
  else
    # Shallow, no submodules: the Neovim config isn't needed here
    git clone --depth 1 "$DOTFILES_SRC" "$DOTFILES_DIR" || note "clone failed; falling back to stock configs"
  fi
  [[ -d $DOTFILES_DIR/.git ]] && HAVE_DOTFILES=1
fi

if [[ $HAVE_DOTFILES == 1 ]]; then
  stamp=$(date +%Y%m%d-%H%M%S)
  for pair in "${DOTFILE_LINKS[@]}"; do
    src="$DOTFILES_DIR/${pair%%:*}"; dst="$HOME/${pair##*:}"
    [[ -e $src ]] || { note "not in repo, skipped: ${pair%%:*}"; continue; }
    # Xresources only matters with a desktop
    [[ $DESKTOP == none && $dst == *Xresources ]] && continue
    mkdir -p "$(dirname "$dst")"
    if [[ -e $dst && ! -L $dst ]]; then mv "$dst" "$dst.pre-dotfiles-$stamp"; note "backed up $dst"; fi
    ln -sfn "$src" "$dst"
    note "linked ~/${pair##*:}"
  done
fi

# ---------------------------------------------------------------- desktop --
if [[ $DESKTOP == i3 ]]; then
  say "X + i3 (started by startx, no display manager)"
  install_available \
    xserver-xorg-core xserver-xorg-input-libinput xinit x11-xserver-utils xinput \
    i3-wm i3status i3lock dmenu xss-lock dex xdotool xclip maim \
    xterm network-manager-gnome \
    fonts-dejavu-core fonts-noto-core fonts-jetbrains-mono

  say "Touchpad: tap-to-click, disable while typing"
  sudo mkdir -p /etc/X11/xorg.conf.d
  sudo tee /etc/X11/xorg.conf.d/40-touchpad.conf >/dev/null <<'EOF'
Section "InputClass"
    Identifier "touchpad"
    MatchIsTouchpad "on"
    Driver "libinput"
    Option "Tapping" "on"
    Option "TappingDrag" "on"
    Option "DisableWhileTyping" "on"
EndSection
EOF

  say "i3 config"
  CFG="$HOME/.config/i3/config"
  mkdir -p "$(dirname "$CFG")"
  if [[ ! -f $CFG ]]; then
    if [[ $HAVE_DOTFILES == 1 && -f $DOTFILES_DIR/dotfiles/i3/.config/i3/config ]]; then
      cp "$DOTFILES_DIR/dotfiles/i3/.config/i3/config" "$CFG"
      # The big machines use ghostty; these use xterm with the dotfiles' Xresources
      sed -i -E 's/exec ghostty\b/exec uxterm/' "$CFG"
      note "copied from dotfiles (terminal: uxterm)"
    else
      cp /etc/i3/config "$CFG"
      sed -i -E 's/^set \$mod Mod1/set $mod Mod4/' "$CFG"
      note "stock config, Mod = Search key"
    fi
  else
    note "keeping existing $CFG (delete it and re-run to regenerate)"
  fi
  case "$MOD" in
    alt)   sed -i -E 's/^set \$mod Mod4/set $mod Mod1/' "$CFG" ;;
    super) sed -i -E 's/^set \$mod Mod1/set $mod Mod4/' "$CFG" ;;
  esac
  if ! grep -q '# --- chromebook extras ---' "$CFG"; then
    echo >>"$CFG"; echo '# --- chromebook extras ---' >>"$CFG"
  fi
  i3_bind "$CFG" XF86MonBrightnessUp   'exec --no-startup-id brightnessctl set +10%'
  i3_bind "$CFG" XF86MonBrightnessDown 'exec --no-startup-id brightnessctl set 10%-'
  i3_bind "$CFG" XF86AudioRaiseVolume  'exec --no-startup-id pactl set-sink-volume @DEFAULT_SINK@ +5%'
  i3_bind "$CFG" XF86AudioLowerVolume  'exec --no-startup-id pactl set-sink-volume @DEFAULT_SINK@ -5%'
  i3_bind "$CFG" XF86AudioMute         'exec --no-startup-id pactl set-sink-mute @DEFAULT_SINK@ toggle'
  i3_bind "$CFG" XF86Back              'exec --no-startup-id xdotool key --clearmodifiers alt+Left'
  i3_bind "$CFG" XF86Forward           'exec --no-startup-id xdotool key --clearmodifiers alt+Right'
  i3_bind "$CFG" XF86Reload            'exec --no-startup-id xdotool key --clearmodifiers F5'
  [[ $BROWSER != none ]] && i3_bind "$CFG" '$mod+b' "exec $BROWSER"
  if command -v i3 >/dev/null && ! i3 -C -c "$CFG" >/dev/null 2>&1; then
    note "i3 reports a problem in $CFG:"; i3 -C -c "$CFG" || true
  fi

  say "startx on tty1 login"
  cat >"$HOME/.xinitrc" <<'EOF'
[ -f "$HOME/.Xresources" ] && xrdb -merge "$HOME/.Xresources"
xset r rate 200 50
exec i3
EOF
  if ! grep -q 'exec startx' "$HOME/.profile" 2>/dev/null; then
    cat >>"$HOME/.profile" <<'EOF'

# Start X/i3 on the first console only
if [ -z "$DISPLAY" ] && [ "$(tty)" = /dev/tty1 ]; then exec startx; fi
EOF
  fi

  if [[ $BROWSER != none ]]; then
    say "Browser: $BROWSER"
    install_available "$BROWSER" xdg-utils
    xdg-settings set default-web-browser "$BROWSER.desktop" 2>/dev/null || true
  fi
fi

if [[ $AUTOLOGIN == 1 ]]; then
  say "Auto-login on tty1 as $USER_NAME"
  sudo mkdir -p /etc/systemd/system/getty@tty1.service.d
  sudo tee /etc/systemd/system/getty@tty1.service.d/autologin.conf >/dev/null <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin $USER_NAME --noclear %I \$TERM
EOF
  sudo systemctl daemon-reload
fi

# ------------------------------------------------------------------ tools --
if [[ ${#SELECTED_GROUPS[@]} -gt 0 ]]; then
  # Let non-root users capture (answers the wireshark-common debconf question)
  echo "wireshark-common wireshark-common/install-setuid boolean true" | sudo debconf-set-selections
  for g in "${SELECTED_GROUPS[@]}"; do
    say "Tools: $g"
    # shellcheck disable=SC2086
    install_available ${TOOL_GROUPS[$g]}
  done
  if [[ $DESKTOP == i3 && " ${SELECTED_GROUPS[*]} " == *" recon "* ]]; then
    install_available wireshark
  fi
  getent group wireshark >/dev/null && sudo usermod -aG wireshark "$USER_NAME"
fi

if [[ " ${SELECTED_GROUPS[*]} " == *" wireless "* ]]; then
  say "Monitor-mode helper: mon up|down <iface>"
  sudo tee /usr/local/bin/mon >/dev/null <<'EOF'
#!/bin/sh
# usage: mon up wlan1 | mon down wlan1
# The built-in Intel card can't inject; use a USB adapter for attacks.
set -e
act=${1:?usage: mon up|down [iface]}; dev=${2:-wlan0}
if [ "$act" = up ]; then
  sudo nmcli dev set "$dev" managed no 2>/dev/null || true
  sudo ip link set "$dev" down
  sudo iw dev "$dev" set type monitor
  sudo ip link set "$dev" up
else
  sudo ip link set "$dev" down
  sudo iw dev "$dev" set type managed
  sudo ip link set "$dev" up
  sudo nmcli dev set "$dev" managed yes 2>/dev/null || true
fi
iw dev "$dev" info | grep -E 'Interface|type'
EOF
  sudo chmod +x /usr/local/bin/mon
fi

if [[ $KALI == 1 ]]; then
  say "Kali container (full Kali toolset without touching Debian)"
  free_gb=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)
  if [[ $free_gb -lt 6 ]]; then
    note "only ${free_gb} GB free; kali-linux-headless needs ~4 GB. Skipping."
    note "Free some space (or use an SD card) and re-run with --kali."
  else
    install_available podman distrobox
    distrobox list 2>/dev/null | grep -qw kali || \
      distrobox create -Y -n kali -i docker.io/kalilinux/kali-rolling \
        --additional-flags "--net=host --cap-add=NET_ADMIN --cap-add=NET_RAW"
    distrobox enter kali -- sudo apt-get update
    distrobox enter kali -- sudo DEBIAN_FRONTEND=noninteractive apt-get install -y kali-linux-headless
    note "enter with: distrobox enter kali"
  fi
fi

if [[ $REMOVE_DESKTOP == 1 ]]; then
  say "Removing the old desktop and login screen"
  # Boot to the text console from now on
  sudo systemctl set-default multi-user.target
  for dm in lightdm gdm3 gdm sddm lxdm slim xdm; do
    sudo systemctl disable "$dm" 2>/dev/null || true
  done
  # Keep everything this script installed: apt-get install marks packages that
  # were only pulled in by the desktop as manually installed, so autoremove
  # below doesn't take them.
  mapfile -t old < <(dpkg-query -W -f '${binary:Package} ${db:Status-Status}\n' 2>/dev/null \
    | awk '$2=="installed"{print $1}' \
    | grep -E '^(task-.*desktop|xfce4.*|xfdesktop4.*|xfwm4.*|xfconf|thunar.*|lightdm.*|gdm3|sddm.*|lxdm|slim|xdm|gnome-shell|gnome-session.*|plasma-desktop|plasma-workspace|lxqt.*|lxde.*|lxsession.*|cinnamon.*|mate-desktop.*|mate-session.*)(:.*)?$' || true)
  if [[ ${#old[@]} -gt 0 ]]; then
    note "removing: ${old[*]}"
    sudo DEBIAN_FRONTEND=noninteractive apt-get purge -y "${old[@]}"
  else
    note "no desktop packages found"
  fi
  # Never drop the essentials, even if the desktop had pulled them in
  sudo apt-mark manual network-manager i3-wm xinit xserver-xorg-core >/dev/null 2>&1 || true
  [[ $BROWSER != none ]] && sudo apt-mark manual "$BROWSER" >/dev/null 2>&1 || true
fi

if [[ $UPGRADE == 1 ]]; then
  say "Updates"
  sudo apt-get -y full-upgrade
fi
sudo apt-get -y autoremove

modkey=Search; grep -qE '^set \$mod Mod1' "$HOME/.config/i3/config" 2>/dev/null && modkey=Alt
echo
echo "=== Done. Disk free: $(df -h --output=avail / | tail -1 | tr -d ' '). Reboot now: sudo reboot"
if [[ $DESKTOP == i3 ]]; then
  echo "After reboot, log in on tty1 and i3 starts ($modkey is the Mod key):"
  echo "  Mod+Enter terminal   Mod+d launcher   Mod+b browser   Mod+Shift+e exit"
  [[ $KEYMAP == legacy ]] && echo "  Top row = printed actions; hold Search for F1-F10."
fi
echo "  Wi-Fi from a terminal: nmtui"
echo "  No sound? alsamixer (M unmutes). Still silent: https://github.com/WeirdTreeThing/chromebook-linux-audio"
