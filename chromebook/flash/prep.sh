#!/bin/bash
# Run on the Chromebook (developer mode, chronos console, Wi-Fi up), BEFORE the
# MrChromebox firmware flash:
#   curl -O http://<pc>:8000/prep.sh && sudo PC=http://<pc> bash prep.sh
# 1) backs up the stock firmware to the PC (serve.sh's upload port 8001)
# 2) writes the Debian installer into the ROOT slot ChromeOS is NOT running
#    from (p3 or p5) and GRUB into EFI-SYSTEM (p12). Touches nothing else.
set -euo pipefail
PC=${PC:-http://192.168.0.127}
DISK=${DISK:-/dev/mmcblk0}
cd /tmp
die() { echo; echo "!!! STOPPED: $*"; echo "Nothing more was changed. Send a photo of this screen."; exit 1; }
ok() { echo "  OK: $*"; }

[ "$(id -u)" = 0 ] || die "run with sudo"

echo "== Safety checks"
ROOT=$(rootdev -s)
case "$ROOT" in
  "${DISK}p3") SLOT=5; LABEL=ROOT-B ;;
  "${DISK}p5") SLOT=3; LABEL=ROOT-A ;;
  *) die "ChromeOS runs from $ROOT, expected ${DISK}p3 or ${DISK}p5" ;;
esac
ok "running from $ROOT, so p$SLOT ($LABEL) is free"
grep -qE "^${DISK}p(${SLOT}|12) " /proc/mounts && die "p$SLOT or p12 is mounted"
ok "p$SLOT and p12 not mounted"
[ "$(cgpt show -i $SLOT -l $DISK)" = "$LABEL" ] || die "p$SLOT is not $LABEL"
[ "$(cgpt show -i 12 -l $DISK)" = "EFI-SYSTEM" ] || die "p12 is not EFI-SYSTEM"
ok "partition labels match"
BOARD=$(crossystem fwid 2>/dev/null | sed -E 's/^Google_([A-Za-z0-9]+).*/\1/' | tr '[:upper:]' '[:lower:]')
[ -n "$BOARD" ] || BOARD=chromebook
ok "board: $BOARD"
curl -sf "$PC:8000/ping" >/dev/null || die "can't reach $PC:8000 (firewall on the PC? sudo ufw allow 8000:8001/tcp)"
ok "PC reachable"

echo "== 1/3 Backing up stock firmware (about 1 minute)"
rm -f stock.rom
flashrom -p host -r stock.rom >/tmp/flashrom.log 2>&1 \
  || flashrom -p internal -r stock.rom >>/tmp/flashrom.log 2>&1 \
  || { tail -5 /tmp/flashrom.log; die "firmware read failed"; }
[ "$(stat -c %s stock.rom)" -ge 4194304 ] || die "firmware dump is too small"
SUM=$(sha256sum stock.rom | cut -d' ' -f1)
name="${BOARD}-stock-$(date +%Y%m%d-%H%M%S).rom"
curl -sf -T stock.rom "$PC:8001/$name" >/dev/null || die "upload to PC failed"
echo "$SUM  $name" > stock.sha256
curl -sf -T stock.sha256 "$PC:8001/$name.sha256" >/dev/null || die "checksum upload failed"
ok "backup uploaded to PC as $name"
ok "sha256 $SUM"

echo "== 2/3 Downloading installer images"
rm -f esp.img debinst.img SHA256SUMS
curl -sfO "$PC:8000/SHA256SUMS" && curl -sfO "$PC:8000/esp.img" && curl -sfO "$PC:8000/debinst.img" \
  || die "download failed"
sha256sum -c SHA256SUMS || die "downloaded files are corrupt"
PSIZE=$(( $(cgpt show -i $SLOT -s $DISK) * 512 )); P12=$(( $(cgpt show -i 12 -s $DISK) * 512 ))
[ "$(stat -c %s debinst.img)" -le "$PSIZE" ] || die "debinst.img bigger than p$SLOT"
[ "$(stat -c %s esp.img)" -le "$P12" ] || die "esp.img bigger than p12"
ok "images verified and fit"

echo "== 3/3 Writing to disk"
dd if=debinst.img of=${DISK}p${SLOT} bs=4M conv=fsync status=none
dd if=esp.img of=${DISK}p12 bs=4M conv=fsync status=none
sync; echo 3 > /proc/sys/vm/drop_caches
for f in debinst.img:p${SLOT} esp.img:p12; do
  img=${f%%:*}; part=${DISK}${f##*:}
  a=$(sha256sum "$img" | cut -d' ' -f1)
  b=$(head -c "$(stat -c %s "$img")" "$part" | sha256sum | cut -d' ' -f1)
  [ "$a" = "$b" ] || die "read-back of $part does not match"
  ok "$part written and verified"
done
echo
echo "ALL DONE. ChromeOS still boots normally. Next: the firmware script."
