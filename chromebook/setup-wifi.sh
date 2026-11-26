#!/usr/bin/env bash
# Move Wi-Fi on a fresh minimal Debian install from ifupdown / hand-started
# wpa_supplicant to NetworkManager, so it connects at every boot and nmtui works.
#
#   sudo bash setup-wifi.sh --country US
#   sudo bash setup-wifi.sh --country US --ssid "MyNet"          # asks for the password
#   sudo bash setup-wifi.sh --country US --ssid "MyNet" --sae    # WPA3-only network
#
# Without --ssid it reuses the network from /etc/wpa_supplicant/wpa_supplicant.conf
# or /etc/network/interfaces (what you set up by hand / in the installer).
# If NetworkManager can't connect, the old setup is restored.
set -euo pipefail

COUNTRY=""
SSID=""
SECURITY=wpa-psk      # wpa-psk (WPA2, or WPA2/WPA3 mixed) | sae (WPA3-only)
HIDDEN=false
IFACE=""
WPA_CONF=/etc/wpa_supplicant/wpa_supplicant.conf
IFACES=/etc/network/interfaces

usage() {
  cat <<EOF
Usage: sudo bash $0 [options]
  --country CC     Two-letter Wi-Fi country code (e.g. US). Recommended: without it
                   the card may not see routers on some channels.
  --ssid NAME      Network to join. Default: the one already configured.
  --sae            The network is WPA3-only.
  --hidden         The network doesn't broadcast its name.
  --iface NAME     Wi-Fi interface. Default: detected (e.g. wlp2s0).
  -h, --help       This help.
The password is read from the existing config, or asked for (never put on the
command line, where other users could see it).
EOF
}

die() { echo "error: $*" >&2; exit 1; }
say() { echo; echo "[*] $*"; }
note() { echo "    $*"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --country) COUNTRY=${2:?}; shift ;;
    --ssid)    SSID=${2:?}; shift ;;
    --sae)     SECURITY=sae ;;
    --hidden)  HIDDEN=true ;;
    --iface)   IFACE=${2:?}; shift ;;
    -h|--help) usage; exit 0 ;;
    *)         usage; die "unknown option: $1" ;;
  esac
  shift
done
[[ $EUID -eq 0 ]] || die "run with sudo"
[[ -z $COUNTRY || $COUNTRY =~ ^[A-Za-z]{2}$ ]] || die "--country must be a two-letter code like US"
COUNTRY=${COUNTRY^^}

# ------------------------------------------------------------ interface --
if [[ -z $IFACE ]]; then
  for d in /sys/class/net/*/wireless; do [[ -e $d ]] && IFACE=$(basename "$(dirname "$d")") && break; done
fi
[[ -n $IFACE && -e /sys/class/net/$IFACE ]] || die "no Wi-Fi interface found (is the firmware loaded? check: dmesg | grep -i firmware)"
echo "Wi-Fi interface: $IFACE"

# ---------------------------------------------------- network + password --
PSK=""
if [[ -z $SSID && -f $WPA_CONF ]]; then
  SSID=$(sed -n -E 's/^\s*ssid="(.*)"\s*$/\1/p' "$WPA_CONF" | head -1)
  PSK=$(sed -n -E 's/^\s*psk=([0-9a-fA-F]{64})\s*$/\1/p; s/^\s*psk="(.*)"\s*$/\1/p' "$WPA_CONF" | head -1)
  [[ -n $SSID ]] && note "using network \"$SSID\" from $WPA_CONF"
fi
if [[ -z $SSID && -f $IFACES ]]; then
  SSID=$(sed -n -E 's/^\s*wpa-ssid\s+"?([^"]*)"?\s*$/\1/p' "$IFACES" | head -1)
  PSK=$(sed -n -E 's/^\s*wpa-psk\s+"?([^"]*)"?\s*$/\1/p' "$IFACES" | head -1)
  [[ -n $SSID ]] && note "using network \"$SSID\" from $IFACES"
fi
[[ -n $SSID ]] || { read -rp "Wi-Fi network name: " SSID; [[ -n $SSID ]] || die "no network name"; }
if [[ -z $PSK ]]; then
  read -rsp "Password for \"$SSID\": " PSK; echo
  [[ ${#PSK} -ge 8 ]] || die "WPA passwords are at least 8 characters"
fi
# WPA3 can't use the pre-hashed 64-hex form wpa_passphrase writes
if [[ $SECURITY == sae && $PSK =~ ^[0-9a-fA-F]{64}$ ]]; then
  read -rsp "WPA3 needs the plain password for \"$SSID\": " PSK; echo
fi

online() { getent hosts deb.debian.org >/dev/null 2>&1 && ping -c1 -W3 deb.debian.org >/dev/null 2>&1; }

set_country() {
  [[ -n $COUNTRY ]] || return 0
  echo "options cfg80211 ieee80211_regdom=$COUNTRY" >/etc/modprobe.d/regdom.conf
  command -v iw >/dev/null && iw reg set "$COUNTRY" 2>/dev/null || true
}

# --------------------------------------------- 1. get online if needed --
say "Wi-Fi country"
if [[ -n $COUNTRY ]]; then set_country; note "$COUNTRY (persists via /etc/modprobe.d/regdom.conf)"
else note "not set (use --country if your network doesn't show up in scans)"; fi

if ! command -v nmcli >/dev/null; then
  if ! online; then
    say "Not online yet: connecting with wpa_supplicant to download NetworkManager"
    command -v wpa_supplicant >/dev/null || die "wpasupplicant isn't installed. Get online another way (USB tethering from a phone, Ethernet) and re-run."
    tmpconf=$(mktemp)
    {
      [[ -n $COUNTRY ]] && echo "country=$COUNTRY"
      echo "ctrl_interface=/run/wpa_supplicant"
      echo "network={"
      printf '\tssid="%s"\n' "$SSID"
      [[ $HIDDEN == true ]] && printf '\tscan_ssid=1\n'
      if [[ $SECURITY == sae ]]; then printf '\tkey_mgmt=SAE\n\tsae_password="%s"\n\tieee80211w=2\n' "$PSK"
      elif [[ $PSK =~ ^[0-9a-fA-F]{64}$ ]]; then printf '\tpsk=%s\n' "$PSK"
      else printf '\tpsk="%s"\n' "$PSK"; fi
      echo "}"
    } >"$tmpconf"
    chmod 600 "$tmpconf"
    pkill -f "wpa_supplicant.*$IFACE" 2>/dev/null || true
    ip link set "$IFACE" up
    wpa_supplicant -B -i "$IFACE" -c "$tmpconf"
    for _ in $(seq 20); do
      wpa_cli -i "$IFACE" status 2>/dev/null | grep -q '^wpa_state=COMPLETED' && break; sleep 1
    done
    rm -f "$tmpconf"
    wpa_cli -i "$IFACE" status 2>/dev/null | grep -q '^wpa_state=COMPLETED' || die "couldn't join \"$SSID\" (wrong password? try --country, --hidden or --sae)"
    if command -v dhcpcd >/dev/null; then dhcpcd -w "$IFACE" || true; else dhclient "$IFACE" || true; fi
    online || die "joined \"$SSID\" but got no internet (no DHCP address?)"
  fi

  # ------------------------------------------- 2. install NetworkManager --
  say "Installing NetworkManager"
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y network-manager iw wireless-regdb
  set_country
fi

# ------------------------------------------------------- 3. switch over --
stamp=$(date +%Y%m%d-%H%M%S)
backup=""
if [[ -f $IFACES ]] && grep -qE "^\s*(auto|allow-hotplug|iface)\s+$IFACE\b" "$IFACES"; then
  say "Handing $IFACE from ifupdown to NetworkManager"
  backup="$IFACES.pre-nm-$stamp"
  cp -a "$IFACES" "$backup"
  ifdown --force "$IFACE" 2>/dev/null || true
  # Comment out every stanza line for this interface (NetworkManager ignores
  # interfaces that ifupdown manages).
  awk -v ifc="$IFACE" '
    /^[ \t]*(auto|allow-hotplug)[ \t]/ { for (i = 2; i <= NF; i++) if ($i == ifc) { print "#" $0; next } in_s = 0 }
    /^[ \t]*iface[ \t]/                { in_s = ($2 == ifc) }
    /^[ \t]*(mapping|source)/          { in_s = 0 }
    { print (in_s && $0 !~ /^[ \t]*#/ && $0 !~ /^[ \t]*$/ ? "#" $0 : $0) }
  ' "$backup" >"$IFACES"
  note "backup: $backup"
fi
pkill -f "wpa_supplicant.*$IFACE" 2>/dev/null || true
command -v dhcpcd >/dev/null && dhcpcd -k "$IFACE" 2>/dev/null || true
pkill -f "dhclient.*$IFACE" 2>/dev/null || true

say "Saving \"$SSID\" as a NetworkManager connection"
name=$(printf '%s' "$SSID" | tr -c 'A-Za-z0-9._-' '_')
keyfile="/etc/NetworkManager/system-connections/$name.nmconnection"
# Written straight to a root-only file, so the password never appears in a
# process list.
umask 077
cat >"$keyfile" <<EOF
[connection]
id=$SSID
type=wifi
interface-name=$IFACE
autoconnect=true

[wifi]
mode=infrastructure
ssid=$SSID
hidden=$HIDDEN

[wifi-security]
key-mgmt=$SECURITY
psk=$PSK
$( [[ $SECURITY == sae ]] && echo "pmf=3" )

[ipv4]
method=auto

[ipv6]
method=auto
EOF
chmod 600 "$keyfile"

systemctl enable NetworkManager >/dev/null 2>&1 || true
systemctl restart NetworkManager
for _ in $(seq 10); do nmcli general status >/dev/null 2>&1 && break; sleep 1; done
nmcli connection reload
nmcli device set "$IFACE" managed yes 2>/dev/null || true

say "Connecting"
connected=0
for _ in 1 2 3; do
  if nmcli -w 30 connection up id "$SSID" >/dev/null 2>&1; then
    for _ in $(seq 10); do online && { connected=1; break; }; sleep 1; done
  fi
  [[ $connected == 1 ]] && break
  sleep 3
done

if [[ $connected == 1 ]]; then
  echo
  echo "=== Connected to \"$SSID\" through NetworkManager. It reconnects at every boot."
  nmcli -f GENERAL.CONNECTION,IP4.ADDRESS device show "$IFACE" | sed 's/^/    /'
  echo "    Other networks: nmtui   (or: nmcli dev wifi connect NAME --ask)"
  [[ -f $WPA_CONF ]] && echo "    $WPA_CONF is no longer used; delete it if you like (it holds the password)."
  exit 0
fi

# --------------------------------------------------------------- rollback --
echo
echo "!!! NetworkManager couldn't connect to \"$SSID\". Restoring the old setup."
nmcli connection delete id "$SSID" >/dev/null 2>&1 || rm -f "$keyfile"
systemctl stop NetworkManager || true
if [[ -n $backup ]]; then cp -a "$backup" "$IFACES"; ifup "$IFACE" || true; fi
if [[ -f $WPA_CONF ]] && ! online; then
  wpa_supplicant -B -i "$IFACE" -c "$WPA_CONF" && sleep 8
  if command -v dhcpcd >/dev/null; then dhcpcd -w "$IFACE" || true; else dhclient "$IFACE" || true; fi
fi
online && echo "    Back online the old way." || echo "    Still offline; reboot to get back to the installer's setup."
echo "    Things to check: the password, --country, --sae (WPA3-only), --hidden."
echo "    Logs: journalctl -u NetworkManager -b --no-pager | tail -30"
exit 1
