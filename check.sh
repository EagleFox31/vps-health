#!/usr/bin/env bash
# vps-health : contrôle léger disque / swap / CPU / conteneurs / persistance.
# Alerte par WhatsApp (WAHA) ou par l'API d'alertes de Trigenys Notify, au choix (CHANNEL).
# Un message à l'entrée en alerte, un au retour à la normale ; un envoi raté est rejoué au passage suivant.
# Usage : check.sh [--test] [--dry-run] [--simulate disk=90,swap=2000,cpu=95,container=nom | --simulate none]
#         check.sh --diff     # écarts de persistance avec la référence (lecture seule)
#         check.sh --accept   # enregistre l'état actuel comme référence, après vérification
set -euo pipefail
export LC_ALL=C
umask 077
CONFIG="${VPS_HEALTH_CONFIG:-/etc/vps-health.env}"
MODE=run; DRY=0; SIM=""
while [ $# -gt 0 ]; do
  case "$1" in
    --test) MODE='test' ;;
    --accept) MODE=accept ;;
    --diff) MODE='diff'; DRY=1 ;;
    --dry-run) DRY=1 ;;
    --simulate) SIM="${2:-none}"; shift ;;
    *) echo "argument inconnu : $1" >&2; exit 2 ;;
  esac; shift
done
[ -r "$CONFIG" ] || { echo "config absente ou illisible : $CONFIG" >&2; exit 2; }
set -a
# shellcheck source=/dev/null
. "$CONFIG"
set +a
: "${CHANNEL:=waha}" "${WAHA_URL:=http://127.0.0.1:3000}" "${WAHA_SESSION:=default}"
: "${NOTIFY_URL:=}" "${NOTIFY_TOKEN_FILE:=/etc/vps-health.token}" "${SEND_MAX_PER_RUN:=10}"
: "${DISK_PCT_MAX:=85}" "${SWAP_MB_MAX:=1536}" "${CPU_PCT_MAX:=80}" "${CPU_PASSES:=3}" "${CPU_MIN_INTERVAL_S:=600}"
: "${PERSIST_CHECK:=1}" "${PERSIST_MODULES:=0}" "${PERSIST_LOOPBACK:=0}" "${PERSIST_IGNORE:=}"
: "${STATE_FILE:=/var/lib/vps-health/state}" "${HOST_LABEL:=$(hostname)}" "${DISK_PATH:=/}" "${PROC_ROOT:=/proc}"
case "$CHANNEL" in
  waha) : "${WAHA_API_KEY:?WAHA_API_KEY manquant dans $CONFIG}" "${RECIPIENT:?RECIPIENT manquant dans $CONFIG}"; B='*'; I='_' ;;
  notify)
    # Le jeton part dans un en-tête : HTTPS obligatoire, sauf vers la machine elle-même.
    [[ $NOTIFY_URL =~ ^(https://[^\"\\[:space:]]+|http://(127\.0\.0\.1|localhost)(:[0-9]+)?/?)$ ]] \
      || { echo "NOTIFY_URL manquant ou non HTTPS dans $CONFIG" >&2; exit 2; }
    B=''; I='' ;;
  *) echo "CHANNEL inconnu : $CHANNEL (waha ou notify)" >&2; exit 2 ;;
esac
[ -n "$SIM" ] && STATE_FILE="${STATE_FILE}.simulate"
OUTBOX="${STATE_FILE}.outbox"
mkdir -p "$(dirname "$STATE_FILE")"
mkdir -p "$OUTBOX" || true
exec 9>"${STATE_FILE}.lock"; flock -w 30 9 || { echo "verrou occupé" >&2; exit 1; }
# Sous systemd, les fichiers de travail vont en mémoire (RuntimeDirectory) : ils restent écrivables disque plein.
TMP=$(mktemp -d "${RUNTIME_DIRECTORY:-${TMPDIR:-/tmp}}/vps-health.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
now=$(date '+%d/%m/%Y %H:%M %Z')

# ---------------------------------------------------------------- envoi
# Les secrets passent à curl par stdin (-K -), jamais par la ligne de commande.
send_waha() { # $1 = texte
  local body code
  body=$(jq -cn --arg s "$WAHA_SESSION" --arg c "${RECIPIENT}@c.us" --arg t "$1" '{session:$s,chatId:$c,text:$t}')
  code=$(curl -sS -o /dev/null -w '%{http_code}' -m 15 -K - <<CFG
url = "${WAHA_URL}/api/sendText"
header = "X-Api-Key: ${WAHA_API_KEY}"
header = "Content-Type: application/json"
data = $(jq -cn --arg b "$body" '$b')
CFG
  ) || { echo "envoi WAHA impossible (réseau)" >&2; return 1; }
  case "$code" in 2*) return 0 ;; *) echo "envoi WAHA refusé : HTTP $code" >&2; return 1 ;; esac
}

# POST /v1/alerts. Retour : 0 accepté, 1 à réessayer, 2 refusé définitivement.
post_alert() { # $1 = sévérité, $2 = code, $3 = clé (aussi X-Request-Id), $4 = résumé
  local token="" body out code state
  if [ -r "$NOTIFY_TOKEN_FILE" ]; then IFS= read -r token <"$NOTIFY_TOKEN_FILE" || true; fi
  token=${token%$'\r'}
  if [[ ${#token} -lt 32 || ${#token} -gt 256 || $token == *[![:graph:]]* || $token == *[\"\\]* ]]; then
    echo "jeton Notify absent ou invalide : $NOTIFY_TOKEN_FILE" >&2; return 1
  fi
  body=$(jq -cn --arg s "$1" --arg c "$2" --arg k "$3" --arg t "$4" '{severity:$s,code:$c,summary:$t,dedup_key:$k}')
  out=$(curl -sS -w '\n%{http_code}' -m 15 -K - <<CFG
url = "${NOTIFY_URL%/}/v1/alerts"
header = "Authorization: Bearer ${token}"
header = "Content-Type: application/json"
header = "X-Request-Id: $3"
data = $(jq -cn --arg b "$body" '$b')
CFG
  ) || { echo "envoi Notify impossible (réseau)" >&2; return 1; }
  code=${out##*$'\n'}; state=$(jq -r '.state // empty' <<<"${out%$'\n'*}" 2>/dev/null || true)
  case "$code:$state" in
    202:sent|200:suppressed) return 0 ;;
    400:*|413:*) echo "alerte refusée par Notify : HTTP $code" >&2; return 2 ;;
    *) echo "envoi Notify refusé : HTTP $code" >&2; return 1 ;;
  esac
}

# Notify limite le résumé à 500 caractères : un message long part en plusieurs alertes, rien n'est coupé entre les lignes.
send_notify() { # $1 = sévérité, $2 = code, $3 = identifiant, $4 = texte
  local i=0 part
  while IFS= read -r part; do
    i=$((i + 1))
    post_alert "$1" "$2" "$3:$i" "$(jq -r . <<<"$part")" || return $?
  done < <(jq -cn --arg t "$4" 'reduce ($t | split("\n")[] | .[0:500]) as $l ([];
      if length > 0 and ((.[-1] + "\n" + $l) | length) <= 500 then .[-1] += "\n" + $l else . + [$l] end)
    | .[] | select(test("\\S"))')
}

event_id() { # $1 = texte ; unique par événement, stable d'un essai à l'autre
  local host=${HOST_LABEL//[^A-Za-z0-9_.-]/-} sum
  sum=$(printf '%s' "$1" | sha256sum)
  printf '%s:%s:%s' "${host:0:40}" "$(date +%s)" "${sum:0:16}"
}

deliver() { # $1 = sévérité, $2 = code, $3 = identifiant, $4 = texte
  if [ "$CHANNEL" = notify ]; then send_notify "$@"; else send_waha "$4"; fi
}

enqueue() { # $1 = sévérité, $2 = code, $3 = texte
  if [ "$DRY" = 1 ]; then printf '[dry-run] %s\n' "$3"; return 0; fi
  local id json
  id=$(event_id "$3")
  json=$(jq -cn --arg s "$1" --arg c "$2" --arg i "$id" --arg t "$3" '{severity:$s,code:$c,id:$i,text:$t}')
  if printf '%s\n' "$json" >"$OUTBOX/.new" && mv -f "$OUTBOX/.new" "$OUTBOX/$(date +%s%N).json"; then return 0; fi
  # Disque plein : envoi direct ; en cas d'échec le script s'arrête et l'état reste à rejouer.
  echo "file d'attente non inscriptible, envoi direct" >&2
  deliver "$1" "$2" "$id" "$3"
}

flush() { # envoie la file dans l'ordre ; s'arrête au premier échec temporaire
  local f rc sent=0
  [ "$DRY" = 0 ] || return 0
  for f in "$OUTBOX"/*.json; do
    [ -e "$f" ] || break
    [ "$sent" -lt "$SEND_MAX_PER_RUN" ] || { echo "suite de la file au prochain passage"; break; }
    rc=0
    deliver "$(jq -r .severity "$f")" "$(jq -r .code "$f")" "$(jq -r .id "$f")" "$(jq -r .text "$f")" || rc=$?
    case "$rc" in
      0) rm -f "$f"; sent=$((sent + 1)) ;;
      2) mkdir -p "$OUTBOX/rejected"; mv -f "$f" "$OUTBOX/rejected/" ;;
      *) echo "alerte conservée, nouvel essai au prochain passage" >&2; return 1 ;;
    esac
  done
  [ "$sent" = 0 ] || echo "notification(s) envoyée(s) : $sent"
}

if [ "$MODE" = test ]; then
  text="🩺 ${B}vps-health${B} · ${HOST_LABEL}
✅ Message de test
🕒 ${now}

Seuils surveillés :
💾 Disque ≥ ${DISK_PCT_MAX} %
🧠 Swap ≥ ${SWAP_MB_MAX} Mo
🔥 CPU ≥ ${CPU_PCT_MAX} % pendant ${CPU_PASSES} passages
🐳 Conteneurs arrêtés ou unhealthy"
  if [ "$DRY" = 1 ]; then printf '[dry-run] %s\n' "$text"; exit 0; fi
  deliver warning host_test "$(event_id "$text")" "$text" || exit 1
  echo "message de test envoyé"; exit 0
fi

# ---------------------------------------------------------------- persistance
# Une ligne par élément : catégorie|identifiant|empreinte. Aucune clé ni aucun contenu n'est affiché.
item() { # $1 = catégorie, $2 = identifiant, $3 = empreinte
  local id=${2//[^[:print:]]/?}
  printf '%s|%s|%s\n' "$1" "${id//|/?}" "$3"
}
digest() { local s; s=$(printf '%s' "$1" | sha256sum); printf '%s' "${s%% *}"; }

fp() { # $1 = catégorie, $2 = chemin ; lien et contenu (1 Mio au plus, fichiers ordinaires seulement)
  local p=$2 h="" s
  [ -e "$p" ] || [ -L "$p" ] || return 0
  if [ -L "$p" ]; then h="lien:$(digest "$(readlink "$p")")"; fi
  if [ -f "$p" ]; then
    s=$(head -c 1048576 "$p" 2>/dev/null | sha256sum) || s="illisible"
    h+=":$(stat -Lc '%a:%u:%s' "$p" 2>/dev/null || echo '?'):${s%% *}"
  fi
  item "$1" "$p" "$h"
}

tree() { # $1 = catégorie, puis les fichiers ou répertoires
  local category=$1 root p; shift
  for root; do
    # Une racine remplacée par un lien est signalée, jamais parcourue : un compte sans droits
    # ne doit pas pouvoir envoyer le contrôle sur tout le disque.
    if [ -L "$root" ]; then fp "$category" "$root"; continue; fi
    [ -e "$root" ] || continue
    while IFS= read -r -d '' p; do fp "$category" "$p"; done \
      < <(find "$root" -maxdepth 4 \( -type f -o -type l \) -print0 2>/dev/null | head -z -n 2000)
  done
}

# Unités livrées par les paquets : ignorées tant qu'elles sont identiques au manifeste dpkg,
# pour qu'une mise à jour automatique ne déclenche rien. Sans dpkg, tout est suivi.
vendor_units() {
  local sum path p target
  local -A pkg=()
  while read -r sum path; do pkg["${path#usr/}"]=$sum; done \
    < <(grep -shE '  (usr/)?lib/systemd/' /var/lib/dpkg/info/*.md5sums || true)
  while IFS=' ' read -r -d '' sum path; do
    [ "${pkg[${path#/usr/}]:-}" = "$sum" ] || fp systemd "$path"
  done < <(find /usr/lib/systemd/system /usr/lib/systemd/user -type f -print0 2>/dev/null | xargs -0 -r md5sum -z 2>/dev/null)
  while IFS= read -r -d '' p; do
    target=$(readlink -f "$p" || true)
    [[ $target == /usr/lib/systemd/* || $target == /dev/null ]] || fp systemd "$p"
  done < <(find /usr/lib/systemd/system /usr/lib/systemd/user -type l -print0 2>/dev/null)
}

snapshot() {
  local name line home shadow=/etc/shadow
  local -A homes=()
  [ -r "$shadow" ] || shadow=/dev/null
  while IFS=$'\t' read -r name line; do item compte "$name" "$(digest "$line")"; done \
    < <(awk -F: -v s="$shadow" 'FILENAME==s{h[$1]=$0;next}{print $1 "\t" $0 "|" h[$1]}' "$shadow" /etc/passwd)
  while IFS= read -r line; do item groupe "${line%%:*}" "$(digest "$line")"; done </etc/group
  while IFS=: read -r _ _ _ _ _ home _; do
    if [ -n "$home" ] && [ "$home" != / ]; then homes["$home"]=1; fi
  done </etc/passwd
  for home in "${!homes[@]}"; do
    fp cles_ssh "$home/.ssh/authorized_keys"; fp cles_ssh "$home/.ssh/authorized_keys2"
    tree systemd "$home/.config/systemd/user" "$home/.local/share/systemd/user"
  done
  tree config_ssh /etc/ssh/sshd_config /etc/ssh/sshd_config.d /etc/ssh/authorized_keys /etc/ssh/authorized_keys.d
  tree sudoers /etc/sudoers /etc/sudoers.d
  tree cron /etc/crontab /etc/anacrontab /etc/cron.d /etc/cron.hourly /etc/cron.daily /etc/cron.weekly \
    /etc/cron.monthly /var/spool/cron /var/spool/at
  tree systemd /etc/systemd /usr/local/lib/systemd
  vendor_units
  tree demarrage /etc/ld.so.preload /etc/rc.local
  # Ports en écoute : hors boucle locale par défaut ; en UDP, les ports éphémères sont ignorés.
  if command -v ss >/dev/null; then
    { ss -H -lntu 2>/dev/null || echo "ports illisibles (ss)" >&2; } | awk -v lo="$PERSIST_LOOPBACK" '
      { n = split($5, a, ":"); port = a[n]; addr = substr($5, 1, length($5) - length(port) - 1)
        if (lo != 1 && (addr ~ /^127\./ || addr == "[::1]" || addr ~ /%lo$/)) next
        if ($1 == "udp" && port + 0 >= 32768) next
        print "port|" $1 "/" port "@" addr "|-" }'
  fi
  if [ "$PERSIST_MODULES" = 1 ] && [ -r "$PROC_ROOT/modules" ]; then
    awk '{print "module|" $1 "|-"}' "$PROC_ROOT/modules"
  fi
}

take_snapshot() { # -> $TMP/current
  snapshot >"$TMP/all"
  IGNORE="$PERSIST_IGNORE" awk -F'|' 'ENVIRON["IGNORE"] == "" || $2 !~ ENVIRON["IGNORE"]' "$TMP/all" | sort -u >"$TMP/current"
}

# Écarts : signe|catégorie|identifiant|empreinte. Un port ou un module qui disparaît n'est pas signalé.
changes() { # $1 = référence, $2 = état actuel
  awk -F'|' -v base="$1" '
    FILENAME == base { b[$1 "|" $2] = $3; next }
    { k = $1 "|" $2; seen[k] = 1
      if (!(k in b)) print "+|" k "|" $3; else if (b[k] != $3) print "~|" k "|" $3 }
    END { for (k in b) if (!(k in seen) && k !~ /^(port|module)\|/) print "-|" k "|" b[k] }' "$1" "$2" | sort
}

describe() { # lit des écarts, au plus 15 lignes
  awk -F'|' 'NR <= 15 { s = $1 == "+" ? "ajouté" : $1 == "-" ? "supprimé" : "modifié"; print s " · " $2 " : " $3 }
    END { if (NR > 15) print "… et " NR - 15 " autre(s), voir check.sh --diff" }'
}

BASELINE="${STATE_FILE}.baseline"; ALERTED="${STATE_FILE}.persist"

if [ "$MODE" = diff ]; then
  [ -f "$BASELINE" ] || { echo "aucune référence : vérifier le serveur puis lancer check.sh --accept"; exit 0; }
  take_snapshot; changes "$BASELINE" "$TMP/current" >"$TMP/changes"
  if [ -s "$TMP/changes" ]; then awk -F'|' '{print $1 " " $2 " : " $3}' "$TMP/changes"; else echo "aucun écart avec la référence"; fi
  exit 0
fi

if [ "$MODE" = accept ]; then
  [ -z "$SIM" ] || { echo "--accept est incompatible avec --simulate" >&2; exit 2; }
  take_snapshot
  old="$BASELINE"; [ -f "$old" ] || old=/dev/null
  changes "$old" "$TMP/current" >"$TMP/changes"
  if [ -f "$BASELINE" ] && [ ! -s "$TMP/changes" ]; then echo "référence déjà à jour"; rm -f "$ALERTED"; flush; exit; fi
  total=$(wc -l <"$TMP/current")
  if [ -f "$BASELINE" ]; then detail=$'\n'"$(describe <"$TMP/changes")"; else detail=$'\n'"Première référence."; fi
  if [ "$DRY" = 1 ]; then echo "[dry-run] référence non écrite (${total} éléments)${detail}"; exit 0; fi
  enqueue warning host_baseline "🔏 ${B}Référence de persistance acceptée${B} · ${HOST_LABEL}
🕒 ${now}
${total} éléments suivis.${detail}"
  mv -f "$TMP/current" "$BASELINE"; rm -f "$ALERTED"
  echo "référence enregistrée : ${total} éléments"
  flush; exit
fi

# ---------------------------------------------------------------- mesures (lecture seule)
disk_pct=$(df --output=pcent "$DISK_PATH" | tail -1 | tr -dc '0-9')
disk_free=$(df -h --output=avail "$DISK_PATH" | tail -1 | tr -d ' ')
swap_mb=$(awk '/SwapTotal/{t=$2}/SwapFree/{f=$2}END{print int((t-f)/1024)}' "$PROC_ROOT/meminfo")
declare -A bad_containers=()
while IFS='|' read -r name policy status health; do
  name=${name#/}
  [ -n "$name" ] || continue
  [ "$policy" = unless-stopped ] || [ "$policy" = always ] || continue
  if [ "$status" != running ]; then bad_containers["$name"]="$status"
  elif [ "$health" = unhealthy ]; then bad_containers["$name"]="unhealthy"; fi
done < <(docker ps -aq 2>/dev/null | xargs -r docker inspect --format '{{.Name}}|{{.HostConfig.RestartPolicy.Name}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}' 2>/dev/null || true)

# CPU : moyenne depuis le passage précédent ; l'alerte exige CPU_PASSES passages consécutifs au-dessus du seuil.
CPU_STATE="${STATE_FILE}.cpu"
prev_total=0; prev_idle=0; prev_at=0; cpu_count=0; cpu_pct=0
if [ -f "$CPU_STATE" ]; then read -r prev_total prev_idle prev_at cpu_count cpu_pct <"$CPU_STATE" || true; fi
read -r total idle < <(awk '/^cpu /{t=0; for(i=2;i<=9;i++) t+=$i; printf "%.0f %.0f\n", t, $5+$6}' "$PROC_ROOT/stat")
at=$(date +%s); sampled=0
if [ $((at - prev_at)) -ge "$CPU_MIN_INTERVAL_S" ]; then
  sampled=1
  if [ "$prev_total" -gt 0 ] && [ "$total" -gt "$prev_total" ] && [ "$idle" -ge "$prev_idle" ]; then
    cpu_pct=$((100 * ((total - prev_total) - (idle - prev_idle)) / (total - prev_total)))
    if [ "$cpu_pct" -ge "$CPU_PCT_MAX" ]; then cpu_count=$((cpu_count + 1)); else cpu_count=0; fi
  else cpu_count=0; cpu_pct=0; fi
fi

if [ -n "$SIM" ]; then
  IFS=',' read -ra kv <<<"$SIM"
  for pair in "${kv[@]}"; do
    case "$pair" in
      disk=*) disk_pct=${pair#disk=} ;;
      swap=*) swap_mb=${pair#swap=} ;;
      cpu=*) cpu_pct=${pair#cpu=}; cpu_count=0; [ "$cpu_pct" -lt "$CPU_PCT_MAX" ] || cpu_count=$CPU_PASSES ;;
      container=*) bad_containers["${pair#container=}"]="simulé" ;;
      none) disk_pct=0; swap_mb=0; cpu_pct=0; cpu_count=0; bad_containers=() ;;
    esac
  done
fi

# Nom du processus le plus actif sur 2 secondes, sans ses arguments.
proc_ticks() {
  cat "$PROC_ROOT"/[0-9]*/stat 2>/dev/null | awk '{
    a = index($0, "("); if (!a) next
    for (b = length($0); b > a && substr($0, b, 1) != ")"; b--);
    split(substr($0, b + 2), f, " ")
    name = substr($0, a + 1, b - a - 1); gsub(/[^A-Za-z0-9._:\/+-]/, "_", name)
    print $1, f[12] + f[13], name }' || true
}
top_process() {
  proc_ticks >"$TMP/ticks"; sleep 2
  proc_ticks | awk -v hz="$(getconf CLK_TCK 2>/dev/null || echo 100)" '
    NR == FNR { t[$1] = $2; next }
    { d = $2 - t[$1]; if (d > max) { max = d; name = $3 } }
    END { if (name != "") printf "%s (%d %% d\47un cœur)", name, max * 100 / (hz * 2) }' "$TMP/ticks" -
}

# ---------------------------------------------------------------- incidents de ressources
# Une clé par incident (sans la valeur, pour ne pas renvoyer à chaque variation).
icon() { case "$1" in disk) printf '💾' ;; swap) printf '🧠' ;; cpu) printf '🔥' ;; container:*) printf '🐳' ;; *) printf '•' ;; esac; }
label() { case "$1" in disk) printf 'Disque %s' "$DISK_PATH" ;; swap) printf 'Swap' ;; cpu) printf 'CPU' ;; container:*) printf 'Conteneur %s' "${1#container:}" ;; *) printf '%s' "$1" ;; esac; }
declare -A detail=()
[ "$disk_pct" -ge "$DISK_PCT_MAX" ] && detail[disk]="${disk_pct} % utilisés (${disk_free} libres, seuil ${DISK_PCT_MAX} %)"
[ "$swap_mb" -ge "$SWAP_MB_MAX" ] && detail[swap]="${swap_mb} Mo utilisés (seuil ${SWAP_MB_MAX} Mo)"
for c in "${!bad_containers[@]}"; do detail["container:$c"]="${bad_containers[$c]}"; done
current=""
[ "$cpu_count" -ge "$CPU_PASSES" ] && detail[cpu]="${cpu_pct} % depuis ${cpu_count} passages (seuil ${CPU_PCT_MAX} %)"
[ "${#detail[@]}" -gt 0 ] && current=$(printf '%s\n' "${!detail[@]}" | sort)
previous=""; [ -f "$STATE_FILE" ] && previous=$(sort "$STATE_FILE")
new=$(comm -13 <(printf '%s\n' "$previous") <(printf '%s\n' "$current") | sed '/^$/d')
resolved=$(comm -23 <(printf '%s\n' "$previous") <(printf '%s\n' "$current") | sed '/^$/d')

if [ -z "$new" ] && [ -z "$resolved" ]; then
  echo "aucun changement (alertes actives : $(printf '%s' "${current:-aucune}" | tr '\n' ' '))"
else
  if grep -qx cpu <<<"$new"; then
    top=$(top_process); [ -z "$top" ] || detail[cpu]+=" ; en tête : $top"
  fi
  if [ -n "$new" ]; then msg="🚨 ${B}ALERTE${B} · ${HOST_LABEL}"; else msg="✅ ${B}Retour à la normale${B} · ${HOST_LABEL}"; fi
  msg+=$'\n'"🕒 ${now}"
  if [ -n "$new" ]; then
    msg+=$'\n\n'"Nouveau :"
    while read -r k; do [ -n "$k" ] && msg+=$'\n'"$(icon "$k") $(label "$k") : ${detail[$k]}"; done <<<"$new"
  fi
  if [ -n "$resolved" ]; then
    msg+=$'\n\n'"Résolu :"
    while read -r k; do [ -n "$k" ] && msg+=$'\n'"$(icon "$k") $(label "$k") ✔"; done <<<"$resolved"
  fi
  still=$(comm -12 <(printf '%s\n' "$previous") <(printf '%s\n' "$current") | sed '/^$/d')
  if [ -n "$still" ]; then
    msg+=$'\n\n'"Toujours en cours :"
    while read -r k; do [ -n "$k" ] && msg+=$'\n'"$(icon "$k") $(label "$k") : ${detail[$k]:-}"; done <<<"$still"
  fi
  [ -n "$SIM" ] && msg+=$'\n\n'"${I}(simulation, pas une mesure réelle)${I}"
  if [ -n "$new" ]; then enqueue warning host_alert "$msg"; else enqueue warning host_recovered "$msg"; fi
  if [ "$DRY" = 0 ]; then
    { tmp=$(mktemp "${STATE_FILE}.XXXXXX") && printf '%s\n' "$current" | sed '/^$/d' >"$tmp" && mv -f "$tmp" "$STATE_FILE"; } \
      || echo "état non écrit : $STATE_FILE" >&2
    echo "alerte en file ; nouvelles : $(printf '%s' "$new" | tr '\n' ' ') ; résolues : $(printf '%s' "$resolved" | tr '\n' ' ')"
  fi
fi
if [ "$DRY" = 0 ] && [ "$sampled" = 1 ]; then printf '%s %s %s %s %s\n' "$total" "$idle" "$at" "$cpu_count" "$cpu_pct" >"$CPU_STATE" || true; fi

# ---------------------------------------------------------------- écarts de persistance
if [ "$PERSIST_CHECK" = 1 ] && [ -z "$SIM" ]; then
  if [ ! -f "$BASELINE" ]; then
    # Jamais de référence créée en silence : rappel quotidien tant que personne n'a lancé --accept.
    if [ ! -f "$ALERTED" ] || [ -n "$(find "$ALERTED" -mmin +1440)" ]; then
      enqueue warning host_no_baseline "🔏 ${B}Persistance non surveillée${B} · ${HOST_LABEL}
🕒 ${now}
Aucune référence. Vérifier le serveur puis lancer : sudo /opt/vps-health/check.sh --accept"
      [ "$DRY" = 1 ] || : >"$ALERTED" || true
    fi
  else
    take_snapshot
    changes "$BASELINE" "$TMP/current" >"$TMP/changes"
    reported="$ALERTED"; [ -f "$reported" ] || reported=/dev/null
    comm -23 "$TMP/changes" <(sort "$reported") >"$TMP/new"
    if [ -s "$TMP/new" ]; then
      echo "persistance : écarts avec la référence"; awk -F'|' '{print $1 " " $2 " : " $3}' "$TMP/new"
      enqueue critical host_change "🚨 ${B}Persistance modifiée${B} · ${HOST_LABEL}
🕒 ${now}
$(describe <"$TMP/new")
Écarts avec la référence : $(wc -l <"$TMP/changes"). Après vérification : sudo /opt/vps-health/check.sh --accept"
    elif [ ! -s "$TMP/changes" ] && [ -s "$reported" ]; then
      enqueue warning host_recovered "✅ ${B}Persistance revenue à la référence${B} · ${HOST_LABEL}
🕒 ${now}"
    fi
    [ "$DRY" = 1 ] || cp "$TMP/changes" "$ALERTED" || true
  fi
fi

flush
