#!/usr/bin/env bash
# Essai réel sous systemd (durcissement compris) : uniquement sur un runner GitHub hébergé, jetable.
set -euo pipefail
if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]; then echo "runner hébergé requis" >&2; exit 2; fi
SRC=$(cd "$(dirname "$0")/.." && pwd); W=$(mktemp -d)
python3 "$SRC/tests/fake_server.py" "$W" 18080 & SERVER=$!
trap 'kill $SERVER' EXIT
sudo useradd -m -s /bin/bash alice
sudo install -d -m 700 -o alice -g alice /home/alice/.ssh
echo 'ssh-ed25519 AAAATEST1 alice' | sudo tee /home/alice/.ssh/authorized_keys >/dev/null
sudo chmod 600 /home/alice/.ssh/authorized_keys
# Config locale écrite à la main : install.sh n'accepte que HTTPS, le faux serveur est en boucle locale.
printf 'CHANNEL=notify\nNOTIFY_URL=http://127.0.0.1:18080\nHOST_LABEL=ci\nDISK_PCT_MAX=101\nSWAP_MB_MAX=99999999\n' |
  sudo install -m 600 /dev/stdin /etc/vps-health.env
echo test-token-0123456789abcdef0123456789abcdef | sudo install -m 600 /dev/stdin /etc/vps-health.token
sudo "$SRC/install.sh"
sudo systemctl stop vps-health.timer
service() { sudo systemctl start vps-health.service || { sudo journalctl -u vps-health.service -n 40 --no-pager; exit 1; }; }
sudo /opt/vps-health/check.sh --accept
start=$(date +%s); service; echo "passage sain sous systemd : $(($(date +%s) - start)) s"
sudo journalctl -u vps-health.service -n 15 --no-pager
# Même vue depuis le bac à sable et depuis un shell root, sinon l'écart serait signalé ici.
if grep -q host_change "$W/requests"; then echo "écart entre shell et service :"; cat "$W/requests"; exit 1; fi
: >"$W/requests"
echo 'ssh-ed25519 AAAATEST2 intruder' | sudo tee -a /home/alice/.ssh/authorized_keys >/dev/null
python3 -c 'import socket,time; s=socket.socket(); s.bind(("0.0.0.0",4444)); s.listen(); time.sleep(120)' & LISTENER=$!
sleep 1; service; kill "$LISTENER"
grep -q '/home/alice/.ssh/authorized_keys' "$W/requests"
grep -q 'tcp/4444@0.0.0.0' "$W/requests"
if grep -q AAAATEST "$W/requests"; then echo "clé présente dans un message"; exit 1; fi
systemctl show vps-health.service -p Result -p MemoryMax
echo "systemd : ok"
