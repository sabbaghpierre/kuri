#!/usr/bin/env bash
# curl -fsSL https://raw.githubusercontent.com/sabbaghpierre/kuri/main/install.sh | bash
# Installs or upgrades kuri in ~/.local/bin. No root needed.
set -euo pipefail

die() { echo "install.sh: $*" >&2; exit 1; }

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
