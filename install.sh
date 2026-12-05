#!/usr/bin/env bash
# ──────────────────────────────────────────────────────────────────────────
# One-shot installer for this Zed-like Neovim configuration.
#
# Installs the latest Neovim (≥ 0.11, required by the vim.lsp.config API) and
# every toolchain Mason relies on to build the language servers / formatters
# this config auto-installs on first launch:
#
#   go              → gopls, gofumpt, goimports        (go install)
#   node + npm      → html-lsp, css-lsp, emmet, prettier (npm)
#   python3 + pip   → clang-format                      (PyPI)
#   rustup + clippy → rust-analyzer runtime             (rustaceanvim)
#   (prebuilt)      → clangd, rust-analyzer, stylua      (Mason downloads)
#
# C/C++ toolchain:  gcc + g++ (or clang/clang++), cmake, clang-tidy, gdb/lldb
#   — so clangd (--clang-tidy) and native builds (treesitter, fzf-native) work.
#
# Plus the core tools lazy.nvim / treesitter / telescope need:
#   git · make · a C compiler · ripgrep · fd · curl · unzip
#
#   macOS → Homebrew.   Linux → apt / dnf / pacman (auto-detected).
#
# Usage:
#   ./install.sh                 # install everything above
#   ./install.sh --with-flutter  # also install the Flutter/Dart SDK
#   ./install.sh --no-bootstrap  # skip the headless plugin/LSP sync
#   ./install.sh --link          # also symlink this repo to ~/.config/nvim
#   ./install.sh --help
# ──────────────────────────────────────────────────────────────────────────
set -euo pipefail

# ── Pretty output ──────────────────────────────────────────────────────────
info()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
step()  { printf '\033[1;35m  ·\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()   { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# ── Options ────────────────────────────────────────────────────────────────
WITH_FLUTTER=0
BOOTSTRAP=1
LINK_CONFIG=0
for arg in "$@"; do
  case "$arg" in
    --with-flutter) WITH_FLUTTER=1 ;;
    --no-bootstrap) BOOTSTRAP=0 ;;
    --link)         LINK_CONFIG=1 ;;
    -h|--help)
      sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) die "Unknown option: $arg (see --help)" ;;
  esac
done

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OS="$(uname -s)"
have() { command -v "$1" >/dev/null 2>&1; }

# ════════════════════════════════════════════════════════════════════════════
# macOS  (Homebrew)
# ════════════════════════════════════════════════════════════════════════════
install_macos() {
  if ! have brew; then
    info "Installing Homebrew…"
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    # Make brew available in this shell (Apple Silicon vs Intel prefixes).
    [ -x /opt/homebrew/bin/brew ] && eval "$(/opt/homebrew/bin/brew shellenv)"
    [ -x /usr/local/bin/brew ]    && eval "$(/usr/local/bin/brew shellenv)"
  fi

  info "Installing core tools + toolchains via Homebrew…"
  # neovim(latest) + core utils + Go/Node/Python toolchains for Mason, plus
  # the C/C++ toolchain (llvm = clang/clang++/clang-tidy/clang-format, cmake).
  brew install \
    neovim git make ripgrep fd curl unzip \
    go node python \
    llvm cmake

  # Xcode Command Line Tools give us the system clang/clang++, make and lldb.
  if ! have cc && ! have clang; then
    info "Installing Xcode Command Line Tools (provides the C/C++ compiler + lldb)…"
    xcode-select --install || warn "Run 'xcode-select --install' manually if the dialog didn't appear."
  fi

  if [ "$WITH_FLUTTER" = "1" ]; then
    info "Installing Flutter SDK (cask)…"
    brew install --cask flutter
  fi
}

# ════════════════════════════════════════════════════════════════════════════
# Linux  (apt / dnf / pacman) — latest Neovim comes from the official release
# ════════════════════════════════════════════════════════════════════════════
install_linux() {
  local SUDO=""
  [ "$(id -u)" -ne 0 ] && SUDO="sudo"

  if   have apt-get; then
    info "Installing core tools + toolchains via apt…"
    $SUDO apt-get update
    $SUDO apt-get install -y \
      build-essential git make ripgrep fd-find curl unzip \
      golang-go nodejs npm python3 python3-pip \
      clang clang-tidy clang-format cmake gdb lldb
  elif have dnf; then
    info "Installing core tools + toolchains via dnf…"
    $SUDO dnf install -y \
      @development-tools gcc-c++ git make ripgrep fd-find curl unzip \
      golang nodejs npm python3 python3-pip \
      clang clang-tools-extra cmake gdb lldb
  elif have pacman; then
    info "Installing core tools + toolchains via pacman…"
    $SUDO pacman -Sy --needed --noconfirm \
      base-devel git make ripgrep fd curl unzip \
      go nodejs npm python python-pip \
      clang cmake gdb lldb
  else
    die "No supported package manager (apt/dnf/pacman). Install deps manually."
  fi

  # Debian/Ubuntu ship `fd` as `fdfind`; add an `fd` shim if needed.
  if ! have fd && have fdfind; then
    $SUDO ln -sf "$(command -v fdfind)" /usr/local/bin/fd
  fi

  install_neovim_linux "$SUDO"

  if [ "$WITH_FLUTTER" = "1" ]; then
    warn "Flutter on Linux isn't packaged here — install it from https://docs.flutter.dev/get-started/install/linux and ensure 'flutter'/'dart' are on PATH."
  fi
}

# Distro repos lag behind Neovim; grab the latest official tarball instead.
install_neovim_linux() {
  local SUDO="$1"
  if have nvim && nvim --version | head -1 | grep -qE 'v0\.(1[1-9]|[2-9][0-9])|v[1-9]'; then
    step "Neovim $(nvim --version | head -1) already satisfies ≥ 0.11 — skipping."
    return
  fi

  local arch asset
  case "$(uname -m)" in
    x86_64|amd64) arch="x86_64" ;;
    aarch64|arm64) arch="arm64" ;;
    *) die "Unsupported CPU arch for the Neovim tarball: $(uname -m)" ;;
  esac
  asset="nvim-linux-${arch}.tar.gz"

  info "Downloading the latest Neovim (${asset})…"
  local tmp; tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' RETURN
  local base="https://github.com/neovim/neovim/releases/latest/download"
  if ! curl -fL --progress-bar -o "$tmp/nvim.tar.gz" "$base/$asset"; then
    # Older releases used nvim-linux64.tar.gz (x86_64 only).
    [ "$arch" = "x86_64" ] && asset="nvim-linux64.tar.gz" \
      && curl -fL --progress-bar -o "$tmp/nvim.tar.gz" "$base/$asset" \
      || die "Could not download Neovim. Grab it from https://github.com/neovim/neovim/releases"
  fi

  info "Installing Neovim to /opt/nvim …"
  $SUDO rm -rf /opt/nvim
  $SUDO mkdir -p /opt/nvim
  $SUDO tar -xzf "$tmp/nvim.tar.gz" -C /opt/nvim --strip-components=1
  $SUDO ln -sf /opt/nvim/bin/nvim /usr/local/bin/nvim
}

# ════════════════════════════════════════════════════════════════════════════
# Rust toolchain (both OSes): rustup + clippy for rustaceanvim.
# ════════════════════════════════════════════════════════════════════════════
install_rust() {
  if have cargo || have rustup; then
    step "Rust toolchain present."
  else
    info "Installing Rust toolchain via rustup…"
    curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs | sh -s -- -y --no-modify-path
    # shellcheck disable=SC1091
    [ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"
  fi
  if have rustup; then
    rustup component add clippy rust-src 2>/dev/null || true
  fi
}

# ════════════════════════════════════════════════════════════════════════════
# Run
# ════════════════════════════════════════════════════════════════════════════
case "$OS" in
  Darwin) install_macos ;;
  Linux)  install_linux ;;
  *)      die "Unsupported OS: $OS" ;;
esac

install_rust

# ── Icon font (reuse the dedicated script) ──────────────────────────────────
if [ -x "$REPO_DIR/install-font.sh" ]; then
  info "Installing the Nerd Font…"
  "$REPO_DIR/install-font.sh" || warn "Font install failed — run ./install-font.sh yourself."
fi

# ── Optional: link this repo in as the Neovim config ────────────────────────
if [ "$LINK_CONFIG" = "1" ]; then
  CFG="${XDG_CONFIG_HOME:-$HOME/.config}/nvim"
  if [ -e "$CFG" ] && [ ! -L "$CFG" ]; then
    info "Backing up existing config → ${CFG}.bak"
    mv "$CFG" "${CFG}.bak"
  fi
  mkdir -p "$(dirname "$CFG")"
  ln -sfn "$REPO_DIR" "$CFG"
  step "Linked $REPO_DIR → $CFG"
fi

# ── Verify Neovim version ───────────────────────────────────────────────────
if have nvim; then
  ver="$(nvim --version | head -1)"
  if nvim --version | head -1 | grep -qE 'v0\.(1[1-9]|[2-9][0-9])|v[1-9]'; then
    info "Neovim OK: $ver"
  else
    warn "Neovim is $ver — this config needs ≥ 0.11. Check your PATH."
  fi
else
  warn "nvim not found on PATH after install."
fi

# ── Bootstrap plugins + language servers headlessly ─────────────────────────
# On first real launch the config auto-installs plugins (lazy.nvim) and the
# LSPs/formatters (mason-tool-installer, run_on_start=true). Pre-warming the
# plugin set here makes the first interactive launch fast; Mason finishes in
# the background on that launch.
if [ "$BOOTSTRAP" = "1" ] && have nvim; then
  if [ "$LINK_CONFIG" = "1" ] || [ -e "${XDG_CONFIG_HOME:-$HOME/.config}/nvim/init.lua" ]; then
    info "Bootstrapping plugins (lazy.nvim sync)…"
    nvim --headless "+Lazy! sync" +qa 2>/dev/null || warn "Plugin sync hiccuped — just open nvim; it'll retry."
  else
    step "Config not linked yet — skipping bootstrap. Run with --link, or symlink the repo to ~/.config/nvim first."
  fi
fi

# ── Done ────────────────────────────────────────────────────────────────────
cat <<EOF

✔ Setup complete.

Toolchains:   go · node/npm · python3/pip · rustup(+clippy) · C/C++ (clang/gcc, cmake, clang-tidy, gdb/lldb)
Prebuilt via Mason on first launch: clangd · rust-analyzer · stylua
Built via Mason on first launch:    gopls · gofumpt · goimports · prettier ·
                                    html-lsp · css-lsp · emmet · clang-format
$( [ "$WITH_FLUTTER" = "1" ] && echo "Flutter/Dart: installed (dartls via flutter-tools)" )

Next:
  1. Make sure this repo is your Neovim config:
       ln -sfn "$REPO_DIR" ~/.config/nvim      (or re-run with --link)
  2. Set your terminal font to "JetBrainsMono Nerd Font".
  3. Launch:  nvim
       → plugins load, then :Mason installs the servers (give it a minute).
  4. Run  :checkhealth  and  :Mason  to confirm everything is green.

If 'nvim' or 'cargo' isn't found in a new shell, restart your terminal
(rustup adds ~/.cargo/bin; Linux installs nvim to /usr/local/bin).
EOF
