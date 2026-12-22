#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Linux" || "$(uname -m)" != "x86_64" ]]; then
  printf '%s\n' 'O pacote Ubuntu requer Linux x86_64.' >&2
  exit 1
fi

version="${RELEASE_VERSION:-$(awk '/^version:/ { split($2, parts, "+"); print parts[1]; exit }' pubspec.yaml)}"
export RELEASE_VERSION="$version"
if [[ ! "$version" =~ ^[0-9]+([.][0-9]+)*([~+][A-Za-z0-9.-]+)?$ ]]; then
  printf '%s\n' 'A versão informada não é válida para um pacote Debian.' >&2
  exit 1
fi

root="$PWD/build/rtsp-hub-deb"
package="$PWD/dist/rtsp-hub_${version}_amd64.deb"
"$PWD/tool/package_linux.sh"
rm -rf "$root"
mkdir -p "$root/opt/rtsp-hub" "$root/usr/bin" "$root/usr/share/applications" "$root/usr/share/icons" "$root/usr/share/pixmaps" "$root/DEBIAN" "$PWD/dist"
cp -a "$PWD/build/rtsp-hub-linux-x64/." "$root/opt/rtsp-hub/"

# Instalar ícones nos padrões do Linux/Debian
if [[ -d "$PWD/linux/icons/hicolor" ]]; then
  cp -a "$PWD/linux/icons/hicolor" "$root/usr/share/icons/"
fi
if [[ -f "$PWD/linux/icons/pixmaps/rtsp-hub.png" ]]; then
  cp -a "$PWD/linux/icons/pixmaps/rtsp-hub.png" "$root/usr/share/pixmaps/rtsp-hub.png"
fi

cat > "$root/usr/bin/rtsp-hub" <<'LAUNCHER'
#!/usr/bin/env sh
exec /opt/rtsp-hub/RTSPHub "$@"
LAUNCHER
chmod 0755 "$root/usr/bin/rtsp-hub"

cat > "$root/usr/share/applications/com.rtsp.rtsp_view.desktop" <<'DESKTOP'
[Desktop Entry]
Name=RTSP Hub
Comment=Visualizador de câmeras RTSP
Exec=/usr/bin/rtsp-hub
Icon=rtsp-hub
StartupWMClass=com.rtsp.rtsp_view
Terminal=false
Type=Application
Categories=Video;AudioVideo;
DESKTOP

cp "$root/usr/share/applications/com.rtsp.rtsp_view.desktop" "$root/usr/share/applications/rtsp-hub.desktop"
printf '%s\n' 'NoDisplay=true' >> "$root/usr/share/applications/rtsp-hub.desktop"

required_symbol_version() {
  find "$root/opt/rtsp-hub" -type f \( -name '*.so*' -o -name rtsp_hub \) -exec objdump -T {} + 2>/dev/null |
    grep -F '*UND*' | grep -oE "$1_[0-9]+(\.[0-9]+)+" | cut -d_ -f2 | sort -uV | tail -1
}
glibc_version="$(required_symbol_version GLIBC)"
glibcxx_version="$(required_symbol_version GLIBCXX)"
case "$glibcxx_version" in
  3.4.29) libstdcxx_version=11 ;;
  3.4.30) libstdcxx_version=12 ;;
  3.4.31|3.4.32) libstdcxx_version=13 ;;
  3.4.33) libstdcxx_version=14 ;;
  *) printf 'GLIBCXX %s sem versão conhecida do libstdc++6.\n' "$glibcxx_version" >&2; exit 1 ;;
esac
installed_size="$(du -sk --apparent-size "$root" | cut -f1)"

cat > "$root/DEBIAN/control" <<CONTROL
Package: rtsp-hub
Version: $version
Section: video
Priority: optional
Architecture: amd64
Installed-Size: $installed_size
Depends: libc6 (>= $glibc_version), libstdc++6 (>= $libstdcxx_version), libgcc-s1, libegl1, libgl1, libgles2, libgbm1, libdrm2, libva2, libva-drm2, libva-x11-2, libva-wayland2
Recommends: libegl-mesa0, libgl1-mesa-dri, va-driver-all | va-driver
Suggests: gnome-keyring
Replaces: rtsp-view
Conflicts: rtsp-view
Maintainer: RTSP Hub
Homepage: https://github.com/viniciusmecosta/RTSP-Hub
Description: Visualizador multiplataforma de câmeras RTSP
 Monitoramento de múltiplas câmeras com reprodução RTSP nativa.
CONTROL

dpkg-deb --root-owner-group -Zxz --build "$root" "$package"
printf 'Pacote pronto: %s\n' "$package"
