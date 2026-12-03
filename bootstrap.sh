#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="${ROOT_DIR}/.bootstrap-logs/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOG_DIR"

# $USER is not set in a bare container shell, which would trip `set -u`.
TARGET_USER="${SUDO_USER:-${USER:-$(id -un)}}"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
CURRENT_LOG="${LOG_DIR}/bootstrap.log"

DISTRO_ID=""
DISTRO_LIKE=""
PKG_FAMILY=""
AUR_HELPER=""
IS_CONTAINER=0
IS_LAPTOP=0
SWAP_NAME=""
SWAP_TYPE=""
SWAP_SIZE_BYTES=0
SWAP_REQUIRED_BYTES=0
MEM_TOTAL_BYTES=0
HIBERNATE_REBOOT_REQUIRED=0

ASSUME_YES=0
FORCE_REBUILD=0
LIST_ONLY=0
SELECTED_TASKS=()
SELECTED_MATCHED=()
KNOWN_TASKS=()

# ESP32-S3 is an Xtensa part, so it needs Espressif's Rust fork.
ESP32_TARGETS="esp32s3"

# Image used by --test. Default is the latest non-LTS Ubuntu release, which
# surfaces breakage from newer toolchains first; --lts pins the current LTS.
TEST_IMAGE="ubuntu:rolling"

# When set, a failing task is recorded and the run continues, so one --test
# pass reports every broken task instead of stopping at the first.
KEEP_GOING=0
FAILED_TASKS=()

# Profile selection. "all" runs everything (the historical behaviour); "min"
# runs only MIN_TASKS, plus whichever extras were explicitly enabled.
PROFILE="all"
EXTRAS_ALL=0
SELECTED_EXTRAS=()

# The minimum needed for a working Neovim setup and the desktop it runs in.
# Everything else is an extra: codex, java, esp32, slippi, discord, calibre,
# the extra package list, and the laptop power/hibernate tasks.
MIN_TASKS=(
  pkg-refresh
  packages
  fonts
  shell-tooling
  rust
  mold
  tree-sitter
  neovim
  chrome
  services
  dotfiles
)

# The "min" profile: everything a working Neovim setup needs, plus the desktop
# it runs on. Anything not required for that lives in the *_EXTRA_PACKAGES list
# and is installed only when extras are enabled.
ARCH_MIN_PACKAGES=(
  base-devel
  brightnessctl
  ca-certificates
  clang
  curl
  dbus
  dex
  eza
  fd
  foot
  fontconfig
  ghostty
  git
  git-lfs
  grim
  jq
  libpulse
  mako
  mold
  network-manager-applet
  networkmanager
  pavucontrol
  polkit-gnome
  psmisc
  ripgrep
  rofi
  rustup
  slurp
  stow
  sway
  swaybg
  swayidle
  swaylock
  tmux
  unzip
  waybar
  wget
  wireplumber
  wl-clipboard
  xdg-desktop-portal
  xdg-desktop-portal-wlr
  zsh
)

ARCH_EXTRA_PACKAGES=(
  acpi
  blueman
  bluez
  bluez-utils
  btop
  calibre
  gimp
  github-cli
  libreoffice-fresh
  lm_sensors
  nushell
  obs-studio
  power-profiles-daemon
  thunar
  vlc
  zip
)

DEB_MIN_PACKAGES=(
  brightnessctl
  build-essential
  ca-certificates
  clang
  curl
  dbus-user-session
  dex
  eza
  fd-find
  foot
  fontconfig
  git
  git-lfs
  gnupg
  grim
  jq
  mako-notifier
  network-manager
  network-manager-gnome
  pavucontrol
  policykit-1-gnome
  psmisc
  pulseaudio-utils
  ripgrep
  rofi
  slurp
  stow
  sway
  swaybg
  swayidle
  swaylock
  tmux
  unzip
  waybar
  wget
  wireplumber
  wl-clipboard
  xdg-desktop-portal
  xdg-desktop-portal-wlr
  zsh
)

DEB_EXTRA_PACKAGES=(
  acpi
  blueman
  bluez
  btop
  gh
  gimp
  libreoffice
  lm-sensors
  obs-studio
  power-profiles-daemon
  thunar
  vlc
  zip
)

MOLD_BUILD_DEPS=(
  clang
  cmake
  lld
  ninja-build
  pkg-config
  zlib1g-dev
)

NEOVIM_ARCH_BUILD_DEPS=(
  cmake
  gettext
  ninja
  unzip
)

NEOVIM_DEB_BUILD_DEPS=(
  autoconf
  automake
  cmake
  gettext
  libtool
  ninja-build
  pkg-config
  unzip
)

TREE_SITTER_DEB_BUILD_DEPS=(
  clang
  libclang-dev
)

TREE_SITTER_ARCH_BUILD_DEPS=(
  clang
)

PYENV_DEB_BUILD_DEPS=(
  libbz2-dev
  libffi-dev
  liblzma-dev
  libncursesw5-dev
  libreadline-dev
  libsqlite3-dev
  libssl-dev
  tk-dev
  xz-utils
  zlib1g-dev
)

PYENV_ARCH_BUILD_DEPS=(
  bzip2
  libffi
  openssl
  readline
  sqlite
  tk
  xz
  zlib
)

log() {
  printf '%s\n' "$*"
}

warn() {
  printf 'WARN: %s\n' "$*" >&2
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

human_bytes() {
  numfmt --to=iec --suffix=B "$1"
}

slugify() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's|[ /]+|-|g; s|[^a-z0-9._-]||g'
}

prompt() {
  local message="$1"
  local default="${2:-}"
  local answer

  if [ -n "$default" ]; then
    read -r -p "${message} [${default}]: " answer
    printf '%s' "${answer:-$default}"
    return
  fi

  read -r -p "${message}: " answer
  printf '%s' "$answer"
}

confirm_yes() {
  local message="$1"
  local answer

  if [ "$ASSUME_YES" -eq 1 ]; then
    log "${message} [Y/n]: y (assumed via -y)"
    return 0
  fi

  answer="$(prompt "${message} [Y/n]" "Y")"
  case "${answer,,}" in
    y|yes|"") return 0 ;;
    n|no) return 1 ;;
    *) warn "Please answer y or n."; confirm_yes "$message" ;;
  esac
}

run_logged() {
  local description="$1"
  shift

  log
  log "==> ${description}"
  printf '    ' | tee -a "$CURRENT_LOG" >/dev/null
  printf '%q ' "$@" | tee -a "$CURRENT_LOG" >/dev/null
  printf '\n' | tee -a "$CURRENT_LOG" >/dev/null

  "$@" 2>&1 | tee -a "$CURRENT_LOG"
}

run_root_logged() {
  local description="$1"
  shift

  if [ "$EUID" -eq 0 ]; then
    run_logged "$description" "$@"
  else
    run_logged "$description" sudo "$@"
  fi
}

run_target_shell_logged() {
  local description="$1"
  local script="$2"

  if [ "$EUID" -eq 0 ]; then
    run_logged "$description" sudo -u "$TARGET_USER" env HOME="$TARGET_HOME" bash -lc "$script"
  else
    run_logged "$description" bash -lc "$script"
  fi
}

ensure_target_file() {
  local file="$1"

  if [ "$EUID" -eq 0 ]; then
    run_logged "Create ${file}" sudo -u "$TARGET_USER" env HOME="$TARGET_HOME" bash -lc "mkdir -p '$(dirname "$file")' && touch '$file'"
  else
    run_logged "Create ${file}" bash -lc "mkdir -p '$(dirname "$file")' && touch '$file'"
  fi
}

replace_or_append_assignment() {
  local file="$1"
  local key="$2"
  local value="$3"
  local tmp

  tmp="$(mktemp)"
  if [ -f "$file" ]; then
    awk -v key="$key" -v value="$value" '
      BEGIN { done = 0 }
      $0 ~ "^" key "=" {
        print key "=" value
        done = 1
        next
      }
      { print }
      END {
        if (!done) {
          print key "=" value
        }
      }
    ' "$file" >"$tmp"
  else
    printf '%s=%s\n' "$key" "$value" >"$tmp"
  fi

  run_root_logged "Install ${file}" install -m 0644 "$tmp" "$file"
  rm -f "$tmp"
}

ensure_grub_kernel_arg() {
  local arg="$1"
  local grub_file="/etc/default/grub"
  local current quoted

  [ -f "$grub_file" ] || return 1

  current="$(grep -E '^GRUB_CMDLINE_LINUX_DEFAULT=' "$grub_file" | head -n1 || true)"
  if [ -n "$current" ]; then
    current="${current#*=}"
    current="${current%\"}"
    current="${current#\"}"
  else
    current="$(grep -E '^GRUB_CMDLINE_LINUX=' "$grub_file" | head -n1 || true)"
    current="${current#*=}"
    current="${current%\"}"
    current="${current#\"}"
  fi

  case " $current " in
    *" ${arg} "*) return 0 ;;
  esac

  case "$arg" in
    resume=*)
      current="$(printf '%s' "$current" | sed -E 's/(^| )resume=[^ ]+//g; s/(^| )resume_offset=[^ ]+//g; s/  +/ /g; s/^ //; s/ $//')"
      ;;
  esac
  current="${current:+${current} }${arg}"
  quoted="\"${current}\""

  if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' "$grub_file"; then
    replace_or_append_assignment "$grub_file" "GRUB_CMDLINE_LINUX_DEFAULT" "$quoted"
  else
    replace_or_append_assignment "$grub_file" "GRUB_CMDLINE_LINUX" "$quoted"
  fi
}

ensure_loader_entry_arg() {
  local arg="$1"
  local entry file tmp default_pattern

  if [ -f /boot/loader/loader.conf ]; then
    default_pattern="$(awk '/^default[[:space:]]+/ { print $2; exit }' /boot/loader/loader.conf)"
    default_pattern="${default_pattern%.conf}"
    if [ -n "$default_pattern" ]; then
      shopt -s nullglob
      local -a matches=(/boot/loader/entries/${default_pattern}.conf)
      shopt -u nullglob
      if [ "${#matches[@]}" -gt 0 ]; then
        entry="${matches[0]}"
      fi
    fi
  fi

  if [ -z "${entry:-}" ]; then
    entry="$(find /boot/loader/entries -maxdepth 1 -type f -name '*.conf' | head -n1 || true)"
  fi
  [ -n "$entry" ] || return 1

  file="$entry"
  tmp="$(mktemp)"
  awk -v arg="$arg" -v is_resume="$(case "$arg" in resume=*) echo 1;; *) echo 0;; esac)" '
    BEGIN { done = 0 }
    /^options[[:space:]]+/ {
      line = $0
      if (index(" " line " ", " " arg " ")) { print; done = 1; next }
      if (is_resume) {
        sub(/(^| )resume=[^ ]+/, "", line)
        sub(/(^| )resume_offset=[^ ]+/, "", line)
      }
      gsub(/[[:space:]]+/, " ", line)
      sub(/[[:space:]]+$/, "", line)
      print line " " arg
      done = 1
      next
    }
    { print }
    END {
      if (!done) {
        print "options " arg
      }
    }
  ' "$file" >"$tmp"
  run_root_logged "Install ${file}" install -m 0644 "$tmp" "$file"
  rm -f "$tmp"
}

require_linux() {
  [ "$(uname -s)" = "Linux" ] || die "This bootstrap only supports Linux."
}

detect_container() {
  if [ -f /.dockerenv ] || [ -f /run/.containerenv ]; then
    IS_CONTAINER=1
    return
  fi

  if grep -qaE '(docker|podman|containerd|lxc)' /proc/1/cgroup 2>/dev/null; then
    IS_CONTAINER=1
  fi
}

detect_distro() {
  [ -r /etc/os-release ] || die "Cannot read /etc/os-release."
  # shellcheck source=/dev/null
  . /etc/os-release

  DISTRO_ID="${ID:-}"
  DISTRO_LIKE="${ID_LIKE:-}"

  case "$DISTRO_ID" in
    arch)
      PKG_FAMILY="arch"
      ;;
    ubuntu|debian)
      PKG_FAMILY="deb"
      ;;
    *)
      case "$DISTRO_LIKE" in
        *arch*)
          PKG_FAMILY="arch"
          ;;
        *debian*|*ubuntu*)
          PKG_FAMILY="deb"
          ;;
        *)
          die "Unsupported distro: ${DISTRO_ID:-unknown}"
          ;;
      esac
      ;;
  esac

  if [ "$PKG_FAMILY" = "arch" ]; then
    if command -v paru >/dev/null 2>&1; then
      AUR_HELPER="paru"
    elif command -v yay >/dev/null 2>&1; then
      AUR_HELPER="yay"
    fi
  fi
}

detect_laptop() {
  if [ "$IS_CONTAINER" -eq 1 ]; then
    IS_LAPTOP=0
    return
  fi

  if ls /sys/class/power_supply/BAT* >/dev/null 2>&1; then
    IS_LAPTOP=1
    return
  fi

  if [ -r /sys/class/dmi/id/chassis_type ]; then
    case "$(cat /sys/class/dmi/id/chassis_type)" in
      8|9|10|14)
        IS_LAPTOP=1
        ;;
    esac
  fi
}

detect_swap() {
  if [ "$IS_CONTAINER" -eq 1 ]; then
    SWAP_NAME=""
    SWAP_TYPE=""
    SWAP_SIZE_BYTES=0
    SWAP_REQUIRED_BYTES=0
    MEM_TOTAL_BYTES=0
    return
  fi

  MEM_TOTAL_BYTES="$(( $(awk '/MemTotal:/ { print $2 }' /proc/meminfo) * 1024 ))"
  local gib=$((1024 * 1024 * 1024))
  local memory_gib=$(( (MEM_TOTAL_BYTES + gib - 1) / gib ))
  local required_gib=$(( ((memory_gib + 3) / 4) * 4 ))
  SWAP_REQUIRED_BYTES=$((required_gib * gib))

  SWAP_NAME=""
  SWAP_TYPE=""
  SWAP_SIZE_BYTES=0

  if command -v swapon >/dev/null 2>&1; then
    local name type size
    while read -r name type size; do
      if [ -n "$name" ] && [ "${size:-0}" -gt "$SWAP_SIZE_BYTES" ]; then
        SWAP_NAME="$name"
        SWAP_TYPE="$type"
        SWAP_SIZE_BYTES="$size"
      fi
    done < <(swapon --show=NAME,TYPE,SIZE --bytes --noheadings || true)
  fi
}

print_summary() {
  log "Bootstrap root: ${ROOT_DIR}"
  log "Logs: ${LOG_DIR}"
  log "Target user: ${TARGET_USER}"
  log "Target home: ${TARGET_HOME}"
  log "Distro family: ${PKG_FAMILY} (${DISTRO_ID})"
  if [ "$IS_CONTAINER" -eq 1 ]; then
    log "Container detection: yes"
  else
    log "Container detection: no"
  fi

  if [ -n "$AUR_HELPER" ]; then
    log "Arch helper: ${AUR_HELPER}"
  elif [ "$PKG_FAMILY" = "arch" ]; then
    log "Arch helper: none detected"
  fi

  if [ "$IS_LAPTOP" -eq 1 ]; then
    log "Laptop detection: yes"
  else
    log "Laptop detection: no"
  fi

  if [ -n "$SWAP_NAME" ]; then
    log "Swap: ${SWAP_NAME} (${SWAP_TYPE}, $(human_bytes "$SWAP_SIZE_BYTES"))"
    if [ "$SWAP_SIZE_BYTES" -lt "$MEM_TOTAL_BYTES" ]; then
      log "Hibernation swap needed: $(human_bytes "$SWAP_REQUIRED_BYTES")"
    fi
  else
    log "Swap: none detected"
    log "Hibernation swap needed: $(human_bytes "$SWAP_REQUIRED_BYTES")"
  fi
}

# --- already-installed detection -------------------------------------------
# Path-based on purpose: these run as root under sudo, so probing $PATH would
# inspect root's environment rather than the target user's.
#
# Tasks without a check here always run; pkg-refresh, packages, dotfiles,
# services and the laptop tasks are all idempotent re-runs by design.

check_codex_installed() {
  [ -x "$TARGET_HOME/.local/share/pnpm/bin/codex" ]
}

check_fonts_installed() {
  [ -f "$TARGET_HOME/.local/share/fonts/nerd-fonts-symbols/SymbolsNerdFontMono-Regular.ttf" ]
}

check_tree_sitter_installed() {
  [ -x "$TARGET_HOME/.cargo/bin/tree-sitter" ]
}

check_rust_installed() {
  [ -x "$TARGET_HOME/.cargo/bin/rustup" ]
}

check_esp32_installed() {
  [ -x "$TARGET_HOME/.cargo/bin/espup" ] &&
    [ -x "$TARGET_HOME/.cargo/bin/espflash" ] &&
    [ -d "$TARGET_HOME/.rustup/toolchains/esp" ]
}

check_shell_tooling_installed() {
  [ -d "$TARGET_HOME/.oh-my-zsh" ] &&
    [ -d "$TARGET_HOME/.local/share/pnpm" ] &&
    [ -d "$TARGET_HOME/.pyenv" ]
}

check_neovim_installed() {
  command -v nvim >/dev/null 2>&1
}

check_mold_installed() {
  command -v mold >/dev/null 2>&1
}

check_java_installed() {
  command -v java >/dev/null 2>&1
}

check_chrome_installed() {
  command -v google-chrome-stable >/dev/null 2>&1 || command -v google-chrome >/dev/null 2>&1
}

check_discord_installed() {
  command -v discord >/dev/null 2>&1
}

check_calibre_installed() {
  command -v calibre >/dev/null 2>&1
}

check_slippi_installed() {
  [ -x "$TARGET_HOME/.local/bin/slippi-launcher" ]
}

task_in_profile() {
  local name="$1"
  local entry

  [ "$PROFILE" = "all" ] && return 0

  for entry in "${MIN_TASKS[@]}"; do
    [ "$entry" = "$name" ] && return 0
  done

  # Not a min task, so it is an extra: run it only if extras were requested.
  [ "$EXTRAS_ALL" -eq 1 ] && return 0

  for entry in ${SELECTED_EXTRAS[@]+"${SELECTED_EXTRAS[@]}"}; do
    [ "$entry" = "$name" ] && return 0
  done

  return 1
}

task_selected() {
  local name="$1"
  local sel

  [ "${#SELECTED_TASKS[@]}" -eq 0 ] && return 0

  for sel in "${SELECTED_TASKS[@]}"; do
    if [ "$sel" = "$name" ]; then
      SELECTED_MATCHED+=("$name")
      return 0
    fi
  done

  return 1
}

# Tasks opt into "already installed" detection by defining a
# check_<name>_installed function; anything without one always runs.
task_is_installed() {
  local name="$1"
  local fn="check_${name//-/_}_installed"

  declare -F "$fn" >/dev/null 2>&1 || return 1
  "$fn"
}

task() {
  local name="$1"
  local label="$2"
  local run_fn="$3"
  local diag_fn="$4"
  local choice

  KNOWN_TASKS+=("$name")

  if [ "$LIST_ONLY" -eq 0 ]; then
    task_in_profile "$name" || return 0
  fi
  task_selected "$name" || return 0

  if [ "$LIST_ONLY" -eq 1 ]; then
    local tag="extra"
    local entry
    for entry in "${MIN_TASKS[@]}"; do
      [ "$entry" = "$name" ] && tag="min" && break
    done
    printf '  %-16s %-6s %s\n' "$name" "$tag" "$label"
    return 0
  fi

  if [ "$FORCE_REBUILD" -eq 0 ] && task_is_installed "$name"; then
    log
    log "Already installed: ${label} (pass -f to rebuild)"
    return 0
  fi

  if ! confirm_yes "Run step '${label}'?"; then
    log "Skipped: ${label}"
    return 0
  fi

  CURRENT_LOG="${LOG_DIR}/$(slugify "$label").log"
  : >"$CURRENT_LOG"

  while true; do
    if "$run_fn"; then
      log
      log "Completed: ${label}"
      return 0
    fi

    warn "Step failed: ${label}"
    warn "Log: ${CURRENT_LOG}"

    if [ "$KEEP_GOING" -eq 1 ]; then
      "$diag_fn" || true
      FAILED_TASKS+=("${name}: ${label} (log: ${CURRENT_LOG})")
      warn "Continuing after failure: ${label}"
      return 0
    fi

    if [ "$ASSUME_YES" -eq 1 ] || [ ! -t 0 ]; then
      "$diag_fn" || true
      die "Aborted during ${label} (non-interactive; rerun on a terminal to retry)"
    fi

    choice="$(prompt "Choose retry, skip, diagnose, or abort [r/s/d/a]" "r")"

    case "${choice,,}" in
      r|retry)
        continue
        ;;
      s|skip)
        log "Skipped after failure: ${label}"
        return 0
        ;;
      d|diagnose)
        "$diag_fn"
        ;;
      a|abort)
        die "Aborted during ${label}"
        ;;
      *)
        warn "Unknown choice: ${choice}"
        ;;
    esac
  done
}

diagnose_packages() {
  log
  log "Package manager diagnostics:"
  case "$PKG_FAMILY" in
    arch)
      log "- pacman version: $(pacman --version | head -n1)"
      if [ -n "$AUR_HELPER" ]; then
        log "- AUR helper version: $($AUR_HELPER --version | head -n1)"
      else
        log "- No AUR helper detected."
      fi
      ;;
    deb)
      log "- apt version: $(apt-get --version | head -n1)"
      ;;
  esac
}

diagnose_dotfiles() {
  log
  log "Stow diagnostics:"
  run_target_shell_logged "List dotfile packages" "cd '$ROOT_DIR/dotfiles' && find . -maxdepth 3 \( -type f -o -type l \) | sort; printf 'Neovim submodule: '; git -C '$ROOT_DIR' submodule status -- dotfiles/nvim || true; printf 'Neovim target: '; readlink -f '$TARGET_HOME/.config/nvim' || true"
}

diagnose_java() {
  log
  log "Java diagnostics:"
  command -v java >/dev/null 2>&1 && java -version || true
  command -v javac >/dev/null 2>&1 && javac -version || true
}

diagnose_chrome() {
  log
  log "Chrome diagnostics:"
  if [ "$PKG_FAMILY" = "arch" ] && [ -z "$AUR_HELPER" ]; then
    log "- Chrome on Arch needs an AUR helper. The bootstrap can build paru-bin if you allow it."
  fi
  command -v google-chrome >/dev/null 2>&1 && google-chrome --version || true
  command -v google-chrome-stable >/dev/null 2>&1 && google-chrome-stable --version || true
}

diagnose_discord() {
  log
  log "Discord diagnostics:"
  command -v discord >/dev/null 2>&1 && log "- discord command: $(command -v discord)" || log "- discord command: missing"
  case "$PKG_FAMILY" in
    arch)
      pacman -Q discord >/dev/null 2>&1 && pacman -Q discord || true
      ;;
    deb)
      dpkg-query -W -f='${Package} ${Version}\n' discord 2>/dev/null || true
      ;;
  esac
}

diagnose_calibre() {
  log
  log "Calibre diagnostics:"
  command -v calibre >/dev/null 2>&1 && calibre --version || true
}

diagnose_rust() {
  log
  log "Rust diagnostics:"
  run_target_shell_logged "Rust toolchain check" "command -v rustup >/dev/null 2>&1 && rustup show || true"
}

diagnose_tree_sitter_cli() {
  log
  log "tree-sitter CLI diagnostics:"
  run_target_shell_logged "tree-sitter check" "source '$TARGET_HOME/.cargo/env' 2>/dev/null || true; command -v tree-sitter >/dev/null 2>&1 && tree-sitter --version || echo 'tree-sitter: missing'"
}

diagnose_fonts() {
  log
  log "Nerd Font symbols diagnostics:"
  run_target_shell_logged "Check symbol font" "fc-match 'Symbols Nerd Font Mono'; fc-list ':charset=f0ca3' family"
}

diagnose_esp32_tooling() {
  log
  log "ESP32 tooling diagnostics:"
  run_target_shell_logged "ESP toolchain check" "source '$TARGET_HOME/.cargo/env' 2>/dev/null || true; for c in espup espflash cargo-espflash esp-generate probe-rs; do if command -v \$c >/dev/null 2>&1; then printf '%s: ready\n' \"\$c\"; else printf '%s: missing\n' \"\$c\"; fi; done; rustup toolchain list 2>/dev/null | grep -q '^esp' && echo 'esp rust toolchain: present' || echo 'esp rust toolchain: missing'"
  [ -f /etc/udev/rules.d/99-esp32.rules ] && log "- ESP32 udev rule: present" || log "- ESP32 udev rule: missing"
}

diagnose_shell_tooling() {
  log
  log "Shell tooling diagnostics:"
  command -v zsh >/dev/null 2>&1 && zsh --version || true
  run_target_shell_logged "Shell runtime check" "printf 'Default shell: %s\n' \"\$(getent passwd '$TARGET_USER' | cut -d: -f7)\"; [ -d '$TARGET_HOME/.oh-my-zsh' ] && printf 'oh-my-zsh: installed\n' || printf 'oh-my-zsh: missing\n'; [ -d '$TARGET_HOME/.local/share/pnpm' ] && printf 'pnpm dir: present\n' || printf 'pnpm dir: missing\n'; [ -d '$TARGET_HOME/.pyenv' ] && printf 'pyenv dir: present\n' || printf 'pyenv dir: missing\n'; zsh -lic 'command -v pnpm >/dev/null 2>&1 && echo pnpm: ready || echo pnpm: missing; command -v node >/dev/null 2>&1 && echo node: ready || echo node: missing; command -v pyenv >/dev/null 2>&1 && echo pyenv: ready || echo pyenv: missing; command -v fd >/dev/null 2>&1 && echo fd: ready || command -v fdfind >/dev/null 2>&1 && echo fdfind: ready || echo fd: missing'"
}

diagnose_codex_cli() {
  log
  log "Codex CLI diagnostics:"
  run_target_shell_logged "Codex CLI check" "export PNPM_HOME='$TARGET_HOME/.local/share/pnpm'; export PATH=\"\$PNPM_HOME:\$PNPM_HOME/bin:\$PATH\"; command -v codex >/dev/null 2>&1 && codex --version || echo 'codex: missing'"
}

diagnose_mold() {
  log
  log "mold diagnostics:"
  command -v mold >/dev/null 2>&1 && mold --version || true
  run_target_shell_logged "Cargo mold config" "if [ -f '$TARGET_HOME/.cargo/config.toml' ]; then sed -n '1,120p' '$TARGET_HOME/.cargo/config.toml'; fi"
}

diagnose_neovim() {
  log
  log "Neovim diagnostics:"
  command -v nvim >/dev/null 2>&1 && nvim --version | head -n1 || log "nvim: missing"
  if [ -d "$TARGET_HOME/.local/src/neovim/.git" ]; then
    log "- Source directory: $TARGET_HOME/.local/src/neovim"
    git -C "$TARGET_HOME/.local/src/neovim" describe --tags --always 2>/dev/null || true
  fi
}

diagnose_services() {
  log
  log "Service diagnostics:"
  run_root_logged "Systemctl status summary" systemctl --no-pager --full status NetworkManager bluetooth power-profiles-daemon || true
  [ -f /etc/udev/rules.d/99-power-profile-ac.rules ] && log "- Power-profile AC udev rule: present" || log "- Power-profile AC udev rule: missing"
}

diagnose_hibernate() {
  log
  log "Hibernate diagnostics:"
  log "- Memory: $(human_bytes "$MEM_TOTAL_BYTES")"
  log "- Required hibernation swap: $(human_bytes "$SWAP_REQUIRED_BYTES")"
  if [ -n "$SWAP_NAME" ]; then
    log "- Swap: ${SWAP_NAME} (${SWAP_TYPE}, $(human_bytes "$SWAP_SIZE_BYTES"))"
  else
    log "- No swap detected."
  fi
  log "- Kernel cmdline:"
  cat /proc/cmdline
  log "- Kernel sleep states: $(cat /sys/power/state 2>/dev/null || echo unavailable)"
  log "- Lid switch init state: $(cat /sys/module/button/parameters/lid_init_state 2>/dev/null || echo unavailable)"

  # Report what logind is *actually* using, not just what is on disk: logind
  # caches config at startup, so an un-reloaded drop-in silently does nothing.
  if command -v busctl >/dev/null 2>&1; then
    local prop
    for prop in HandleLidSwitch HandleLidSwitchExternalPower HandleLidSwitchDocked; do
      log "- Live ${prop}: $(busctl get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager "$prop" 2>/dev/null || echo unavailable)"
    done
    log "- CanSuspendThenHibernate: $(busctl call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager CanSuspendThenHibernate 2>/dev/null || echo unavailable)"
  fi
  log "- Configured hibernate delay: $(systemd-analyze cat-config systemd/sleep.conf 2>/dev/null | grep -i '^HibernateDelaySec=' | tail -n1 || echo 'unset (systemd default)')"

  local blocker
  blocker="$(systemd-inhibit --list 2>/dev/null | grep -i "handle-lid-switch" || true)"
  if [ -n "$blocker" ]; then
    log "- Lid switch inhibitors present:"
    printf '%s\n' "$blocker"
  else
    log "- Lid switch inhibitors: none"
  fi
  if command -v mokutil >/dev/null 2>&1; then
    log "- $(mokutil --sb-state 2>/dev/null || echo 'Secure Boot state unavailable')"
  fi
  log "- Known boot targets:"
  [ -f /etc/default/grub ] && log "  * /etc/default/grub"
  [ -d /boot/loader/entries ] && log "  * /boot/loader/entries"
}

diagnose_slippi() {
  log
  log "Slippi diagnostics:"
  run_target_shell_logged "Slippi install check" "if [ -x '$TARGET_HOME/.local/bin/slippi-launcher' ]; then echo 'launcher wrapper: present'; else echo 'launcher wrapper: missing'; fi; if [ -d '$TARGET_HOME/.local/opt/slippi-launcher/current' ]; then printf 'install dir: %s\n' '$TARGET_HOME/.local/opt/slippi-launcher/current'; find '$TARGET_HOME/.local/opt/slippi-launcher/current' -maxdepth 1 \\( -type f -o -type l \\) | sort; else echo 'install dir: missing'; fi; if [ -d '$TARGET_HOME/.local/src/slippi-launcher/.git' ]; then printf 'source dir: %s\n' '$TARGET_HOME/.local/src/slippi-launcher'; fi; zsh -lic 'command -v node >/dev/null 2>&1 && node -v || true; command -v npm >/dev/null 2>&1 && npm -v || true'"
}

refresh_arch() {
  run_root_logged "Refresh and upgrade pacman packages" pacman -Syu --noconfirm
}

refresh_deb() {
  run_root_logged "Refresh apt metadata" apt-get update
}

install_common_arch() {
  run_root_logged "Install Arch base packages" pacman -S --needed --noconfirm "${ARCH_MIN_PACKAGES[@]}"
}

install_extra_arch() {
  run_root_logged "Install Arch extra packages" pacman -S --needed --noconfirm "${ARCH_EXTRA_PACKAGES[@]}"
}

install_common_deb() {
  run_root_logged "Install Debian/Ubuntu base packages" apt-get install -y "${DEB_MIN_PACKAGES[@]}"
  # Older Debian/Ubuntu releases do not package Ghostty, and one unknown name
  # would fail the whole apt-get install above.
  if apt-cache show ghostty >/dev/null 2>&1; then
    run_root_logged "Install Ghostty from apt" apt-get install -y ghostty
  else
    warn "Ghostty is not available from apt on this system. Sway's terminal shortcut expects it; install it manually or bind foot instead."
  fi
}

install_extra_deb() {
  run_root_logged "Install Debian/Ubuntu extra packages" apt-get install -y "${DEB_EXTRA_PACKAGES[@]}"
}

install_nerd_font_symbols() {
  # The symbols-only font supplies Neovim icons without changing the text font.
  run_target_shell_logged "Install Nerd Font symbols" "$(cat <<'EOF'
set -euo pipefail
font_dir="$HOME/.local/share/fonts/nerd-fonts-symbols"
font_tmp="$(mktemp -d)"
trap 'rm -rf -- "$font_tmp"' EXIT
curl -fsSL -o "$font_tmp/symbols.zip" https://github.com/ryanoasis/nerd-fonts/releases/download/v3.5.1/NerdFontsSymbolsOnly.zip
printf '%s  %s\n' fdca3682534f6f65e1ccb2345b0362ccf67d9b8eca7c8025330946e93e2473bc "$font_tmp/symbols.zip" | sha256sum --check --status
unzip -q "$font_tmp/symbols.zip" -d "$font_tmp/extracted"
install -Dm644 "$font_tmp/extracted/SymbolsNerdFontMono-Regular.ttf" "$font_dir/SymbolsNerdFontMono-Regular.ttf"
install -m644 "$font_tmp/extracted/LICENSE" "$font_dir/LICENSE"
fc-cache -f "$font_dir"
EOF
)"
}

ensure_aur_helper() {
  local tmpdir

  [ -n "$AUR_HELPER" ] && return 0

  if ! confirm_yes "No AUR helper detected. Build and install 'paru-bin' so Google Chrome can be installed?"; then
    return 1
  fi

  if [ "$EUID" -eq 0 ]; then
    tmpdir="$(sudo -u "$TARGET_USER" mktemp -d)"
  else
    tmpdir="$(mktemp -d)"
  fi

  run_root_logged "Install Arch AUR build dependencies" pacman -S --needed --noconfirm base-devel git
  run_target_shell_logged "Clone paru-bin" "git clone https://aur.archlinux.org/paru-bin.git '$tmpdir/paru-bin'"
  run_target_shell_logged "Build and install paru-bin" "cd '$tmpdir/paru-bin' && makepkg -si --noconfirm"
  AUR_HELPER="paru"
}

install_java_arch() {
  run_root_logged "Install OpenJDK 25 on Arch" pacman -S --needed --noconfirm jdk-openjdk
}

install_java_deb() {
  local tmpdir archive extracted

  tmpdir="$(mktemp -d)"
  archive="${tmpdir}/openjdk25.tar.gz"
  run_logged "Download Temurin OpenJDK 25" curl -fsSL -o "$archive" "https://api.adoptium.net/v3/binary/latest/25/ga/linux/x64/jdk/hotspot/normal/eclipse"
  run_logged "Extract Temurin archive" tar -xzf "$archive" -C "$tmpdir"
  extracted="$(find "$tmpdir" -maxdepth 1 -type d -name 'jdk-*' | head -n1)"
  [ -n "$extracted" ] || return 1

  run_root_logged "Refresh /opt/jdk-25" rm -rf /opt/jdk-25
  run_root_logged "Install JDK 25 into /opt/jdk-25" mv "$extracted" /opt/jdk-25
  run_root_logged "Register java alternative" update-alternatives --install /usr/bin/java java /opt/jdk-25/bin/java 2525
  run_root_logged "Register javac alternative" update-alternatives --install /usr/bin/javac javac /opt/jdk-25/bin/javac 2525
  run_root_logged "Select java alternative" update-alternatives --set java /opt/jdk-25/bin/java
  run_root_logged "Select javac alternative" update-alternatives --set javac /opt/jdk-25/bin/javac

  local profile_file tmp_profile
  profile_file="/etc/profile.d/java25.sh"
  tmp_profile="$(mktemp)"
  cat >"$tmp_profile" <<'EOF'
export JAVA_HOME=/opt/jdk-25
export PATH="$JAVA_HOME/bin:$PATH"
EOF
  run_root_logged "Install ${profile_file}" install -m 0644 "$tmp_profile" "$profile_file"
  rm -f "$tmp_profile"
}

install_java() {
  case "$PKG_FAMILY" in
    arch) install_java_arch ;;
    deb) install_java_deb ;;
  esac
}

install_chrome_arch() {
  ensure_aur_helper || return 1
  run_target_shell_logged "Install Google Chrome from AUR" "$AUR_HELPER -S --needed --noconfirm google-chrome"
}

install_chrome_deb() {
  local tmpdir deb_path

  tmpdir="$(mktemp -d)"
  deb_path="${tmpdir}/google-chrome-stable_current_amd64.deb"
  run_logged "Download Google Chrome" curl -fsSL -o "$deb_path" "https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb"
  run_root_logged "Install Google Chrome" apt install -y "$deb_path"
}

install_chrome() {
  case "$PKG_FAMILY" in
    arch) install_chrome_arch ;;
    deb) install_chrome_deb ;;
  esac
}

install_discord_arch() {
  run_root_logged "Install Discord on Arch" pacman -S --needed --noconfirm discord
}

install_discord_deb() {
  local tmpdir deb_path

  tmpdir="$(mktemp -d)"
  deb_path="${tmpdir}/discord.deb"
  run_logged "Download Discord" curl -fL -o "$deb_path" "https://discord.com/api/download?platform=linux&format=deb"
  run_root_logged "Install Discord" apt install -y "$deb_path"
}

install_discord() {
  case "$PKG_FAMILY" in
    arch) install_discord_arch ;;
    deb) install_discord_deb ;;
  esac
}

install_calibre_arch() {
  run_root_logged "Ensure calibre is installed on Arch" pacman -S --needed --noconfirm calibre
}

install_calibre_deb() {
  run_root_logged "Install calibre from the official Linux installer" bash -lc "wget -nv -O- https://download.calibre-ebook.com/linux-installer.sh | sh /dev/stdin"
}

install_calibre() {
  case "$PKG_FAMILY" in
    arch) install_calibre_arch ;;
    deb) install_calibre_deb ;;
  esac
}

install_rust_arch() {
  run_root_logged "Ensure rustup is installed on Arch" pacman -S --needed --noconfirm rustup
  run_target_shell_logged "Install Rust stable toolchain" "rustup default stable && rustup component add clippy rustfmt"
}

install_rust_deb() {
  run_target_shell_logged "Install Rustup stable" "if [ ! -x '$TARGET_HOME/.cargo/bin/rustup' ]; then curl https://sh.rustup.rs -sSf | sh -s -- -y --profile default --default-toolchain stable; fi"
  run_target_shell_logged "Install Rust stable components" "source '$TARGET_HOME/.cargo/env' && rustup component add clippy rustfmt"
}

install_rust() {
  case "$PKG_FAMILY" in
    arch) install_rust_arch ;;
    deb) install_rust_deb ;;
  esac
}

install_tree_sitter_cli() {
  case "$PKG_FAMILY" in
    arch)
      run_root_logged "Install tree-sitter build dependencies" pacman -S --needed --noconfirm "${TREE_SITTER_ARCH_BUILD_DEPS[@]}"
      ;;
    deb)
      run_root_logged "Install tree-sitter build dependencies" apt-get install -y "${TREE_SITTER_DEB_BUILD_DEPS[@]}"
      ;;
  esac

  # nvim-treesitter's "main" branch dropped vendored parser sources and shells
  # out to the tree-sitter CLI to generate them, so the CLI is a hard
  # requirement for the Neovim config rather than an optional extra.
  #
  # LIBCLANG_PATH is unset for the build on purpose: the ESP-IDF Rust toolchain
  # exports a cross-compiler libclang whose resource directory does not resolve
  # (empty InstalledDir), which makes bindgen fail to find stdbool.h while
  # building tree-sitter-cli's dependencies.
  run_target_shell_logged "Install tree-sitter CLI" "source '$TARGET_HOME/.cargo/env' 2>/dev/null || true; env -u LIBCLANG_PATH cargo install tree-sitter-cli --locked"
}

install_esp32_tooling() {
  local rule_tmp

  # ESP32-S3 is an Xtensa core, which upstream Rust cannot target, so espup
  # installs Espressif's Rust fork along with the matching esp-clang and
  # writes ~/export-esp.sh holding the env that toolchain needs.
  #
  # LIBCLANG_PATH is unset for every cargo install here for the same reason as
  # in install_tree_sitter_cli: once espup has run, the shell exports a
  # cross-compiler libclang that breaks bindgen for host builds.
  run_target_shell_logged "Install espup" "source '$TARGET_HOME/.cargo/env' 2>/dev/null || true; env -u LIBCLANG_PATH cargo install espup --locked"
  run_target_shell_logged "Install ESP Rust toolchain for ${ESP32_TARGETS}" "source '$TARGET_HOME/.cargo/env' 2>/dev/null || true; espup install --targets '${ESP32_TARGETS}'"
  run_target_shell_logged "Install ESP flash and debug tooling" "source '$TARGET_HOME/.cargo/env' 2>/dev/null || true; env -u LIBCLANG_PATH cargo install espflash cargo-espflash esp-generate probe-rs-tools --locked"

  rule_tmp="$(mktemp)"
  cat >"$rule_tmp" <<'EOF'
# Espressif USB-JTAG/serial bridge on ESP32-S3. The uaccess tag hands the
# device to the active seat's user, so no dialout membership is required.
SUBSYSTEM=="tty", ATTRS{idVendor}=="303a", ATTRS{idProduct}=="1001", GROUP="plugdev", MODE="0660", TAG+="uaccess"
EOF
  run_root_logged "Install ESP32 udev rule" install -m 0644 "$rule_tmp" /etc/udev/rules.d/99-esp32.rules
  rm -f "$rule_tmp"
  run_root_logged "Reload udev rules" udevadm control --reload-rules
}

install_shell_tooling_arch() {
  run_root_logged "Install pyenv build dependencies on Arch" pacman -S --needed --noconfirm "${PYENV_ARCH_BUILD_DEPS[@]}"
}

install_shell_tooling_deb() {
  run_root_logged "Install pyenv build dependencies on Debian/Ubuntu" apt-get install -y "${PYENV_DEB_BUILD_DEPS[@]}"
}

install_shell_tooling() {
  local zsh_path current_shell

  case "$PKG_FAMILY" in
    arch) install_shell_tooling_arch ;;
    deb) install_shell_tooling_deb ;;
  esac

  zsh_path="$(command -v zsh)"
  [ -n "$zsh_path" ] || return 1

  if [ ! -d "${TARGET_HOME}/.oh-my-zsh" ]; then
    ensure_target_file "${TARGET_HOME}/.zshrc"
    run_target_shell_logged "Install Oh My Zsh" "sh -c \"\$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)\" \"\" --unattended"
  fi

  current_shell="$(getent passwd "$TARGET_USER" | cut -d: -f7)"
  if [ "$current_shell" != "$zsh_path" ]; then
    if confirm_yes "Make ${zsh_path} the default shell for ${TARGET_USER}?"; then
      run_root_logged "Set default shell to zsh" chsh -s "$zsh_path" "$TARGET_USER"
    fi
  fi

  if [ ! -d "${TARGET_HOME}/.local/share/pnpm" ]; then
    run_target_shell_logged "Install pnpm" "curl -fsSL https://get.pnpm.io/install.sh | sh -"
  fi

  run_target_shell_logged "Install latest Node LTS and npm via pnpm" "export PNPM_HOME='$TARGET_HOME/.local/share/pnpm'; export PATH=\"\$PNPM_HOME:\$PNPM_HOME/bin:\$PATH\"; pnpm runtime set node lts -g; pnpm add -g npm"

  if [ ! -d "${TARGET_HOME}/.pyenv" ]; then
    run_target_shell_logged "Install pyenv" "curl -fsSL https://pyenv.run | bash"
  fi
}

install_codex_cli() {
  run_target_shell_logged "Install Codex CLI" "export PNPM_HOME='$TARGET_HOME/.local/share/pnpm'; export PATH=\"\$PNPM_HOME:\$PNPM_HOME/bin:\$PATH\"; pnpm add -g @openai/codex"
}

install_mold_arch() {
  run_root_logged "Ensure mold is installed on Arch" pacman -S --needed --noconfirm mold
}

install_mold_from_source() {
  local tmpdir tag archive srcdir json

  tmpdir="$(mktemp -d)"
  run_root_logged "Install mold build dependencies" apt-get install -y "${MOLD_BUILD_DEPS[@]}"

  json="$(curl -fsSL https://api.github.com/repos/rui314/mold/releases/latest)"
  tag="$(printf '%s' "$json" | sed -n 's/^[[:space:]]*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
  [ -n "$tag" ] || return 1

  archive="${tmpdir}/mold-${tag}.tar.gz"
  run_logged "Download mold ${tag}" curl -fsSL -o "$archive" "https://github.com/rui314/mold/archive/refs/tags/${tag}.tar.gz"
  run_logged "Extract mold sources" tar -xzf "$archive" -C "$tmpdir"
  srcdir="$(find "$tmpdir" -maxdepth 1 -type d -name 'mold-*' | head -n1)"
  [ -n "$srcdir" ] || return 1

  run_logged "Configure mold build" bash -lc "cd '$srcdir' && cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_COMPILER=clang++"
  run_logged "Build mold" bash -lc "cd '$srcdir' && cmake --build build -j'$(nproc)'"
  run_root_logged "Install mold" bash -lc "cd '$srcdir' && cmake --install build"
}

install_mold_deb() {
  if apt-cache show mold >/dev/null 2>&1; then
    run_root_logged "Install mold from apt" apt-get install -y mold
  else
    warn "mold is not available from apt on this system. Falling back to a source build."
    install_mold_from_source
  fi
}

install_mold() {
  case "$PKG_FAMILY" in
    arch) install_mold_arch ;;
    deb) install_mold_deb ;;
  esac
}

install_neovim_from_source() {
  case "$PKG_FAMILY" in
    arch)
      run_root_logged "Install Neovim build dependencies" pacman -S --needed --noconfirm "${NEOVIM_ARCH_BUILD_DEPS[@]}"
      ;;
    deb)
      run_root_logged "Install Neovim build dependencies" apt-get install -y "${NEOVIM_DEB_BUILD_DEPS[@]}"
      ;;
  esac

  run_target_shell_logged "Clone or update Neovim source" "mkdir -p '$TARGET_HOME/.local/src'; if [ -d '$TARGET_HOME/.local/src/neovim/.git' ]; then git -C '$TARGET_HOME/.local/src/neovim' fetch --tags origin; git -C '$TARGET_HOME/.local/src/neovim' checkout --force stable; git -C '$TARGET_HOME/.local/src/neovim' reset --hard origin/stable; else git clone --branch stable --depth 1 https://github.com/neovim/neovim.git '$TARGET_HOME/.local/src/neovim'; fi"
  run_target_shell_logged "Build Neovim from source" "cd '$TARGET_HOME/.local/src/neovim'; make distclean >/dev/null 2>&1 || true; make CMAKE_BUILD_TYPE=Release CMAKE_INSTALL_PREFIX=/usr/local -j\$(nproc)"
  run_root_logged "Install Neovim from source" bash -lc "cd '$TARGET_HOME/.local/src/neovim' && make install"
}

install_slippi_from_source() {
  local custom_env

  custom_env="${ROOT_DIR}/dotfiles/oh-my-zsh-custom/.oh-my-zsh/custom/bootstrap-env.zsh"
  [ -f "$custom_env" ] || die "Missing zsh custom environment file: ${custom_env}"

  run_target_shell_logged "Clone or update Slippi Launcher source" "mkdir -p '$TARGET_HOME/.local/src'; if [ -d '$TARGET_HOME/.local/src/slippi-launcher/.git' ]; then git -C '$TARGET_HOME/.local/src/slippi-launcher' pull --ff-only; else git clone https://github.com/project-slippi/slippi-launcher.git '$TARGET_HOME/.local/src/slippi-launcher'; fi"
  run_target_shell_logged "Build Slippi Launcher from source" "export PNPM_HOME='$TARGET_HOME/.local/share/pnpm'; export PATH=\"\$PNPM_HOME:\$PNPM_HOME/bin:\$PATH\"; cd '$TARGET_HOME/.local/src/slippi-launcher'; npm install; npm run package"
  run_target_shell_logged "Install Slippi Launcher into ~/.local/opt" "set -e; src='$TARGET_HOME/.local/src/slippi-launcher/release/build'; dest='$TARGET_HOME/.local/opt/slippi-launcher'; rm -rf \"\$dest/current\"; mkdir -p \"\$dest\" '$TARGET_HOME/.local/share/icons/hicolor/512x512/apps'; if [ -d \"\$src/linux-unpacked\" ]; then cp -a \"\$src/linux-unpacked\" \"\$dest/current\"; elif appimage=\$(find \"\$src\" -maxdepth 1 -type f -name '*.AppImage' | head -n1); [ -n \"\${appimage:-}\" ]; then mkdir -p \"\$dest/current\"; cp -a \"\$appimage\" \"\$dest/current/slippi-launcher.AppImage\"; chmod +x \"\$dest/current/slippi-launcher.AppImage\"; else echo 'No installable Slippi build artifact found.' >&2; exit 1; fi; if [ -f '$TARGET_HOME/.local/src/slippi-launcher/assets/icons/512x512.png' ]; then cp -f '$TARGET_HOME/.local/src/slippi-launcher/assets/icons/512x512.png' '$TARGET_HOME/.local/share/icons/hicolor/512x512/apps/slippi-launcher.png'; fi"
}

apply_dotfiles() {
  run_target_shell_logged "Initialize dotfile submodules" "git -C '$ROOT_DIR' submodule sync --recursive && git -C '$ROOT_DIR' submodule update --init --recursive"
  run_target_shell_logged "Apply Stow packages" "set -e; nvim_target='$ROOT_DIR/dotfiles/nvim'; if ! find \"\$nvim_target\" -mindepth 1 -maxdepth 1 -print -quit | grep -q .; then echo 'Neovim submodule is empty.' >&2; exit 1; fi; stamp=\$(date +%Y%m%d-%H%M%S); mkdir -p '$TARGET_HOME/.config'; for file in '$TARGET_HOME/.tmux.conf' '$TARGET_HOME/.gitconfig' '$TARGET_HOME/.inputrc' '$TARGET_HOME/.zshrc' '$TARGET_HOME/.codex/config.toml' '$TARGET_HOME/.codex/rules/default.rules' '$TARGET_HOME/.config/btop/btop.conf' '$TARGET_HOME/.config/chrome-flags.conf' '$TARGET_HOME/.config/gh/config.yml' '$TARGET_HOME/.config/foot/foot.ini' '$TARGET_HOME/.config/ghostty/config.ghostty' '$TARGET_HOME/.config/i3status/config' '$TARGET_HOME/.config/mako/config' '$TARGET_HOME/.config/sway/config' '$TARGET_HOME/.config/waybar/config.jsonc' '$TARGET_HOME/.config/waybar/style.css' '$TARGET_HOME/.config/mimeapps.list' '$TARGET_HOME/.config/xdg-desktop-portal/portals.conf'; do if [ -e \"\$file\" ] && [ ! -L \"\$file\" ]; then real=\$(readlink -f \"\$file\" 2>/dev/null || true); case \"\$real\" in '$ROOT_DIR'/*) ;; *) mv \"\$file\" \"\$file.pre-stow-\$stamp\" ;; esac; fi; done; cd '$ROOT_DIR/dotfiles' && stow -R -t '$TARGET_HOME' tmux sway waybar mako bin cargo oh-my-zsh-custom applications zsh codex btop chrome foot gh ghostty git inputrc xdg-desktop-portal; nvim_link='$TARGET_HOME/.config/nvim'; if [ -e \"\$nvim_link\" ] || [ -L \"\$nvim_link\" ]; then current=\$(readlink -f \"\$nvim_link\" || true); if [ \"\$current\" != \"\$nvim_target\" ]; then mv \"\$nvim_link\" \"\$nvim_link.pre-stow-\$stamp\"; ln -s \"\$nvim_target\" \"\$nvim_link\"; fi; else ln -s \"\$nvim_target\" \"\$nvim_link\"; fi"
}

enable_core_services() {
  if [ "$IS_CONTAINER" -eq 1 ]; then
    log "Container detected; skipping service enablement."
    return 0
  fi

  case "$PKG_FAMILY" in
    arch)
      run_root_logged "Enable NetworkManager" systemctl enable --now NetworkManager
      run_root_logged "Enable Bluetooth" systemctl enable --now bluetooth
      run_root_logged "Enable power-profiles-daemon" systemctl enable --now power-profiles-daemon
      ;;
    deb)
      run_root_logged "Enable NetworkManager" systemctl enable --now NetworkManager
      run_root_logged "Enable Bluetooth" systemctl enable --now bluetooth
      run_root_logged "Enable power-profiles-daemon" systemctl enable --now power-profiles-daemon
      ;;
  esac
}

configure_power_profile_autoswitch() {
  local rule_file rule_tmp

  rule_file="/etc/udev/rules.d/99-power-profile-ac.rules"
  rule_tmp="$(mktemp)"
  cat >"$rule_tmp" <<EOF
# Re-run these whenever AC status changes, so the active power profile and the
# suspend-then-hibernate delay follow the charger instead of only being set
# once at login.
ACTION=="change", SUBSYSTEM=="power_supply", KERNEL=="AC*", RUN+="${TARGET_HOME}/.local/bin/power-mode-auto"
ACTION=="change", SUBSYSTEM=="power_supply", KERNEL=="ADP*", RUN+="${TARGET_HOME}/.local/bin/power-mode-auto"
ACTION=="change", SUBSYSTEM=="power_supply", KERNEL=="AC*", RUN+="${TARGET_HOME}/.local/bin/hibernate-delay-auto"
ACTION=="change", SUBSYSTEM=="power_supply", KERNEL=="ADP*", RUN+="${TARGET_HOME}/.local/bin/hibernate-delay-auto"
EOF
  run_root_logged "Install power-profile AC udev rule" install -m 0644 "$rule_tmp" "$rule_file"
  rm -f "$rule_tmp"
  run_root_logged "Reload udev rules" udevadm control --reload-rules
  run_root_logged "Re-evaluate power supply state" udevadm trigger --subsystem-match=power_supply
}

configure_laptop_power() {
  [ "$IS_LAPTOP" -eq 1 ] || return 0

  run_root_logged "Enable NetworkManager" systemctl enable --now NetworkManager
  run_root_logged "Enable Bluetooth" systemctl enable --now bluetooth
  run_root_logged "Enable power-profiles-daemon" systemctl enable --now power-profiles-daemon
  run_target_shell_logged "Set a battery-friendly default profile" "$TARGET_HOME/.local/bin/power-mode-auto || true"
  configure_power_profile_autoswitch
}

ensure_swap_fstab_entry() {
  local swap_file="$1"
  local fstab_tmp

  fstab_tmp="$(mktemp)"
  awk -v swap_file="$swap_file" '
    $1 == swap_file && $3 == "swap" {
      if (!done) {
        print swap_file " none swap sw 0 0"
        done = 1
      }
      next
    }
    { print }
    END {
      if (!done) {
        print swap_file " none swap sw 0 0"
      }
    }
  ' /etc/fstab >"$fstab_tmp"
  run_root_logged "Register ${swap_file} in /etc/fstab" install -m 0644 "$fstab_tmp" /etc/fstab
  rm -f "$fstab_tmp"
}

ensure_hibernation_swap() {
  local swap_file filesystem available_bytes additional_bytes

  if [ "$SWAP_SIZE_BYTES" -ge "$MEM_TOTAL_BYTES" ]; then
    return 0
  fi

  if [ "$SWAP_TYPE" = "file" ]; then
    swap_file="$SWAP_NAME"
    additional_bytes=$((SWAP_REQUIRED_BYTES - SWAP_SIZE_BYTES))
  else
    swap_file="/swapfile"
    additional_bytes="$SWAP_REQUIRED_BYTES"
  fi

  if ! confirm_yes "Create or resize ${swap_file} to $(human_bytes "$SWAP_REQUIRED_BYTES") for hibernation?"; then
    return 1
  fi

  filesystem="$(findmnt -no FSTYPE -T "$(dirname "$swap_file")" | head -n1)"
  case "$filesystem" in
    ext2|ext3|ext4|xfs)
      ;;
    *)
      die "Automatic swap-file provisioning is not supported on ${filesystem:-this filesystem}. Create a $(human_bytes "$SWAP_REQUIRED_BYTES") swap partition or file, then rerun the step."
      ;;
  esac

  available_bytes="$(df -B1 --output=avail "$(dirname "$swap_file")" | tail -n1 | tr -d '[:space:]')"
  if [ "$available_bytes" -lt "$additional_bytes" ]; then
    die "Not enough free disk space for ${swap_file}: need $(human_bytes "$additional_bytes"), have $(human_bytes "$available_bytes")."
  fi

  if swapon --show=NAME --noheadings | awk '{$1=$1; print}' | grep -Fxq "$swap_file"; then
    run_root_logged "Disable undersized swap ${swap_file}" swapoff "$swap_file"
  fi
  run_root_logged "Allocate $(human_bytes "$SWAP_REQUIRED_BYTES") for ${swap_file}" fallocate -l "$SWAP_REQUIRED_BYTES" "$swap_file"
  run_root_logged "Secure ${swap_file}" chmod 0600 "$swap_file"
  run_root_logged "Format ${swap_file}" mkswap "$swap_file"
  run_root_logged "Enable ${swap_file}" swapon "$swap_file"
  ensure_swap_fstab_entry "$swap_file"

  detect_swap
  if [ "$SWAP_SIZE_BYTES" -lt "$MEM_TOTAL_BYTES" ]; then
    die "The largest active swap is still too small for hibernation."
  fi
}

resume_parameters_from_swap() {
  local resume_device resume_uuid resume_offset page_size

  [ -n "$SWAP_NAME" ] || return 1
  case "$SWAP_TYPE" in
    partition)
      resume_device="$SWAP_NAME"
      if [ "$EUID" -eq 0 ]; then
        resume_uuid="$(blkid -s UUID -o value "$resume_device" 2>/dev/null || true)"
      else
        resume_uuid="$(sudo blkid -s UUID -o value "$resume_device" 2>/dev/null || true)"
      fi
      ;;
    file)
      resume_device="$(findmnt -no SOURCE -T "$SWAP_NAME" | head -n1)"
      resume_uuid="$(findmnt -no UUID -T "$SWAP_NAME" | head -n1)"
      ;;
    *)
      return 1
      ;;
  esac

  [ -n "$resume_device" ] || return 1
  [ -n "$resume_uuid" ] || return 1

  if [ "$SWAP_TYPE" = "partition" ]; then
    printf 'resume=UUID=%s' "$resume_uuid"
    return 0
  fi

  page_size="$(getconf PAGESIZE)"
  if [ "$EUID" -eq 0 ]; then
    resume_offset="$(filefrag -b"$page_size" -v "$SWAP_NAME" 2>/dev/null | awk '$1 == "0:" { split($4, blocks, "."); print blocks[1]; exit }')"
  else
    resume_offset="$(sudo filefrag -b"$page_size" -v "$SWAP_NAME" 2>/dev/null | awk '$1 == "0:" { split($4, blocks, "."); print blocks[1]; exit }')"
  fi
  [ -n "$resume_offset" ] || return 1
  printf 'resume=UUID=%s resume_offset=%s' "$resume_uuid" "$resume_offset"
}

configure_hibernate_policy() {
  local policy_dir policy_file policy_tmp

  [ "$PKG_FAMILY" = "deb" ] || return 0

  policy_dir="/etc/polkit-1/rules.d"
  policy_file="${policy_dir}/10-enable-hibernate.rules"
  policy_tmp="$(mktemp)"
  cat >"$policy_tmp" <<'EOF'
// Ubuntu denies hibernation in com.ubuntu.desktop.rules. This earlier rule
// enables it only for an active, local administrator session.
polkit.addRule(function(action, subject) {
    var hibernateActions = [
        "org.freedesktop.upower.hibernate",
        "org.freedesktop.login1.hibernate",
        "org.freedesktop.login1.handle-hibernate-key",
        "org.freedesktop.login1.hibernate-multiple-sessions"
    ];

    if (hibernateActions.indexOf(action.id) >= 0 &&
        subject.active && subject.local && subject.isInGroup("sudo")) {
        return polkit.Result.YES;
    }
});
EOF
  run_root_logged "Create ${policy_dir}" mkdir -p "$policy_dir"
  run_root_logged "Install ${policy_file}" install -m 0644 "$policy_tmp" "$policy_file"
  rm -f "$policy_tmp"
}

configure_hibernate() {
  local resume_uuid resume_arg logind_tmp logind_dir logind_file

  [ "$IS_LAPTOP" -eq 1 ] || return 0
  if ! grep -qw disk /sys/power/state 2>/dev/null; then
    warn "The running kernel does not expose the 'disk' sleep state, so hibernation cannot be enabled yet."
    local sb_state
    sb_state="$(mokutil --sb-state 2>/dev/null || true)"
    if [ -n "$sb_state" ] && [ "${sb_state#*[Ee]nabled}" != "$sb_state" ]; then
      warn "Secure Boot is enabled. Ubuntu kernel lockdown disables hibernation; disable Secure Boot validation and reboot before retrying this step."
    fi
    return 1
  fi
  ensure_hibernation_swap

  resume_arg="$(resume_parameters_from_swap)"
  [ -n "$resume_arg" ] || die "Could not determine resume parameters for ${SWAP_NAME}."
  resume_uuid="${resume_arg#resume=UUID=}"
  resume_uuid="${resume_uuid%% *}"

  logind_dir="/etc/systemd/logind.conf.d"
  logind_file="${logind_dir}/99-lid-switch.conf"
  logind_tmp="$(mktemp)"
  cat >"$logind_tmp" <<'EOF'
[Login]
HandleLidSwitch=hibernate
HandleLidSwitchExternalPower=lock
HandleLidSwitchDocked=ignore
EOF
  run_root_logged "Create ${logind_dir}" mkdir -p "$logind_dir"
  run_root_logged "Install ${logind_file}" install -m 0644 "$logind_tmp" "$logind_file"
  rm -f "$logind_tmp"

  # suspend-then-hibernate reads its delay from sleep.conf, not logind.conf,
  # and the idle schedule wants a different delay on battery than on AC. That
  # file is therefore owned by hibernate-delay-auto, which the power-supply
  # udev rule re-runs whenever the charger moves.
  run_root_logged "Set the hibernate delay for the current power source" "${TARGET_HOME}/.local/bin/hibernate-delay-auto"

  # logind caches its config at startup, so without this the new lid policy
  # would not apply until the next reboot.
  run_root_logged "Reload systemd-logind" systemctl reload systemd-logind

  configure_hibernate_policy

  case "$PKG_FAMILY" in
    arch)
      if [ -f /etc/mkinitcpio.conf ]; then
        if ! grep -Eq '(^|[[:space:]])resume($|[[:space:]])' /etc/mkinitcpio.conf; then
          run_root_logged "Enable resume hook in mkinitcpio" sed -i -E 's/\bfilesystems\b/resume filesystems/' /etc/mkinitcpio.conf
        fi
        run_root_logged "Rebuild initramfs" mkinitcpio -P
      else
        warn "mkinitcpio was not found. Resume hook was not updated."
      fi
      ;;
    deb)
      local resume_tmp
      resume_tmp="$(mktemp)"
      printf 'RESUME=UUID=%s\n' "$resume_uuid" >"$resume_tmp"
      run_root_logged "Install /etc/initramfs-tools/conf.d/resume" install -m 0644 "$resume_tmp" /etc/initramfs-tools/conf.d/resume
      rm -f "$resume_tmp"
      run_root_logged "Rebuild initramfs" update-initramfs -u -k all
      ;;
  esac

  if [ -f /etc/default/grub ]; then
    ensure_grub_kernel_arg "$resume_arg"
    if command -v update-grub >/dev/null 2>&1; then
      run_root_logged "Regenerate GRUB config" update-grub
    else
      run_root_logged "Regenerate GRUB config" grub-mkconfig -o /boot/grub/grub.cfg
    fi
  elif [ -d /boot/loader/entries ]; then
    ensure_loader_entry_arg "$resume_arg"
  else
    warn "No supported bootloader config was found. Resume kernel arg was not persisted."
  fi

  HIBERNATE_REBOOT_REQUIRED=1
  log "Hibernation configuration updated. Reboot before testing hibernation or lid-close behavior."
}

maybe_laptop_tasks() {
  if [ "$IS_LAPTOP" -ne 1 ]; then
    log
    log "Laptop-specific tasks skipped because no battery-backed system was detected."
    return 0
  fi

  task laptop-power "Configure laptop power defaults" configure_laptop_power diagnose_services

  task hibernate "Configure hibernate on lid close" configure_hibernate diagnose_hibernate
}

post_summary() {
  log
  log "Bootstrap finished."
  log "- Logs: ${LOG_DIR}"
  log "- Re-login before testing Cargo's mold config or JAVA_HOME."
  log "- In Sway, nm-applet handles clickable Wi-Fi."
  if [ "$HIBERNATE_REBOOT_REQUIRED" -eq 1 ]; then
    log "- Reboot before testing hibernation or lid-close behavior."
  fi

  if [ "${#FAILED_TASKS[@]}" -gt 0 ]; then
    log
    log "${#FAILED_TASKS[@]} task(s) failed:"
    local failure
    for failure in "${FAILED_TASKS[@]}"; do
      log "  - ${failure}"
    done
    return 1
  fi
}

ensure_podman() {
  # podman runs rootless, so --test needs no privileges once it is present.
  if command -v podman >/dev/null 2>&1; then
    return 0
  fi

  # Only auto-install when we already hold privileges. Otherwise say what to
  # run, rather than dying on a sudo prompt that may have no terminal.
  if [ "$EUID" -ne 0 ] && ! sudo -n true 2>/dev/null; then
    die "podman is required by --test. Install it first: sudo apt install -y podman"
  fi

  log "podman is required by --test but was not found; installing it."

  case "$PKG_FAMILY" in
    arch)
      run_root_logged "Install podman" pacman -S --needed --noconfirm podman
      ;;
    deb)
      run_root_logged "Refresh apt metadata" apt-get update
      run_root_logged "Install podman" apt-get install -y podman
      ;;
    *)
      die "podman is required by --test and cannot be installed automatically here."
      ;;
  esac

  command -v podman >/dev/null 2>&1 || die "podman install did not produce a usable binary."
}

run_container_test() {
  local ctx status select_args sel

  ensure_podman

  ctx="$(mktemp -d)"
  status=0

  # Test against a copy so a regression can never touch the real repository.
  mkdir -p "$ctx/repo"
  tar -C "$ROOT_DIR" --exclude='./.bootstrap-logs' -cf - . | tar -C "$ctx/repo" -xf -

  # Pass any -s selection through; with none, the container runs every task.
  select_args=""
  for sel in ${SELECTED_TASKS[@]+"${SELECTED_TASKS[@]}"}; do
    select_args="${select_args} -s ${sel}"
  done

  # Mirror the profile inside the container, so --test --min tests the min set.
  if [ "$PROFILE" = "min" ]; then
    if [ "$EXTRAS_ALL" -eq 1 ]; then
      select_args="${select_args} -e"
    else
      select_args="${select_args} --min"
      for sel in ${SELECTED_EXTRAS[@]+"${SELECTED_EXTRAS[@]}"}; do
        select_args="${select_args} -e ${sel}"
      done
    fi
  fi

  cat >"$ctx/Containerfile" <<EOF
FROM ${TEST_IMAGE}
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates git stow sudo zsh && rm -rf /var/lib/apt/lists/*
# The container runs as root, so run_root_logged never shells out to sudo and
# run_target_shell_logged's "sudo -u root" needs no password. NOPASSWD is belt
# and braces so nothing can block waiting for a tty that does not exist.
RUN echo 'Defaults !requiretty' > /etc/sudoers.d/99-bootstrap-test && \
    echo 'root ALL=(ALL) NOPASSWD: ALL' >> /etc/sudoers.d/99-bootstrap-test && \
    chmod 0440 /etc/sudoers.d/99-bootstrap-test
WORKDIR /work
EOF

  cat >"$ctx/run-test.sh" <<EOF
set -Eeuo pipefail
cd /work
git config --global --add safe.directory /work

fail=0

# The copy carries whatever was uncommitted in the working tree, plus deletions
# for tracked files under .bootstrap-logs which the copy excludes. So the
# question is not "is the tree clean" but "did applying dotfiles change it".
baseline="\$(git status --porcelain | sort)"

# Full non-interactive run. --keep-going means one pass reports every broken
# task rather than stopping at the first failure.
./bootstrap.sh -y --keep-going${select_args} || fail=1

# Then the regression that matters for stow: applying a second time, once the
# first pass has made stow fold directories, must leave the repo untouched.
./bootstrap.sh -y --keep-going -s dotfiles || fail=1

after="\$(git status --porcelain | sort)"
if [ "\$baseline" != "\$after" ]; then
  echo "FAIL: applying dotfiles changed the repository state:" >&2
  diff <(printf '%s\\n' "\$baseline") <(printf '%s\\n' "\$after") >&2 || true
  fail=1
fi

stray="\$(find /work -name '*.pre-stow-*' -print)"
if [ -n "\$stray" ]; then
  echo "FAIL: stray .pre-stow-* files were left inside the repository:" >&2
  printf '%s\\n' "\$stray" >&2
  fail=1
fi

for f in "\$HOME/.zshrc" "\$HOME/.tmux.conf" "\$HOME/.config/waybar/config.jsonc"; do
  if [ ! -e "\$f" ]; then
    echo "FAIL: expected stow target missing: \$f" >&2
    fail=1
  fi
done

if [ "\$fail" -ne 0 ]; then
  echo "TEST FAILED - see the per-task logs above and in .bootstrap-logs/" >&2
  exit 1
fi
echo "PASS: full bootstrap ran, dotfiles reapplied cleanly, repository clean"
EOF

  log "Test image: ${TEST_IMAGE}"
  run_logged "Build test image" podman build -t dotfiles-bootstrap-test -f "$ctx/Containerfile" "$ctx" || status=$?

  if [ "$status" -eq 0 ]; then
    run_logged "Run bootstrap test in container" podman run --rm \
      -v "$ctx/repo:/work:Z" \
      -v "$ctx/run-test.sh:/run-test.sh:ro,Z" \
      dotfiles-bootstrap-test bash /run-test.sh || status=$?
  fi

  # Keep the container's own per-task logs, which hold the actual failures.
  if [ -d "$ctx/repo/.bootstrap-logs" ]; then
    mkdir -p "${LOG_DIR}/container"
    cp -a "$ctx/repo/.bootstrap-logs/." "${LOG_DIR}/container/" 2>/dev/null || true
    log "Container task logs copied to ${LOG_DIR}/container"
  fi

  rm -rf "$ctx"

  if [ "$status" -ne 0 ]; then
    die "Container test failed (exit ${status}). Logs: ${LOG_DIR}"
  fi

  log
  log "Container test passed."
}

usage() {
  cat <<EOF
Usage: $0 [options]

Options:
  -y, --yes            Answer yes to every prompt. A failing step aborts
                       instead of offering retry, so runs cannot hang.
  -f, --force          Re-run tasks even when already detected as installed.
  -s, --select NAME    Run only the named task. Repeatable, and accepts a
                       comma-separated list. See --list for valid names.
      --list           Print the task names for -s and exit.
      --test           Run the full bootstrap inside a podman container and
                       report every failure, installing podman if missing.
                       Honours -s; with none, every task runs.
      --lts            Use the current Ubuntu LTS for --test instead of the
                       default latest non-LTS release.
      --image REF      Use an explicit container image for --test.
      --keep-going     Record failing tasks and continue, then list them all
                       at the end and exit non-zero. Implied inside --test.
      --min            Install only the minimum Neovim setup: the min package
                       set, Nerd Font symbols, zsh tooling, Rust, mold, tree-sitter, Neovim,
                       Chrome, services and dotfiles.
  -e, --extras [LIST]  Install the min set plus extras. Bare -e enables every
                       extra; -e codex,java enables only those. See --list.
      --hibernate-only Configure hibernate-on-lid-close and nothing else.
  -h, --help           Show this help and exit.

Examples:
  $0 -y                        Full non-interactive run
  $0 -s tree-sitter,esp32      Only those two tasks
  $0 -f -s neovim              Force a Neovim rebuild
  $0 --test                    Full run in a container, reporting all failures
  $0 --test --lts              Same, against the current Ubuntu LTS
  $0 --test -s tree-sitter     Test one task in a container
  $0 --min                     Minimum Neovim setup only
  $0 -e                        Min plus every extra (same as no flags)
  $0 -e codex,esp32            Min plus just those two extras
  $0 --test --min              Container-test the min profile
EOF
}

main() {
  local mode="all"
  local run_test=0
  local item sel found

  while [ "$#" -gt 0 ]; do
    case "$1" in
      all) ;;
      -y|--yes) ASSUME_YES=1 ;;
      -f|--force) FORCE_REBUILD=1 ;;
      -s|--select)
        [ "$#" -ge 2 ] || die "$1 requires a task name (see --list)"
        while IFS= read -r item || [ -n "$item" ]; do
          [ -n "$item" ] && SELECTED_TASKS+=("$item")
          item=""
        done < <(printf '%s' "$2" | tr ',' '\n')
        shift
        ;;
      --list) LIST_ONLY=1 ;;
      --test) run_test=1 ;;
      --keep-going) KEEP_GOING=1 ;;
      --min) PROFILE="min" ;;
      -e|--extras)
        # Extras imply the min base. A bare -e means "all extras"; -e with a
        # value selects specific ones. The next argument is only treated as a
        # value when it does not itself look like a flag.
        PROFILE="min"
        if [ "$#" -ge 2 ] && [ "${2#-}" = "$2" ]; then
          while IFS= read -r item || [ -n "$item" ]; do
            [ -n "$item" ] && SELECTED_EXTRAS+=("$item")
            item=""
          done < <(printf '%s' "$2" | tr ',' '\n')
          shift
        else
          EXTRAS_ALL=1
        fi
        ;;
      --lts) TEST_IMAGE="ubuntu:lts" ;;
      --image)
        [ "$#" -ge 2 ] || die "--image requires a container image reference"
        TEST_IMAGE="$2"
        shift
        ;;
      --hibernate-only) mode="--hibernate-only" ;;
      -h|--help) usage; return 0 ;;
      *) usage >&2; die "Unknown option: $1" ;;
    esac
    shift
  done

  require_linux
  detect_container
  detect_distro
  detect_laptop

  if [ "$run_test" -eq 1 ]; then
    run_container_test
    return 0
  fi

  detect_swap

  if [ "$LIST_ONLY" -eq 1 ]; then
    printf 'Available tasks (-s NAME selects any; -e NAME selects extras):\n\n'
  else
    print_summary
  fi

  if [ "$mode" = "--hibernate-only" ]; then
    [ "$IS_LAPTOP" -eq 1 ] || die "Hibernation setup is only offered on a detected laptop."
    task hibernate "Configure hibernate on lid close" configure_hibernate diagnose_hibernate
    post_summary
    return
  fi

  case "$PKG_FAMILY" in
    arch)
      task pkg-refresh "Refresh Arch packages" refresh_arch diagnose_packages
      task packages "Install common Arch packages" install_common_arch diagnose_packages
      task packages-extra "Install extra Arch packages" install_extra_arch diagnose_packages
      ;;
    deb)
      task pkg-refresh "Refresh apt metadata" refresh_deb diagnose_packages
      task packages "Install common Debian/Ubuntu packages" install_common_deb diagnose_packages
      task packages-extra "Install extra Debian/Ubuntu packages" install_extra_deb diagnose_packages
      ;;
  esac

  task fonts "Install Nerd Font symbols for Neovim" install_nerd_font_symbols diagnose_fonts
  task shell-tooling "Install zsh, Oh My Zsh, pnpm, and pyenv" install_shell_tooling diagnose_shell_tooling
  task codex "Install Codex CLI" install_codex_cli diagnose_codex_cli
  task java "Install OpenJDK 25" install_java diagnose_java
  task neovim "Build and install Neovim from source" install_neovim_from_source diagnose_neovim
  task mold "Install mold" install_mold diagnose_mold
  task rust "Install Rust toolchain" install_rust diagnose_rust
  task tree-sitter "Install tree-sitter CLI" install_tree_sitter_cli diagnose_tree_sitter_cli
  task esp32 "Install ESP32-S3 tooling" install_esp32_tooling diagnose_esp32_tooling
  task slippi "Build and install Slippi Launcher from source" install_slippi_from_source diagnose_slippi
  task chrome "Install Google Chrome" install_chrome diagnose_chrome
  task discord "Install Discord" install_discord diagnose_discord
  task calibre "Install calibre" install_calibre diagnose_calibre
  task services "Enable core services" enable_core_services diagnose_services
  task dotfiles "Apply dotfiles with Stow" apply_dotfiles diagnose_dotfiles
  maybe_laptop_tasks

  if [ "$LIST_ONLY" -eq 1 ]; then
    return 0
  fi

  # Surface -s names that never matched, rather than silently doing nothing.
  for sel in ${SELECTED_TASKS[@]+"${SELECTED_TASKS[@]}"}; do
    found=0
    for item in ${SELECTED_MATCHED[@]+"${SELECTED_MATCHED[@]}"}; do
      [ "$item" = "$sel" ] && found=1 && break
    done
    if [ "$found" -eq 0 ]; then
      warn "No task named '${sel}' ran. Known tasks: ${KNOWN_TASKS[*]}"
    fi
  done

  post_summary
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
