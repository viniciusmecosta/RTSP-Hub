#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Linux" || "$(uname -m)" != "x86_64" ]]; then
  printf '%s\n' 'Este empacotador requer Linux x86_64.' >&2
  exit 1
fi

rtsp_ffi="${RTSP_FFI-ON}"
case "$rtsp_ffi" in
  ON|OFF) ;;
  *) printf '%s\n' 'RTSP_FFI deve ser ON ou OFF.' >&2; exit 1 ;;
esac

if ! pkg-config --exists gtk+-3.0 mpv epoxy libsecret-1; then
  printf '%s\n' 'Instale os pacotes de desenvolvimento GTK, mpv, epoxy e libsecret para compilar o aplicativo Linux.' >&2
  exit 1
fi

build_args=(--release)
if [[ -n "${RELEASE_VERSION:-}" ]]; then
  build_args+=(--build-name "$RELEASE_VERSION")
fi
if [[ -n "${RELEASE_BUILD_NUMBER:-}" ]]; then
  build_args+=(--build-number "$RELEASE_BUILD_NUMBER")
fi
read -r -a dart_defines <<< "${RTSP_DART_DEFINES:-}"
for dart_define in "${dart_defines[@]}"; do
  build_args+=("--dart-define=$dart_define")
done
if [[ -n "${RTSP_SYMBOLS_DIR:-}" ]]; then
  build_args+=("--split-debug-info=$RTSP_SYMBOLS_DIR")
fi
RTSP_FFI="$rtsp_ffi" flutter build linux "${build_args[@]}"
bundle="$PWD/build/linux/x64/release/bundle"
ffi_library="$bundle/lib/librtsp_ffi.so"
if [[ "$rtsp_ffi" == ON && ! -f "$ffi_library" ]]; then
  printf '%s\n' 'A biblioteca do núcleo Rust não foi incluída no build Linux.' >&2
  exit 1
fi
if [[ "$rtsp_ffi" == OFF && ( -e "$ffi_library" || -L "$ffi_library" ) ]]; then
  printf '%s\n' 'O build Linux ainda contém a biblioteca do núcleo Rust com RTSP_FFI=OFF.' >&2
  exit 1
fi
python3 "$PWD/tool/release_version.py" --linux-bundle "$bundle"
mpv_plugin="$bundle/lib/libmedia_kit_video_plugin.so"
if [[ ! -f "$mpv_plugin" ]]; then
  printf '%s\n' 'O plugin de vídeo não foi incluído no build Linux.' >&2
  exit 1
fi
mpv_path="$(ldd "$mpv_plugin" | awk '$1 ~ /^libmpv\.so\.[0-9]+$/ && $2 == "=>" && $3 ~ /^\// { print $3; exit }')"
if [[ -z "$mpv_path" || ! -f "$mpv_path" ]]; then
  printf '%s\n' 'A biblioteca libmpv exigida pelo build Linux não foi encontrada.' >&2
  exit 1
fi

stage="$PWD/build/rtsp-hub-linux-x64"
output="$PWD/dist/rtsp-hub-linux-x64.tar.xz"
rm -rf "$stage"
mkdir -p "$stage/lib" "$(dirname "$output")"
cp -a "$bundle/." "$stage/"

queue=("$mpv_path")
while IFS= read -r library; do
  queue+=("$library")
done < <(find "$bundle/lib" -type f -name '*.so*' -print)
seen=' '
while ((${#queue[@]})); do
  source="${queue[0]}"
  queue=("${queue[@]:1}")
  [[ -f "$source" ]] || continue
  name="$(basename "$source")"
  [[ "$seen" == *" $name "* ]] && continue
  seen+="$name "
  cp -L "$source" "$stage/lib/$name"
  while IFS= read -r dependency; do
    [[ -f "$dependency" ]] || continue
    dependency_name="$(basename "$dependency")"
    case "$dependency_name" in
      libc.so.*|libm.so.*|libpthread.so.*|libdl.so.*|librt.so.*|libresolv.so.*|libutil.so.*|libanl.so.*|ld-linux*.so.*|linux-vdso.so.*) continue ;;
      # Mesa and vendor GPU drivers are loaded from the host at runtime.
      # Their loader and C++ runtime must also come from the host.
      libEGL.so.*|libGL.so.*|libGLX.so.*|libGLdispatch.so.*|libGLESv*.so.*|libOpenGL.so.*|libgbm.so.*|libdrm*.so.*|libva*.so.*|libstdc++.so.*|libgcc_s.so.*) continue ;;
    esac
    queue+=("$dependency")
  done < <(ldd "$source" 2>/dev/null | awk '/=> \// { print $3 } /^\// { print $1 }')
done

mpv_name="$(basename "$mpv_path")"
cat > "$stage/RTSPHub" <<LAUNCHER
#!/usr/bin/env sh
APP_DIR="\$(CDPATH= cd -- "\$(dirname -- "\$0")" && pwd)"
export LD_LIBRARY_PATH="/usr/lib/x86_64-linux-gnu:\$APP_DIR/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
export LIBMPV_LIBRARY_PATH="$mpv_name"
unset GDK_PIXBUF_MODULE_FILE GDK_PIXBUF_MODULEDIR
exec "\$APP_DIR/rtsp_hub" "\$@"
LAUNCHER
chmod +x "$stage/RTSPHub"
XZ_OPT="-T0 -6" tar --owner=0 --group=0 --numeric-owner -C "$PWD/build" -cJf "$output" "$(basename "$stage")"
printf 'Pacote pronto: %s\n' "$output"
