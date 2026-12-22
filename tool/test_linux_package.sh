#!/usr/bin/env bash
set -euo pipefail

packages="$(cd "${1:-dist}" && pwd)"
tools="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
images=("${@:2}")
if ((${#images[@]} == 0)); then
  images=(debian:13-slim ubuntu:24.04)
fi

test_image() {
  docker run --rm -v "$packages:/packages:ro" -v "$tools:/tool:ro" "$1" sh -ec '
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends /packages/*.deb \
      python3 xvfb xauth dbus-x11 libegl-mesa0 libglx-mesa0 libgl1-mesa-dri >/dev/null
    LD_LIBRARY_PATH=/usr/lib/x86_64-linux-gnu:/opt/rtsp-hub/lib \
      python3 /tool/verify_linux_mpv.py /opt/rtsp-hub/lib
    status=0
    timeout 12s dbus-run-session -- xvfb-run -a rtsp-hub --config || status=$?
    test "$status" -eq 124
  ' 2>&1 | sed "s|^|[$1] |"
}

pids=()
for image in "${images[@]}"; do
  test_image "$image" &
  pids+=("$!")
done
status=0
for pid in "${pids[@]}"; do
  wait "$pid" || status=1
done
exit "$status"
