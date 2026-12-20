#!/usr/bin/env bash
#
# raspberrypi_init.sh — bootstrap for a Raspberry Pi 4/5 on 64-bit Raspberry Pi
# OS / Debian (bookworm or newer). Port of ubuntu_server_init.sh.
#
# What differs from the Ubuntu Server version:
#   - no Homebrew: tools Debian does not package are installed as the official
#     arm64 release binaries from GitHub, so nothing is compiled on the SD card;
#   - Docker comes from Docker's own Debian repository, because Debian's
#     docker.io has no compose v2 / buildx packages on bookworm;
#   - the shared .zshrc is adapted after download (see section 3).
#
# Usage: bash raspberrypi_init.sh
# Safe to re-run: that also updates the GitHub binaries.

set -uo pipefail   # not -e: a single failing tool must not abort the bootstrap

if [ "$(dpkg --print-architecture 2>/dev/null)" != arm64 ]; then
  echo "This script needs a 64-bit (arm64) Raspberry Pi OS / Debian." >&2
  exit 1
fi
grep -qa 'Raspberry Pi' /proc/device-tree/model 2>/dev/null ||
  echo "Note: this does not look like a Raspberry Pi, continuing anyway." >&2

# ─────────────────────────────── helpers ───────────────────────────────

FAILURES=()
log()  { printf '\n\033[1;34m==>\033[0m \033[1m%s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[skip]\033[0m %s\n' "$*" >&2; FAILURES+=("$*"); }

has_candidate() {
  local c; c=$(LC_ALL=C apt-cache policy "$1" 2>/dev/null | awk '/Candidate:/{print $2}')
  [ -n "$c" ] && [ "$c" != "(none)" ]
}

# apt-get refuses the whole list if one name is unknown, and the package set
# differs between Debian releases — so drop unknown names first, and say so.
apt_install() {
  local p known=()
  for p in "$@"; do
    if has_candidate "$p"; then known+=("$p"); else warn "apt: no package '$p' on this release"; fi
  done
  [ ${#known[@]} -eq 0 ] && return
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "${known[@]}" || warn "apt: ${known[*]}"
}

# gh_fetch <owner/repo> <asset-regex> <outdir> — download the matching asset of
# the latest release and check it against the sha256 GitHub publishes for it.
# Prints the release tag and the file path, separated by a space.
gh_fetch() {
  local repo=$1 regex=$2 out=$3 info tag url digest file
  info=$(curl -fsSL --retry 3 --retry-all-errors "https://api.github.com/repos/$repo/releases/latest" | python3 -c '
import json, re, sys
d = json.load(sys.stdin)
for a in d["assets"]:
    if re.fullmatch(sys.argv[1], a["name"]):
        print(d["tag_name"], a["browser_download_url"], a.get("digest") or "-")
        break
else:
    sys.exit(1)' "$regex" 2>/dev/null) || return 1
  read -r tag url digest <<<"$info"
  file="$out/${url##*/}"
  curl -fsSL --retry 3 --retry-all-errors -o "$file" "$url" || return 1
  if [ "$digest" != - ]; then
    echo "${digest#sha256:}  $file" | sha256sum -c --quiet - >&2 || return 1
  fi
  echo "$tag $file"
}

# gh_bin <owner/repo> <asset-regex> <binary…> — install release binaries into
# ~/.local/bin.
gh_bin() {
  local repo=$1 regex=$2; shift 2
  local tmp got tag file b src
  tmp=$(mktemp -d)
  if got=$(gh_fetch "$repo" "$regex" "$tmp"); then
    read -r tag file <<<"$got"
    mkdir "$tmp/x"
    case "$file" in
      *.zip) unzip -q "$file" -d "$tmp/x" ;;
      *)     tar -xf "$file" -C "$tmp/x" ;;
    esac
    for b in "$@"; do
      src=$(find "$tmp/x" -type f -name "$b" | head -1)
      # `install` replaces the file instead of writing into it, so updating a
      # binary that is currently running is fine.
      if [ -n "$src" ] && install -Dm755 "$src" "$HOME/.local/bin/$b"; then
        printf '    %s %s\n' "$b" "$tag"
      else
        warn "github: $b not found in $repo $tag"
      fi
    done
  else
    warn "github: $repo download failed"
  fi
  rm -rf "$tmp"
}

# run_installer [--no-tty] <url> [args…] — fetch a remote install script, then execute it.
# Never `curl … | bash`: a pipeline reports the exit status of its LAST command,
# so a failed download turns into bash reading empty input and "succeeding",
# and the piped script itself occupies bash's stdin.
run_installer() {
  local runner=(bash)
  [ "${1:-}" = "--root" ]   && { runner=(sudo bash); shift; }
  [ "${1:-}" = "--no-tty" ] && { runner=(setsid -w bash); shift; }
  local url=$1; shift
  local tmp; tmp=$(mktemp)
  if curl -fsSL -o "$tmp" "$url"; then
    "${runner[@]}" "$tmp" "$@" </dev/null || warn "$url: installer failed"
  else
    warn "$url: download failed"
  fi
  rm -f "$tmp"
}

# Ask for sudo once, then keep the timestamp warm for the whole run. The loop
# must not be `while sudo -n true`: one transient failure would end it for good,
# and `sudo -n` cannot revive a timestamp that has already been dropped.
# `sudo -n true` first: Raspberry Pi OS gives the user passwordless sudo, but
# `sudo -v` still prompts there, because the generic group rule wants a password.
sudo -n true 2>/dev/null || sudo -v || { echo "This script needs sudo."; exit 1; }
while true; do sudo -n true 2>/dev/null; sleep 50; kill -0 "$$" 2>/dev/null || exit; done &
trap 'kill %1 2>/dev/null' EXIT

# ══════════════════════════ WHAT GETS INSTALLED ══════════════════════════
#
# This block is the only part you need to edit. Add a name to the right list
# and re-run the script — everything below reads these lists and nothing else.
#
#   APT_*        packages from Debian / Raspberry Pi OS
#   GITHUB_BINS  "owner/repo|asset regex|binary…"   latest arm64 release
#   APT_OR_GITHUB  same, prefixed by the apt package to prefer when it exists
#
# Where does a new tool belong? `apt-cache policy <name>` answers it: if apt
# has a candidate, put it in APT_CLI.

APT_BASE=(git gh wget curl unzip ca-certificates gnupg ruby zsh build-essential
          fontconfig net-tools openssh-server python3 python3-pip python3-full
          pipx rpi-eeprom)

APT_CLI=(btop tmux rclone ranger sxiv chafa cmatrix ncdu timewarrior
         lsd bat ripgrep fd-find fzf zoxide jq 7zip gdu
         poppler-utils ffmpegthumbnailer mediainfo highlight atool w3m caca-utils)

APT_DOCKER=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin
            docker-compose-plugin)

APT_NVIM=(clang clangd python3-pynvim python3-ply)

# In Debian 13 but not in 12.
APT_OR_GITHUB=(
  'lazygit|jesseduffield/lazygit|lazygit_.*_linux_arm64\.tar\.gz|lazygit'
  'du-dust|bootandy/dust|dust-.*-aarch64-unknown-linux-musl\.tar\.gz|dust'
)

# Statically linked (musl) builds where offered: they do not depend on the
# glibc of the Debian release. neovim is handled separately in section 4.
GITHUB_BINS=(
  'atuinsh/atuin|atuin-aarch64-unknown-linux-musl\.tar\.gz|atuin'
  'zellij-org/zellij|zellij-aarch64-unknown-linux-musl\.tar\.gz|zellij'
  'jesseduffield/lazydocker|lazydocker_.*_Linux_arm64\.tar\.gz|lazydocker'
  'sxyazi/yazi|yazi-aarch64-unknown-linux-musl\.zip|yazi ya'
  'ClementTsang/bottom|bottom_aarch64-unknown-linux-musl\.tar\.gz|btm'
)

# ─────────────────────────── 1. apt packages ────────────────────────────

# full-upgrade, not upgrade: it is what Raspberry Pi documents, since kernel
# and firmware updates can add or replace packages.
log "Updating the system"
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -y || warn "apt full-upgrade"
sudo apt-get autoremove -y

log "Installing apt packages"
# CasaOS puts its own rclone in /usr/bin and runs a service from it; the Debian
# package would silently overwrite that with an older one.
if [ -e /usr/bin/rclone ] && ! dpkg -S /usr/bin/rclone >/dev/null 2>&1; then
  for i in "${!APT_CLI[@]}"; do
    [ "${APT_CLI[$i]}" = rclone ] && unset "APT_CLI[$i]"
  done
fi
apt_install "${APT_BASE[@]}" "${APT_CLI[@]}" "${APT_NVIM[@]}"

# NodeSource's nodejs already contains npm and conflicts with Debian's npm
# package, so only install the Debian pair when there is no npm yet.
command -v npm >/dev/null || apt_install nodejs npm

# Debian ships these two under prefixed binary names; every other tool
# (yazi, fzf, nvim…) expects to find the plain names on PATH.
[ -x /usr/bin/fdfind ] && sudo ln -sfn /usr/bin/fdfind /usr/local/bin/fd
[ -x /usr/bin/batcat ] && sudo ln -sfn /usr/bin/batcat /usr/local/bin/bat

sudo systemctl enable --now ssh || warn "could not enable the ssh service"
[ -d "$HOME/.config/ranger" ] || ranger --copy-config=all

# Reported, not applied: flashing the bootloader is left to a deliberate
# `sudo rpi-eeprom-update -a` followed by a reboot.
command -v rpi-eeprom-update >/dev/null && sudo rpi-eeprom-update | grep '^BOOTLOADER'

# ────────────────────────────── 2. Docker ───────────────────────────────

# 64-bit Raspberry Pi OS uses Docker's plain Debian repository. Skipped when a
# Docker with compose v2 is already there, whichever repository it came from.
log "Docker"
if ! docker compose version >/dev/null 2>&1; then
  if dpkg -s docker.io >/dev/null 2>&1; then
    warn "docker.io is installed without compose v2 — remove it and re-run to get docker-ce"
  else
    sudo install -m 0755 -d /etc/apt/keyrings
    if sudo curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc; then
      sudo chmod a+r /etc/apt/keyrings/docker.asc
      CODENAME=$(. /etc/os-release && echo "$VERSION_CODENAME")
      echo "deb [arch=arm64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $CODENAME stable" |
        sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
      sudo apt-get update
      apt_install "${APT_DOCKER[@]}"
    else
      warn "docker: could not fetch the repository key"
    fi
  fi
fi
sudo systemctl enable --now docker || warn "could not enable the docker service"
sudo groupadd --force docker
sudo usermod -aG docker "$USER"
# No `newgrp docker` here: it spawns a subshell and would stall the script.
# The new group applies at the next login.

# ──────────────────────────────── 3. zsh ────────────────────────────────

log "Making zsh the login shell"
ZSH_PATH=/usr/bin/zsh
if [ ! -x "$ZSH_PATH" ]; then
  warn "$ZSH_PATH missing — login shell left unchanged"
else
  # chsh refuses any shell missing from /etc/shells — the old script checked
  # for this but never added the entry, which is why the switch never took.
  grep -qxF "$ZSH_PATH" /etc/shells || echo "$ZSH_PATH" | sudo tee -a /etc/shells >/dev/null
  if [ "$(getent passwd "$USER" | cut -d: -f7)" != "$ZSH_PATH" ]; then
    # `sudo chsh -s … "$USER"` works unattended; bare chsh would prompt for a password.
    sudo chsh -s "$ZSH_PATH" "$USER" || warn "chsh failed: sudo chsh -s $ZSH_PATH $USER"
  fi
fi

# oh-my-posh, claude, claudetui and the GitHub binaries all install into ~/.local/bin. Debian adds
# that to PATH from ~/.profile, which zsh never reads — so put it in ~/.zprofile,
# which zsh does read at login and which the .zshrc download below leaves alone.
PATH_LINE='export PATH="$HOME/.local/bin:$PATH"'
# A framework such as prezto symlinks this file into its own repository; make it
# a real file so the line below does not end up in there.
if [ -L "$HOME/.zprofile" ]; then
  cp --remove-destination "$(readlink -f "$HOME/.zprofile")" "$HOME/.zprofile"
fi
touch "$HOME/.zprofile"
grep -qxF "$PATH_LINE" "$HOME/.zprofile" || printf '%s\n' "$PATH_LINE" >> "$HOME/.zprofile"
export PATH="$HOME/.local/bin:$PATH"

log "Oh My Posh"
# Its installer refuses to create the target directory: "Directory … does not
# exist, set a different directory and try again."
mkdir -p "$HOME/.local/bin"
command -v oh-my-posh >/dev/null ||
  run_installer https://ohmyposh.dev/install.sh -d "$HOME/.local/bin"
mkdir -p "$HOME/.config/oh-my-posh/themes"
curl -fsSL -o "$HOME/.config/oh-my-posh/themes/powerlevel10k_rainbow.omp.json" \
  https://raw.githubusercontent.com/Aiacos/terminal_config/refs/heads/master/powerlevel10k_rainbow_lucifer.omp.json ||
  warn "oh-my-posh theme download failed"

# The shared .zshrc is the single source of truth and overwrites whatever is
# here. It has to land BEFORE Zap runs (end of section 4), whose
# installer sources it.
#
# It is adapted for this machine after the download:
#   - it runs /home/linuxbrew/…/brew unconditionally, but Homebrew may not be there;
#   - on Debian it aliases nvim and rclone to /snap/bin, which would hide the
#     versions installed here, so those aliases only apply if the snap exists
#     and the tool is not available otherwise.
#     (Written with || so that the file still ends with status 0: Zap checks it.)
# Written to a temp file first, so a failed download keeps the current one. An
# existing different .zshrc is backed up, and a symlink (prezto links it into
# its own repository) is replaced rather than written through.
log "Fetching the shared .zshrc"
ZSHRC_NEW=$(mktemp)
if curl -fsSL -o "$ZSHRC_NEW" \
  https://raw.githubusercontent.com/Aiacos/terminal_config/refs/heads/master/.zshrc; then
  sed -i -E \
    -e 's#^eval "\$\((/home/linuxbrew/[^ ]*/brew) shellenv\)"#[ -x \1 ] \&\& &#' \
    -e 's#^([[:space:]]*)(alias (nvim|rclone)="(/snap/bin/[a-z]+)")#\1[ ! -x \4 ] || command -v \3 >/dev/null || \2#' \
    "$ZSHRC_NEW"
  if [ -e "$HOME/.zshrc" ] && ! cmp -s "$ZSHRC_NEW" "$HOME/.zshrc"; then
    cp -L "$HOME/.zshrc" "$HOME/.zshrc_backup_$(date +%Y-%m-%d_%H-%M-%S)"
  fi
  rm -f "$HOME/.zshrc"
  install -m 644 "$ZSHRC_NEW" "$HOME/.zshrc"
else
  warn ".zshrc download failed"
fi
rm -f "$ZSHRC_NEW"

# ─────────────────────── 4. GitHub release binaries ───────────────────────

log "Installing arm64 binaries from GitHub"
for entry in "${APT_OR_GITHUB[@]}"; do
  IFS='|' read -r pkg repo regex bins <<<"$entry"
  if has_candidate "$pkg"; then
    apt_install "$pkg"
  else
    # shellcheck disable=SC2086  # $bins is a space-separated list
    gh_bin "$repo" "$regex" $bins
  fi
done
for entry in "${GITHUB_BINS[@]}"; do
  IFS='|' read -r repo regex bins <<<"$entry"
  # shellcheck disable=SC2086
  gh_bin "$repo" "$regex" $bins
done

# fastfetch from its .deb: the presets (the zellij layout uses paleofetch.jsonc)
# live in /usr/share and would be missing with the bare binary.
if has_candidate fastfetch && [ "$(apt-cache madison fastfetch | wc -l)" -gt 0 ]; then
  apt_install fastfetch
else
  TMP=$(mktemp -d); chmod 755 "$TMP"
  if GOT=$(gh_fetch fastfetch-cli/fastfetch 'fastfetch-linux-aarch64\.deb' "$TMP"); then
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y "${GOT#* }" || warn "fastfetch .deb"
  else
    warn "github: fastfetch download failed"
  fi
  rm -rf "$TMP"
fi

# Debian's neovim is too old for AstroNvim. The release is a whole tree (binary
# plus runtime files), so it gets its own directory and a symlink.
TMP=$(mktemp -d)
if GOT=$(gh_fetch neovim/neovim 'nvim-linux-arm64\.tar\.gz' "$TMP") &&
   tar -xzf "${GOT#* }" -C "$TMP"; then
  mkdir -p "$HOME/.local/opt"
  rm -rf "$HOME/.local/opt/nvim"
  mv "$TMP/nvim-linux-arm64" "$HOME/.local/opt/nvim"
  ln -sfn "$HOME/.local/opt/nvim/bin/nvim" "$HOME/.local/bin/nvim"
  printf '    nvim %s\n' "${GOT%% *}"
else
  warn "github: neovim download failed"
fi
rm -rf "$TMP"

# The parser compiler nvim-treesitter needs (0.26.1 or later). Those release
# binaries need glibc 2.39, i.e. Debian 13; on Debian 12 the only way is to
# build it, which is done only if rustup is already there. Without it neovim
# still works, with the parsers it bundles.
if has_candidate tree-sitter-cli; then
  apt_install tree-sitter-cli
elif dpkg --compare-versions "$(getconf GNU_LIBC_VERSION | awk '{print $2}')" ge 2.39; then
  gh_bin tree-sitter/tree-sitter 'tree-sitter-cli-linux-arm64\.zip' tree-sitter
elif [ -x "$HOME/.cargo/bin/rustup" ]; then
  log "Building tree-sitter with cargo (takes a while)"
  "$HOME/.cargo/bin/rustup" update stable
  "$HOME/.cargo/bin/cargo" install --locked tree-sitter-cli || warn "cargo: tree-sitter-cli"
else
  warn "tree-sitter CLI: needs glibc 2.39 (Debian 13) or rustup to build it"
fi

# Zap belongs to the zsh setup but has to wait until here: its installer sources
# the new .zshrc, which runs `atuin init` and fails while atuin is missing.
log "Zap (zsh plugin manager)"
# --keep leaves the .zshrc just downloaded alone; without it Zap renames it and
# writes its own template in its place.
[ -f "${XDG_DATA_HOME:-$HOME/.local/share}/zap/zap.zsh" ] ||
  zsh <(curl -s https://raw.githubusercontent.com/zap-zsh/zap/master/install.zsh) \
      --branch release-v1 --keep || warn "zap install failed"

# One-time import of the pre-existing shell history.
command -v atuin >/dev/null && atuin import auto >/dev/null 2>&1

# ────────────────────────────── 5. AI CLIs ──────────────────────────────

log "Claude Code"
command -v claude >/dev/null || run_installer https://claude.ai/install.sh

log "claude-tui"
# Two quirks of its installer:
#  - it aborts unless ~/.claude already exists, and Claude Code only creates
#    that directory the first time it actually runs;
#  - it asks for a statusline mode with `read -rn1 mode_choice < /dev/tty`,
#    reading straight from the controlling terminal, so redirecting stdin has
#    no effect at all and it blocks forever when nobody is there to type.
# --no-tty runs it under setsid, in a new session with no controlling terminal:
# the read fails, the installer falls back to mode_choice="" and its own
# `case "${mode_choice}" in 1|"")` maps that to "full" — option 1, which is the
# mode we want. Verified below rather than assumed.
mkdir -p "$HOME/.claude"
if ! command -v claudetui >/dev/null; then
  # Debian 12 has Python 3.11, and the installer refuses anything below 3.13.
  if python3 -c 'import sys; sys.exit(sys.version_info < (3, 13))'; then
    run_installer --no-tty https://raw.githubusercontent.com/slima4/claude-tui/main/install.sh
  else
    warn "claude-tui: needs Python 3.13+, this release has $(python3 -V | cut -d' ' -f2)"
  fi
fi

# "full" writes `claudetui statusline`; "compact" would append --compact.
CLAUDE_SETTINGS="$HOME/.claude/settings.json"
if [ -f "$CLAUDE_SETTINGS" ] && grep -q '"claudetui statusline"' "$CLAUDE_SETTINGS"; then
  printf '    statusline mode: full\n'
elif [ -f "$CLAUDE_SETTINGS" ] && grep -q 'claudetui statusline' "$CLAUDE_SETTINGS"; then
  warn "claude-tui statusline is not in full mode — run: claudetui setup"
fi

# ──────────────────────── 6. zellij base layout ─────────────────────────

# This used to live after `exec zsh`, which replaces the shell process, so it
# never ran at all. It also used `tee -a`, which appended a second copy of the
# layout on every re-run; `cat >` rewrites it instead.
log "Zellij base layout"
ZELLIJ_LAYOUT="$HOME/.zellij_base_layout.kdl"
cat > "$ZELLIJ_LAYOUT" <<'KDL'
layout {
    default_tab_template {
        pane size=1 borderless=true {
            plugin location="zellij:tab-bar"
        }
        children
        pane size=2 borderless=true {
            plugin location="zellij:status-bar"
        }
    }
    tab name="Work" split_direction="Vertical" {
        pane split_direction="Vertical" {
            pane name="Btop" command="btop"
            pane split_direction="Horizontal" {
                pane name="System" command="fastfetch" {
                    args "--config" "paleofetch.jsonc"
                }
                pane focus=true name="Shell"
            }
        }
    }
}

session_name "Base"
attach_to_session true
pane_frames true
pane_frame_style "full"
KDL

# zellij only auto-discovers layouts inside its own layouts/ directory, so point
# default_layout at this one by absolute path — that makes a bare `zellij` open
# it. Nothing already in config.kdl is touched.
ZELLIJ_CONFIG="$HOME/.config/zellij/config.kdl"
mkdir -p "$(dirname "$ZELLIJ_CONFIG")"
touch "$ZELLIJ_CONFIG"
grep -qE '^[[:space:]]*default_layout' "$ZELLIJ_CONFIG" ||
  echo "default_layout \"$ZELLIJ_LAYOUT\"" >> "$ZELLIJ_CONFIG"

# ───────────────────────────── 7. AstroNvim ─────────────────────────────

log "AstroNvim"
if [ ! -d "$HOME/.config/nvim" ]; then
  git clone --depth 1 https://github.com/AstroNvim/template "$HOME/.config/nvim" &&
    rm -rf "$HOME/.config/nvim/.git"
fi
curl -fsSL -o "$HOME/.config/nvim/lua/community.lua" \
  https://raw.githubusercontent.com/Aiacos/AstroNvim_Config/refs/heads/master/community.lua ||
  warn "community.lua download failed"
nvim --headless "+Lazy! sync" +qa 2>/dev/null
for tool in ruff pylint pyment mypy; do
  nvim --headless "+MasonInstall $tool" +qa 2>/dev/null || warn "mason: $tool"
done

# ──────────────────────── 8. Nerd Fonts (opt-in) ────────────────────────

# Pointless on a headless box: the fonts have to live on the machine running
# the terminal emulator. Re-run with INSTALL_FONTS=1 if this host has a display.
if [ "${INSTALL_FONTS:-0}" = 1 ]; then
  log "Nerd Fonts"
  run_installer https://raw.githubusercontent.com/getnf/getnf/main/install.sh
  oh-my-posh font install meslo
fi

# ─────────────────────────────── summary ────────────────────────────────

log "Done"
if [ ${#FAILURES[@]} -gt 0 ]; then
  printf '\033[1;33mSteps that did not complete:\033[0m\n'
  printf '  - %s\n' "${FAILURES[@]}"
fi
cat <<'NEXT'

Log out and back in to pick up the zsh login shell and the docker group, then:
  echo $SHELL                    # /usr/bin/zsh
  docker run --rm hello-world    # no sudo needed
  zellij                         # opens ~/.zellij_base_layout.kdl
  claudetui setup                # only to change the statusline mode

NEXT
