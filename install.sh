#!/bin/sh
# Installs or updates sshbridge from its GitHub releases (Linux x86_64):
#
#   curl -fsSL https://github.com/shpeckman/sshbridge/releases/latest/download/install.sh | sh
#
# Puts the binary in $PREFIX/bin (default /usr/local), the bash, zsh and fish
# completions under $PREFIX/share, and the agent plugin and an example config
# in $PREFIX/share/sshbridge; writing there uses sudo unless run as root.
# Creates ~/.config/sshbridge/config.yml from the example when it is missing.
#
# SSHBRIDGE_VERSION=X.Y.Z installs that release instead of the newest.
# `sshbridge update` sets SSHBRIDGE_UPDATE=1 and restarts the daemon itself.
set -eu

repo=shpeckman/sshbridge
prefix=${PREFIX:-/usr/local}
version=${SSHBRIDGE_VERSION:-}
config_dir=${XDG_CONFIG_HOME:-$HOME/.config}/sshbridge

die() { echo "install.sh: $*" >&2; exit 1; }

[ "$(uname -s)" = Linux ] || die "sshbridge runs on Linux only"
case $(uname -m) in
  x86_64 | amd64) arch=x86_64 ;;
  *) die "no release for $(uname -m); build from source: make install" ;;
esac
for tool in curl tar sha256sum install; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool not found in PATH"
done

if [ -z "$version" ]; then
  url=$(curl -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest") ||
    die "cannot reach https://github.com/$repo/releases"
  version=${url##*/tag/v}
fi
case $version in
  '' | *[!0-9.]*) die "no release found (got '$version')" ;;
esac

name=sshbridge-$version-linux-$arch
base=https://github.com/$repo/releases/download/v$version
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM

echo "Downloading sshbridge $version"
curl -fsSL -o "$tmp/$name.tar.gz" "$base/$name.tar.gz" || die "cannot download $base/$name.tar.gz"
curl -fsSL -o "$tmp/SHA256SUMS" "$base/SHA256SUMS" || die "cannot download $base/SHA256SUMS"
(cd "$tmp" && grep " $name.tar.gz\$" SHA256SUMS | sha256sum -c --status) || die "checksum mismatch for $name.tar.gz"
tar -xzf "$tmp/$name.tar.gz" -C "$tmp"
src=$tmp/$name

# Without a terminal on stdin and with $SUDO_ASKPASS set (sshbridge update
# from a coding agent), sudo asks in that dialog; sudo 1.9 needs -A for it.
sudo=
if [ "$(id -u)" -ne 0 ]; then
  sudo=sudo
  [ -n "${SUDO_ASKPASS:-}" ] && { [ ! -t 0 ] || [ -n "${SSHBRIDGE_ASKPASS:-}" ]; } && sudo="sudo -A"
fi
share=$prefix/share
$sudo install -D -m 755 "$src/sshbridge" "$prefix/bin/sshbridge"
$sudo install -D -m 644 "$src/completions/sshbridge.bash" "$share/bash-completion/completions/sshbridge"
$sudo install -D -m 644 "$src/completions/_sshbridge" "$share/zsh/site-functions/_sshbridge"
$sudo install -D -m 644 "$src/completions/sshbridge.fish" "$share/fish/vendor_completions.d/sshbridge.fish"
$sudo rm -rf "$share/sshbridge"
$sudo install -d -m 755 "$share/sshbridge"
$sudo cp -R "$src/plugin" "$share/sshbridge/plugin"
$sudo install -m 644 "$src/config.example.yml" "$share/sshbridge/config.example.yml"
echo "Installed sshbridge $version to $prefix/bin/sshbridge"

if [ "$(id -u)" -ne 0 ] && [ ! -e "$config_dir/config.yml" ]; then
  mkdir -p "$config_dir"
  cp "$src/config.example.yml" "$config_dir/config.yml"
  echo "Wrote $config_dir/config.yml"
fi

[ -n "${SSHBRIDGE_UPDATE:-}" ] && exit 0
if [ -e "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/sshbridge.service" ]; then
  echo "Restart the daemon to use it: sshbridge restart"
else
  echo "Set it up with: sshbridge enable"
fi
