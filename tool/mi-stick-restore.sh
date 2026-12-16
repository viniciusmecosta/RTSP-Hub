#!/usr/bin/env bash
# Desfaz o ./tool/mi-stick-optimize.sh: devolve a tela inicial original,
# reativa os aplicativos desativados e restaura animações e protetor de tela.
# Desligue antes 'Abrir como tela inicial' nos Ajustes do aplicativo.
#
# Uso: ./tool/mi-stick-restore.sh [serial]
set -euo pipefail

SERIAL="${1:-192.168.3.111:5555}"
ADB=(adb -s "$SERIAL")
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/rtsp-hub"
ORIGINAL_HOME="$CACHE_DIR/original-home"

ENABLE=(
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

echo "== Reativando aplicativos =="
for package in "${ENABLE[@]}"; do
  state=$("${ADB[@]}" shell pm enable --user 0 "$package" 2>&1 | tr -d '\r' || true)
  echo "  $package: $state"
done

echo "== Ajustes do sistema =="
"${ADB[@]}" shell settings put global window_animation_scale 1
"${ADB[@]}" shell settings put global transition_animation_scale 1
"${ADB[@]}" shell settings put global animator_duration_scale 1
"${ADB[@]}" shell settings put secure screensaver_enabled 1
"${ADB[@]}" shell settings put global stay_on_while_plugged_in 0
"${ADB[@]}" shell settings put system screen_off_timeout 7200000

echo "== Tela inicial =="
HOME_ACTIVITY="com.google.android.tvlauncher/.MainActivity"
if [ -s "$ORIGINAL_HOME" ]; then
  HOME_ACTIVITY=$(tr -d '\r\n' <"$ORIGINAL_HOME")
fi
"${ADB[@]}" shell cmd package set-home-activity "$HOME_ACTIVITY" || true
echo
echo "Se 'Abrir como tela inicial' estiver ligado, desligue em Ajustes do RTSP Hub."
echo "Depois reinicie o aparelho para voltar ao estado original."
