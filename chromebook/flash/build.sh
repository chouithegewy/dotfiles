#!/usr/bin/env bash
# Build the two images prep.sh writes onto a Chromebook's eMMC, so the Debian
# netinst installer boots from the internal disk after the MrChromebox UEFI
# flash (no USB stick needed):
#   esp.img      16 MiB FAT, GRUB only      -> EFI-SYSTEM partition (p12)
#   debinst.img  FAT32, kernel + initrd + Wi-Fi firmware overlay -> spare ROOT slot
# Run on any Linux PC:
#   bash build.sh [OUT_DIR]          (default OUT_DIR: ./serve)
# Env: SUITE=trixie  MIRROR=https://deb.debian.org/debian  WORK=./work
set -euo pipefail

SUITE=${SUITE:-trixie}
MIRROR=${MIRROR:-https://deb.debian.org/debian}
WORK=${WORK:-$PWD/work}
OUT=${1:-$PWD/serve}
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

for t in curl xz grub-mkstandalone mkfs.vfat mmd mcopy cpio gzip dpkg-deb sha256sum; do
  command -v "$t" >/dev/null || { echo "missing: $t (Debian/Ubuntu: apt install curl xz-utils grub-efi-amd64-bin dosfstools mtools cpio dpkg)"; exit 1; }
done
export MTOOLS_SKIP_CHECK=1

DL=$WORK/dl; B=$WORK/build
rm -rf "$B"; mkdir -p "$DL" "$B/overlay/extra-debs" "$B/fw" "$OUT"

fetch() { curl -fsSL --retry 3 -o "$2" "$1"; }
# sha256 of a path as listed in the suite's Release file
release_sum() { awk -v p="$1" '/^SHA256:/{s=1;next} /^[A-Za-z]/{s=0} s && $3==p {print $1}' "$DL/Release"; }
check() { echo "$1  $2" | sha256sum -c --quiet - || { echo "checksum mismatch: $2"; exit 1; }; }

echo "== Debian $SUITE metadata"
fetch "$MIRROR/dists/$SUITE/Release" "$DL/Release"
if [[ -f /usr/share/keyrings/debian-archive-keyring.gpg ]] && command -v gpgv >/dev/null; then
  fetch "$MIRROR/dists/$SUITE/Release.gpg" "$DL/Release.gpg"
  gpgv --keyring /usr/share/keyrings/debian-archive-keyring.gpg "$DL/Release.gpg" "$DL/Release" \
    && echo "  Release signature OK"
else
  echo "  (no debian-archive-keyring here: trusting HTTPS for the Release file)"
fi

echo "== Installer kernel + initrd"
IMG=$MIRROR/dists/$SUITE/main/installer-amd64/current/images
fetch "$IMG/SHA256SUMS" "$DL/SHA256SUMS"
check "$(release_sum main/installer-amd64/current/images/SHA256SUMS)" "$DL/SHA256SUMS"
for f in linux initrd.gz; do
  fetch "$IMG/netboot/debian-installer/amd64/$f" "$DL/$f"
  check "$(awk -v p="./netboot/debian-installer/amd64/$f" '$2==p {print $1}' "$DL/SHA256SUMS")" "$DL/$f"
done

echo "== Firmware packages (Intel Wi-Fi, Intel audio DSP)"
fetch "$MIRROR/dists/$SUITE/non-free-firmware/binary-amd64/Packages.xz" "$DL/Packages.xz"
check "$(release_sum non-free-firmware/binary-amd64/Packages.xz)" "$DL/Packages.xz"
xz -dc "$DL/Packages.xz" >"$DL/Packages"
for pkg in firmware-iwlwifi firmware-sof-signed firmware-intel-sound; do
  read -r file sum < <(awk -v p="$pkg" '
    /^Package: /{pk=$2} /^Filename: /{fn=$2} /^SHA256: /{sh=$2}
    /^$/{ if (pk==p) {print fn, sh; exit} pk="" }' "$DL/Packages") || true
  [[ -n ${file:-} ]] || { echo "  skip: $pkg not in $SUITE"; continue; }
  fetch "$MIRROR/$file" "$DL/$(basename "$file")"
  check "$sum" "$DL/$(basename "$file")"
  cp "$DL/$(basename "$file")" "$B/overlay/extra-debs/"
  echo "  $pkg OK"
  unset file sum
done

echo "== initrd overlay: firmware for the installer + preseed"
for deb in "$B"/overlay/extra-debs/firmware-iwlwifi_*.deb; do dpkg-deb -x "$deb" "$B/fw"; done
mkdir -p "$B/overlay/usr/lib"
cp -a "$B/fw/usr/lib/firmware" "$B/overlay/usr/lib/firmware"
cat >"$B/overlay/preseed.cfg" <<'EOF'
# Only these answers are preset; the installer asks everything else as usual.
d-i hw-detect/load_firmware boolean true
d-i apt-setup/non-free-firmware boolean true
d-i preseed/late_command string cp /extra-debs/*.deb /target/tmp/ ; in-target sh -c 'dpkg -i /tmp/firmware-*.deb; rm -f /tmp/firmware-*.deb' ; true
EOF
(cd "$B/overlay" && find . -mindepth 1 | sed 's#^\./##' | LC_ALL=C sort \
  | cpio -o -H newc -R 0:0 --quiet | gzip -9 >"$B/extra.cpio.gz")

echo "== GRUB (standalone EFI, finds the installer by file, so any partition works)"
cat >"$B/grub.cfg" <<EOF
insmod part_gpt
insmod fat
insmod gzio
set timeout=5
set default=0
search --no-floppy --file --set=root /debinst/linux
menuentry "Install Debian ($SUITE)" {
    linux /debinst/linux ---
    initrd /debinst/initrd.gz /debinst/extra.cpio.gz
}
menuentry "Install Debian ($SUITE, expert mode)" {
    linux /debinst/linux priority=low ---
    initrd /debinst/initrd.gz /debinst/extra.cpio.gz
}
menuentry "Reboot into firmware setup" { fwsetup }
EOF
MODS="part_gpt fat search search_fs_file linux gzio normal echo configfile reboot halt efi_gop all_video font gfxterm efifwsetup"
grub-mkstandalone -O x86_64-efi -o "$B/BOOTX64.EFI" \
  --modules="$MODS" --install-modules="$MODS" --locales="" --fonts="" --themes="" \
  "boot/grub/grub.cfg=$B/grub.cfg"

echo "== esp.img (16 MiB = the 32768-sector EFI-SYSTEM partition)"
truncate -s 16M "$B/esp.img"
mkfs.vfat -F 16 -n EFI-SYSTEM "$B/esp.img" >/dev/null
mmd -i "$B/esp.img" ::/EFI ::/EFI/BOOT
mcopy -i "$B/esp.img" "$B/BOOTX64.EFI" ::/EFI/BOOT/BOOTX64.EFI

echo "== debinst.img (well under the 2 GiB ROOT slot)"
need=$(du -cm "$DL/linux" "$DL/initrd.gz" "$B/extra.cpio.gz" "$B/BOOTX64.EFI" | tail -1 | cut -f1)
truncate -s $(( need + 64 ))M "$B/debinst.img"
mkfs.vfat -F 32 -n DEBINST "$B/debinst.img" >/dev/null
mmd -i "$B/debinst.img" ::/debinst ::/EFI ::/EFI/BOOT
mcopy -i "$B/debinst.img" "$DL/linux" "$DL/initrd.gz" "$B/extra.cpio.gz" ::/debinst/
mcopy -i "$B/debinst.img" "$B/BOOTX64.EFI" ::/EFI/BOOT/BOOTX64.EFI

mv "$B/esp.img" "$B/debinst.img" "$OUT/"
cp "$HERE/prep.sh" "$OUT/"
echo ok >"$OUT/ping"
(cd "$OUT" && sha256sum esp.img debinst.img >SHA256SUMS)
echo; echo "Built into $OUT:"; ls -l "$OUT"
echo "Next: bash $HERE/serve.sh $OUT <backup-dir>"
