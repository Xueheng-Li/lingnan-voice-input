#!/usr/bin/env bash
# Run from apps/desktop after cargo build --release --locked.
set -euo pipefail
umask 022
version=${1:?package version required}
dpkg --validate-version "$version"
arch=$(dpkg --print-architecture)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
root=$work/package
install -Dm755 target/release/lingnan-voice-desktop "$root/usr/bin/lingnan-voice-desktop"
install -Dm644 lingnan-voice-input.desktop "$root/usr/share/applications/lingnan-voice-input.desktop"
install -Dm644 ../../LICENSE "$root/usr/share/doc/voice2text/copyright"

# Resolve linked libraries on this distribution. Window backends use dlopen.
mkdir "$work/debian" "$root/DEBIAN"
printf 'Source: voice2text\n' > "$work/debian/control"
deps=$(cd "$work" && dpkg-shlibdeps -O package/usr/bin/lingnan-voice-desktop)
[[ $deps == shlibs:Depends=?* ]]
cat > "$root/DEBIAN/control" <<EOF
Package: voice2text
Version: $version
Architecture: $arch
Section: sound
Priority: optional
Maintainer: Lingnan Voice Input <noreply@github.com>
Depends: ${deps#shlibs:Depends=}, libx11-xcb1, libxcursor1, libxi6, libxrandr2, libxkbcommon-x11-0, libwayland-client0, fontconfig
Recommends: fonts-noto-cjk, at-spi2-core, xdg-desktop-portal
Description: Lingnan Voice Input desktop dictation
 Dictate into desktop applications using a local or remote ASR service.
EOF
dpkg-deb --build --root-owner-group "$root" "voice2text_${version}_${arch}.deb"
