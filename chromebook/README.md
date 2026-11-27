# Debian on old Intel Chromebooks

Replace ChromeOS with Debian on an end-of-life Intel Chromebook using
[MrChromebox](https://mrchromebox.tech) UEFI firmware, without a USB stick: the
Debian netinst installer is written onto the Chromebook's own eMMC before the
firmware flash, then a post-install script turns a minimal Debian into an i3 +
pentest box.

Done so far on:

| Device | Board | Write-protect | Notes |
|---|---|---|---|
| Toshiba Chromebook 2 CB35-B3340 | SWANKY (Bay Trail) | Screw through the metal shield's lower-right tab, above the battery's right half; tape the split pad under it | [reference photo](https://forum.chrultrabook.com/uploads/default/original/2X/3/32b38c8601799df68b6e9d8fd66b62ccd323a506.jpeg) |
| Acer Chromebook R11 CB5-132T (N15Q8) | CYAN (Braswell) | Screw + washer on a split pad, left part of the board just right of the Wi-Fi card; leaving it out is enough | [teardown with photos](https://sudaraka.org/how-to/chromebook-r11-archlinux-installation-guide/) |

Check any other model's write-protect method in MrChromebox's
[supported devices](https://docs.mrchromebox.tech/docs/supported-devices.html) list.

## Files

- `flash/build.sh` - on a PC: downloads the Debian netinst kernel/initrd and
  Intel firmware (checksum-verified against the suite's Release file) and builds
  `esp.img` (GRUB) and `debinst.img` (installer). `SUITE=trixie` by default.
- `flash/serve.sh` - on the PC: serves the images on :8000 and receives the
  stock firmware backup on :8001.
- `flash/prep.sh` - on the Chromebook: backs up the stock firmware to the PC,
  writes the installer into the ROOT slot ChromeOS isn't using (p3 or p5,
  detected) and GRUB into EFI-SYSTEM (p12), and reads both back to verify.
- `setup-wifi.sh` - on the new Debian: moves Wi-Fi from the installer's
  ifupdown / hand-run wpa_supplicant to NetworkManager, with rollback.
- `setup-chromebook.sh` - on the new Debian: i3 (startx, no display manager),
  Chromebook keyboard via keyd, touchpad, zram, browser, and pentest tool
  groups. Pulls light config from this repo (`--help` for all options).

## Steps

1. **Developer mode** (wipes the Chromebook): Esc+Refresh+Power, Ctrl+D, Enter.
   Wait for the wipe. From then on press Ctrl+D at the "OS verification is OFF"
   screen; never Space.
2. **Hardware write-protect off**: open the bottom, unplug the battery, remove
   the screw (see table), plug the battery back in. Check from the console
   (Ctrl+Alt+→, user `chronos`): `crossystem wpsw_cur` prints `0`.
3. **Build and serve** on the PC:
   ```
   bash flash/build.sh ~/cb/serve
   bash flash/serve.sh ~/cb/serve ~/cb/backup
   ```
4. **Prep** on the Chromebook (Wi-Fi connected), using the line `serve.sh` prints:
   ```
   cd /tmp && curl -O http://PC_IP:8000/prep.sh && sudo PC=http://PC_IP bash prep.sh
   ```
   Wait for `ALL DONE`; keep the `<board>-stock-*.rom` it uploads (the only way
   back to ChromeOS).
5. **Software write-protect off, then flash**:
   ```
   sudo flashrom --wp-disable && sudo flashrom --wp-range 0,0
   cd; curl -LOf https://mrchromebox.tech/firmware-util.sh && sudo bash firmware-util.sh
   ```
   Choose *UEFI (Full ROM)*; answer **n** to its own backup (prep.sh made one);
   reboot.
6. **Install Debian**: the first boot after flashing can stay black for a
   minute or two. GRUB then starts the installer. Install "standard system
   utilities" only for i3; guided partitioning, whole eMMC.
7. **After install**:
   ```
   sudo bash setup-wifi.sh --country US
   bash setup-chromebook.sh --country US        # --help: tool groups, --kali, --autologin,
                                                 # --remove-desktop (replace an existing Xfce etc.)
   ```

## Things that went wrong, and the fix

- **Network missing from scans** (installer and Debian, CYAN): Linux's default
  "world" Wi-Fi region hides some router channels. Set the country
  (`--country`), which both scripts persist in `/etc/modprobe.d/regdom.conf`.
- **Dead after closing the case while running** (no charge light): unplug the
  charger, reseat the battery connector, plug the charger in, power on.
- **Firmware script refuses Full ROM** with the screw out: software
  write-protect is still set; run the two `flashrom` commands in step 5.
- **Write-protect screw stripping**: next size up driver (PH1 for a worn PH0),
  rubber band between bit and screw, push hard, turn slowly; or grip the head
  with tape-padded pliers. Never drill it (metal shavings on the board).
