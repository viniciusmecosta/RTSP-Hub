#!/usr/bin/env bash
# Deixa um Android TV dedicado ao RTSP Hub: tela inicial, sem apps de terceiros
# e com o mínimo de trabalho em segundo plano.
#
# Uso: ./tool/mi-stick-optimize.sh [serial]
# Padrão: 192.168.3.111:5555 (Mi TV Stick). Requer depuração ADB ativa.
# Reverter: ./tool/mi-stick-restore.sh [serial]
set -euo pipefail

SERIAL="${1:-192.168.3.111:5555}"
ADB=(adb -s "$SERIAL")
APP="com.rtsp.rtsp_view"

# Aplicativos que não são usados pelo monitor e consomem CPU ou memória.
# Bluetooth, teclado e Configurações do Android ficam de fora de propósito.
DISABLE=(
  com.google.android.youtube.tv
  com.globo.globotv
  com.gathin.tvhome
  com.google.android.apps.mediashell
  com.google.android.tv.remote.service
  com.android.vending
  android.autoinstalls.config.xiaomi.mibox3
  com.google.android.gms
  com.google.android.gsf
  com.google.android.sss.authbridge
  com.google.android.tvlauncher
  com.google.android.tvrecommendations
  com.google.android.tv
)

if ! "${ADB[@]}" get-state >/dev/null 2>&1; then
  echo "Aparelho $SERIAL não encontrado." >&2
  exit 1
fi

CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/rtsp-hub"
mkdir -p "$CACHE_DIR"

if "${ADB[@]}" shell pm list packages | tr -d '\r' | grep -qx "package:$APP"; then
  ORIGINAL_HOME=$("${ADB[@]}" shell cmd package resolve-activity --brief \
    -a android.intent.action.MAIN -c android.intent.category.HOME 2>/dev/null |
    tr -d '\r' | tail -n 1 || true)
  case "$ORIGINAL_HOME" in
    "$APP"/* | *FallbackHome* | "") ;;
    *)
      printf '%s\n' "$ORIGINAL_HOME" >"$CACHE_DIR/original-home"
      echo "Tela inicial original: $ORIGINAL_HOME"
      ;;
  esac
fi

echo "== Ajustes do sistema =="
"${ADB[@]}" shell settings put global window_animation_scale 0
"${ADB[@]}" shell settings put global transition_animation_scale 0
"${ADB[@]}" shell settings put global animator_duration_scale 0
"${ADB[@]}" shell settings put secure screensaver_enabled 0
"${ADB[@]}" shell settings put global stay_on_while_plugged_in 7
"${ADB[@]}" shell settings put system screen_off_timeout 2147483647

echo "== Desativando aplicativos =="
for package in "${DISABLE[@]}"; do
  if "${ADB[@]}" shell pm list packages | tr -d '\r' | grep -qx "package:$package"; then
    state=$("${ADB[@]}" shell pm disable-user --user 0 "$package" 2>&1 | tr -d '\r')
    echo "  $package: $state"
  fi
done

if "${ADB[@]}" shell pm list packages | tr -d '\r' | grep -qx "package:$APP"; then
  echo "== Tela inicial =="
  if "${ADB[@]}" shell cmd package set-home-activity "$APP/com.rtsp.rtsp_hub.HomeActivity" 2>/dev/null; then
    echo "  RTSP Hub definido como tela inicial."
  else
    # Android 9 não permite ao shell habilitar componentes de terceiros:
    # a chave fica em Ajustes > Abrir como tela inicial.
    echo "  Abra o RTSP Hub, entre em Ajustes e ative 'Abrir como tela inicial'."
  fi
  "${ADB[@]}" shell am start -n "$APP/com.rtsp.rtsp_hub.MainActivity" >/dev/null
fi

echo
echo "Pronto. Para reverter: ./tool/mi-stick-restore.sh $SERIAL"
