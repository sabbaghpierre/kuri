#!/usr/bin/env bash
# curl -fsSL https://raw.githubusercontent.com/sabbaghpierre/kuri/main/install.sh | bash
# Installs or upgrades kuri in ~/.local/bin. No root needed.
set -euo pipefail

die() { echo "install.sh: $*" >&2; exit 1; }

# Kuri draws SVG icons with librsvg, which most desktops already have.
offer_librsvg() {
  if compgen -G '/usr/lib*/librsvg-2.so.2' || compgen -G '/usr/lib/*/librsvg-2.so.2'; then
    return
  fi >/dev/null
  local install
  if command -v apt-get; then install="apt-get install -y librsvg2-2"
  elif command -v dnf; then install="dnf install -y librsvg2"
  elif command -v zypper; then install="zypper install -y librsvg-2-2"
  elif command -v pacman; then install="pacman -S --noconfirm librsvg"
  elif command -v xbps-install; then install="xbps-install -y librsvg"
  else return 0
  fi >/dev/null
  command -v sudo >/dev/null || return 0

  { : </dev/tty; } 2>/dev/null || return 0 # Nobody is there to answer.
  local answer
  echo "Some app icons need librsvg, which is not installed."
  read -rp "Run \"sudo $install\"? [y/N] " answer </dev/tty || return 0
  [[ "$answer" == [yY]* ]] || return 0
  # shellcheck disable=SC2086
  sudo $install </dev/tty || echo "Could not install librsvg; Kuri works without it."
}

main() {
  [[ "$(uname -s)" == Linux ]] || die "kuri only runs on Linux"
  local asset
  case "$(uname -m)" in
    x86_64) asset=kuri-linux-x64 ;;
    aarch64) asset=kuri-linux-arm64 ;;
    *) die "unsupported CPU: $(uname -m)" ;;
  esac

  local url=https://github.com/sabbaghpierre/kuri/releases/latest/download
  local bin="$HOME/.local/bin"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  curl -fL --progress-bar "$url/$asset" -o "$tmp/$asset"
  curl -fsSL "$url/SHA256SUMS" -o "$tmp/SHA256SUMS"
  (cd "$tmp" && grep " $asset\$" SHA256SUMS | sha256sum -c --quiet -) ||
    die "checksum mismatch"

  mkdir -p "$bin"
  install -m 755 "$tmp/$asset" "$bin/kuri"
  echo "Installed $("$bin/kuri" --version) in $bin"

  offer_librsvg

  case ":$PATH:" in
    *":$bin:"*) echo "Try: kuri add localsend/localsend" ;;
    *)
      echo "$bin is not on your PATH yet. Add it, then open a new terminal:"
      case "${SHELL##*/}" in
        fish) echo "  fish_add_path ~/.local/bin" ;;
        zsh) echo "  echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.zshrc" ;;
        *) echo "  echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.bashrc" ;;
      esac
      ;;
  esac
}

main
