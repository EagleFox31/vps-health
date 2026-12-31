#!/usr/bin/env bash
# Tests de check.sh et install.sh sur les vrais chemins : uniquement dans un conteneur jetable.
# Lancer par tests/docker.sh. Les envois vont à un faux serveur HTTP local.
set -uo pipefail
if [ ! -f /.dockerenv ] || [ "${VPS_HEALTH_DISPOSABLE:-}" != 1 ]; then echo "conteneur jetable requis (tests/docker.sh)" >&2; exit 2; fi
SRC=$(cd "$(dirname "$0")/.." && pwd)
OLD=${OLD_DIR:?OLD_DIR requis : la version installée précédente}
W=/tmp/vh; mkdir -p $W/bin $W/http
export PATH="$W/bin:$PATH"
TOKEN=test-token-0123456789abcdef0123456789abcdef
pass=0; fail=0
ok() { if "${@:2}" >/dev/null 2>&1; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "ÉCHEC : $1"; fi; }
no() { ! "$@"; }

# Faux systemd, docker et ss
cat >$W/bin/systemctl <<'EOF'
#!/bin/sh
echo "$*" >>/tmp/vh/systemctl.log
case "$1" in is-enabled|is-active) [ -f /tmp/vh/enabled ] ;; enable) touch /tmp/vh/enabled ;; disable) rm -f /tmp/vh/enabled ;; esac
EOF
cat >$W/bin/docker <<'EOF'
#!/bin/sh
[ -s /tmp/vh/containers ] || exit 0
if [ "$1" = ps ]; then echo c1; else cat /tmp/vh/containers; fi
EOF
cat >$W/bin/ss <<'EOF'
#!/bin/sh
cat /tmp/vh/ports 2>/dev/null
EOF
chmod +x $W/bin/*
port() { printf 'tcp LISTEN 0 128 %s 0.0.0.0:*\n' "$1" >>$W/ports; }
port 0.0.0.0:22; port 127.0.0.1:41234

python3 "$SRC/tests/fake_server.py" $W/http 18080 & SERVER=$!
trap 'kill $SERVER 2>/dev/null' EXIT
for _ in $(seq 50); do curl -s -o /dev/null http://127.0.0.1:18080 && break; sleep 0.1; done
mode() { echo "$1" >$W/http/mode; }
sent() { grep -c . $W/http/requests 2>/dev/null || true; }
last() { tail -n 1 $W/http/requests; }
lastq() { last | jq -r "$1"; }
clear_log() { : >$W/http/requests; }
# Tous les messages reçus, en un seul texte
all_text() { jq -r '.body | fromjson | (.summary // .text)' $W/http/requests; }

reset() { rm -rf /var/lib/vps-health /etc/vps-health.env* /etc/vps-health.token $W/enabled; clear_log; mode ok; : >$W/containers; }
notify_config() { # $@ = lignes en plus
  install -d -m 750 /var/lib/vps-health
  printf 'CHANNEL=notify\nNOTIFY_URL=http://127.0.0.1:18080\nHOST_LABEL=bench\nDISK_PCT_MAX=101\nSWAP_MB_MAX=99999999\nCPU_PCT_MAX=80\n' >/etc/vps-health.env
  printf '%s\n' "$@" >>/etc/vps-health.env
  echo "$TOKEN" >/etc/vps-health.token; chmod 600 /etc/vps-health.env /etc/vps-health.token
}
run() { "$SRC/check.sh" "$@" >$W/out 2>&1; echo $? >$W/rc; }
rc() { [ "$(cat $W/rc)" = "$1" ]; }
queued() { find /var/lib/vps-health -path '*outbox/*.json' -not -path '*rejected*' | wc -l; }
eq() { [ "$1" = "$2" ]; }
has() { grep -qF -- "$1" <<<"$2"; }

useradd -m -s /bin/bash alice
install -d -m 700 -o alice -g alice /home/alice/.ssh
echo 'ssh-ed25519 AAAASECRETKEYMATERIAL1 alice@example' >/home/alice/.ssh/authorized_keys

echo "== cas sain et référence"
reset; notify_config
run; ok "premier passage en succès" rc 0
ok "sans référence : une alerte" eq "$(sent)" 1
ok "code sans référence" eq "$(lastq '.body|fromjson|.code')" host_no_baseline
ok "aucune référence créée en silence" no test -f /var/lib/vps-health/state.baseline
clear_log; run; ok "rappel pas répété au passage suivant" eq "$(sent)" 0
run --accept; ok "accept en succès" rc 0
ok "référence écrite" test -s /var/lib/vps-health/state.baseline
ok "acceptation annoncée" eq "$(lastq '.body|fromjson|.code')" host_baseline
ok "jeton dans l'en-tête" eq "$(lastq .auth)" "Bearer $TOKEN"
ok "X-Request-Id = dedup_key" eq "$(lastq .request_id)" "$(lastq '.body|fromjson|.dedup_key')"
ok "champs du contrat seulement" eq "$(lastq '.body|fromjson|keys|join(",")')" code,dedup_key,severity,summary
ok "chemin /v1/alerts" eq "$(lastq .path)" /v1/alerts
clear_log; run; run
ok "état sain : aucun envoi" eq "$(sent)" 0
run --accept; ok "accept convergé : aucun envoi" eq "$(sent)" 0

echo "== changement de persistance"
clear_log
echo 'ssh-ed25519 AAAASECRETKEYMATERIAL2 intruder' >>/home/alice/.ssh/authorized_keys
useradd -m -s /bin/sh mallory
mkdir -p /etc/sudoers.d
echo 'mallory ALL=(ALL) NOPASSWD: ALL # SECRETCONTENT' >/etc/sudoers.d/90-mallory
mkdir -p /etc/cron.d /var/spool/cron/crontabs /etc/systemd/system /home/alice/.config/systemd/user /usr/lib/systemd/system
echo '* * * * * root /tmp/SECRETCONTENT' >/etc/cron.d/x
echo '* * * * * /tmp/SECRETCONTENT' >/var/spool/cron/crontabs/alice
printf '[Service]\nExecStart=/tmp/SECRETCONTENT\n' >/etc/systemd/system/evil.service
printf '[Timer]\nOnCalendar=daily\n' >/home/alice/.config/systemd/user/evil.timer
printf '[Service]\nExecStart=/bin/true\n' >'/usr/lib/systemd/system/dropped\x2dunit.service'
echo /tmp/SECRETCONTENT.so >/etc/ld.so.preload
port 0.0.0.0:4444
run; ok "changement : passage en succès" rc 0
text=$(all_text)
rm -f /etc/ld.so.preload
ok "alerte critique" eq "$(head -n1 $W/http/requests | jq -r '.body|fromjson|.severity')" critical
for want in "cles_ssh : /home/alice/.ssh/authorized_keys" "compte : mallory" "groupe : mallory" "sudoers : /etc/sudoers.d/90-mallory" \
  "cron : /etc/cron.d/x" "cron : /var/spool/cron/crontabs/alice" "systemd : /etc/systemd/system/evil.service" \
  "systemd : /home/alice/.config/systemd/user/evil.timer" 'systemd : /usr/lib/systemd/system/dropped\x2dunit.service'; do
  ok "détecté : $want" has "$want" "$text"
done
run --diff
ok "détecté : préchargement" has "demarrage : /etc/ld.so.preload" "$text"
ok "détecté : port ajouté" has "port : tcp/4444@0.0.0.0" "$text"
ok "boucle locale ignorée" no has 41234 "$text"
ok "aucune clé ni contenu dans les messages" no grep -qE 'SECRETKEYMATERIAL|SECRETCONTENT' $W/http/requests
ok "aucune clé ni contenu à l'écran" no grep -qE 'SECRETKEYMATERIAL|SECRETCONTENT' $W/out
ok "aucune clé ni contenu dans l'état" no grep -rqE 'SECRETKEYMATERIAL|SECRETCONTENT' /var/lib/vps-health
ok "résumés de 500 caractères au plus" eq "$(jq -r '.body|fromjson|.summary|length' $W/http/requests | awk '$1>500' | wc -l)" 0
clear_log; run
# Le préchargement retiré ci-dessus sort des écarts sans nouvelle alerte
ok "même écart : pas de répétition" eq "$(sent)" 0
ok "référence jamais acceptée toute seule" no grep -q evil.service /var/lib/vps-health/state.baseline

echo "== retour à la normale"
clear_log
sed -i '/intruder/d' /home/alice/.ssh/authorized_keys
userdel -r mallory 2>/dev/null
rm -f /etc/sudoers.d/90-mallory /etc/cron.d/x /var/spool/cron/crontabs/alice /etc/systemd/system/evil.service \
  /home/alice/.config/systemd/user/evil.timer '/usr/lib/systemd/system/dropped\x2dunit.service'
sed -i '/4444/d' $W/ports
run; ok "retour annoncé une fois" eq "$(sent)" 1
ok "code de retour" eq "$(lastq '.body|fromjson|.code')" host_recovered
clear_log; run; ok "rien après le retour" eq "$(sent)" 0
rmdir /home/alice/.config/systemd/user; ln -s / /home/alice/.config/systemd/user
run; ok "racine remplacée par un lien : signalée" has "systemd : /home/alice/.config/systemd/user" "$(all_text)"
ok "lien jamais parcouru" no grep -q '/home/alice/.config/systemd/user/' /var/lib/vps-health/state.persist
rm /home/alice/.config/systemd/user; run

echo "== envoi en échec"
clear_log; mode 503
echo 'mallory2:x:1900:1900::/nonexistent:/bin/sh' >>/etc/passwd
run; ok "échec d'envoi : sortie en erreur" rc 1
ok "alerte conservée" eq "$(queued)" 1
first_id=$(lastq .request_id)
sed -i '/^mallory2:/d' /etc/passwd   # l'incident disparaît avant que le canal revienne
run; ok "toujours en panne" rc 1
ok "écart puis retour gardés" eq "$(queued)" 2
mode ok; clear_log; run; ok "rejeu en succès" rc 0
ok "les deux messages partent" eq "$(sent)" 2
ok "même X-Request-Id au rejeu" eq "$(head -n1 $W/http/requests | jq -r .request_id)" "$first_id"
ok "rien de perdu" has "compte : mallory2" "$(all_text)"
ok "file vide" eq "$(queued)" 0
mode suppressed; run --simulate disk=101; ok "200 suppressed = livré" eq "$(queued)" 0
mode html; run --simulate none; ok "200 sans accusé = échec" rc 1
mode 400; run --simulate none; ok "400 : écarté, file débloquée" eq "$(queued)" 0
ok "400 : conservé à part" eq "$(find /var/lib/vps-health -path '*rejected/*.json' | wc -l)" 1
mode ok; rm /etc/vps-health.token; clear_log; run --simulate disk=101; ok "jeton absent : échec" rc 1
ok "jeton absent : rien ne part" eq "$(sent)" 0
ok "jeton absent : alerte en file" eq "$(queued)" 1
echo "$TOKEN" >/etc/vps-health.token; run --simulate disk=101; ok "jeton posé : la file part" eq "$(sent)" 1
printf 'CHANNEL=notify\nNOTIFY_URL=http://example.invalid\n' >$W/bad.env
VPS_HEALTH_CONFIG=$W/bad.env run; ok "HTTP distant refusé" rc 2

echo "== ressources : disque, conteneurs, CPU"
reset; notify_config PERSIST_CHECK=0 CPU_MIN_INTERVAL_S=0 "PROC_ROOT=$W/proc"
mkdir -p $W/proc/4242; cp /proc/meminfo $W/proc/
total=1000; idle=900
tick() { total=$((total + 1000)); idle=$((idle + $1)); echo "cpu $((total - idle)) 0 0 $idle 0 0 0 0 0 0" >$W/proc/stat; }
echo '4242 (min (er)) S 1 1 1 0 -1 0 0 0 0 0 500 100 0' >$W/proc/4242/stat
tick 900; run; tick 50; run; tick 50; run; ok "deux passages élevés : rien" eq "$(sent)" 0
# Le processus factice consomme pendant toute la mesure de 2 s
(t=500; while sleep 0.2; do t=$((t + 20)); echo "4242 (min (er)) S 1 1 1 0 -1 0 0 0 0 0 $t 100 0" >$W/proc/stat.new; mv $W/proc/stat.new $W/proc/4242/stat; done) & BUSY=$!
tick 50; run; kill $BUSY
ok "trois passages : alerte CPU" has "CPU : 95 % depuis 3 passages" "$(all_text)"
ok "nom du processus de tête" has "en tête : min__er_ (" "$(all_text)"
clear_log; tick 50; run; ok "CPU toujours haut : pas de répétition" eq "$(sent)" 0
tick 990; run; ok "retour CPU" has "Retour à la normale" "$(all_text)"
clear_log; sed -i 's/CPU_MIN_INTERVAL_S=0/CPU_MIN_INTERVAL_S=600/' /etc/vps-health.env
for _ in 1 2 3 4; do tick 0; run; done; ok "lancements manuels rapprochés : pas des passages" eq "$(sent)" 0
echo '/web|always|exited|' >$W/containers; run; ok "conteneur arrêté" has "Conteneur web : exited" "$(all_text)"
: >$W/containers; clear_log; run; ok "conteneur rétabli" has "Conteneur web ✔" "$(all_text)"
clear_log; rm -rf /var/lib/vps-health/state*; run --dry-run --simulate disk=101
ok "dry-run : aucun envoi" eq "$(sent)" 0
ok "dry-run : aucun état écrit" no test -e /var/lib/vps-health/state.simulate

echo "== mise à jour depuis la version installée (WAHA)"
reset
printf 'WAHA_API_KEY=abc123key\n' >$W/waha.env
VPS_HEALTH_RECIPIENT=10000000000 WAHA_ENV=$W/waha.env "$OLD/install.sh" >$W/out 2>&1
ok "ancienne version installée" test -x /opt/vps-health/check.sh
sed -i 's|^WAHA_URL=.*|WAHA_URL=http://127.0.0.1:18080|; s|^SWAP_MB_MAX=.*|SWAP_MB_MAX=99999999|; s|^DISK_PCT_MAX=.*|DISK_PCT_MAX=101|' /etc/vps-health.env
echo '/db|always|exited|' >$W/containers
/opt/vps-health/check.sh >$W/out 2>&1; ok "ancienne version alerte" eq "$(sent)" 1
old_body=$(lastq .body); cp /etc/vps-health.env $W/conf.before
"$SRC/install.sh" >$W/out 2>&1; ok "mise à jour en succès" test $? = 0
ok "config intacte" cmp /etc/vps-health.env $W/conf.before
"$SRC/install.sh" >$W/out 2>&1; ok "seconde installation convergée" grep -q 'aucun changement' $W/out
clear_log; /opt/vps-health/check.sh >$W/out 2>&1; ok "passage après mise à jour" test $? = 0
ok "incident déjà connu non renvoyé" no grep -q Conteneur $W/http/requests
ok "référence demandée via WAHA" grep -q 'sendText' $W/http/requests
ok "clé WAHA en en-tête" eq "$(lastq .api_key)" abc123key
clear_log; : >$W/containers; /opt/vps-health/check.sh >$W/out 2>&1
ok "retour annoncé après mise à jour" eq "$(lastq '.body|fromjson|.chatId')" 10000000000@c.us
ok "format WAHA conservé" eq "$(lastq '.body|fromjson|.text|split("\n")[0]|split(" · ")[0]')" "$(jq -r '.text|split("\n")[0]|split(" · ")[0]|sub("🚨 \\*ALERTE\\*";"✅ *Retour à la normale*")' <<<"$old_body")"
/opt/vps-health/check.sh --test >$W/out 2>&1; ok "message de test WAHA" test $? = 0

echo "== bascule vers Notify"
VPS_HEALTH_CHANNEL=notify VPS_HEALTH_NOTIFY_URL=http://clair.invalid "$SRC/install.sh" >$W/out 2>&1; ok "URL non HTTPS refusée" test $? = 2
VPS_HEALTH_CHANNEL=notify VPS_HEALTH_NOTIFY_URL=https://notify.example.invalid "$SRC/install.sh" >$W/out 2>&1; ok "bascule en succès" test $? = 0
ok "canal choisi" grep -qx CHANNEL=notify /etc/vps-health.env
ok "réglages WAHA conservés" grep -qx WAHA_API_KEY=abc123key /etc/vps-health.env
ok "sauvegarde de l'ancienne config" cmp /etc/vps-health.env.bak $W/conf.before
ok "jeton absent signalé" grep -q 'jeton absent' $W/out
VPS_HEALTH_CHANNEL=notify VPS_HEALTH_NOTIFY_URL=https://notify.example.invalid "$SRC/install.sh" >$W/out 2>&1
ok "bascule convergée" grep -q 'aucun changement' $W/out
VPS_HEALTH_CHANNEL=waha "$SRC/install.sh" >$W/out 2>&1; ok "retour à WAHA" grep -qx CHANNEL=waha /etc/vps-health.env

echo "== installation neuve et désinstallation"
"$SRC/install.sh" --uninstall >$W/out 2>&1; ok "désinstallation" no test -e /etc/systemd/system/vps-health.timer
ok "config et état gardés" test -f /etc/vps-health.env -a -d /var/lib/vps-health
"$SRC/install.sh" --uninstall --purge >$W/out 2>&1
ok "purge complète" no test -e /etc/vps-health.env -o -e /opt/vps-health -o -e /var/lib/vps-health -o -e /etc/vps-health.env.bak
VPS_HEALTH_CHANNEL=notify VPS_HEALTH_NOTIFY_URL=https://notify.example.invalid "$SRC/install.sh" >$W/out 2>&1; ok "installation neuve Notify" test $? = 0
ok "config 0600" eq "$(stat -c %a /etc/vps-health.env)" 600
ok "aucune clé WAHA exigée" no grep -q WAHA /etc/vps-health.env

echo "== résultat : $pass réussis, $fail échecs"
[ "$fail" = 0 ]
