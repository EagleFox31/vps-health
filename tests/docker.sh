#!/usr/bin/env bash
# Analyse shellcheck puis tests dans un conteneur Ubuntu 24.04 jetable et plafonné.
# Usage : tests/docker.sh [révision de la version installée, défaut : 83d66d3]
set -euo pipefail
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")/.."
BASE=${1:-83d66d3}
old=.old-version; rm -rf "$old"; mkdir "$old"; trap 'rm -rf "$old"' EXIT
for f in check.sh install.sh vps-health.service vps-health.timer; do git show "$BASE:$f" >"$old/$f"; done
chmod +x "$old"/*.sh
src=$(pwd -W 2>/dev/null || pwd)
printf 'FROM ubuntu:24.04\nRUN apt-get update -qq && apt-get install -qq -y --no-install-recommends shellcheck jq curl python3 systemd >/dev/null\n' |
  docker build -q --memory 2g -t vps-health-test - >/dev/null
docker run --rm --memory 2g --cpus 2 -e LC_ALL=C.UTF-8 -e VPS_HEALTH_DISPOSABLE=1 -e OLD_DIR=/src/$old -v "$src:/src:ro" -w /src vps-health-test \
  sh -c 'shellcheck check.sh install.sh tests/run.sh tests/docker.sh tests/systemd.sh && bash tests/run.sh'
