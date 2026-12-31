#!/usr/bin/env bash
# Installation idempotente de vps-health. Relancer sans changement = aucune écriture.
# Env, canal WAHA (défaut) : VPS_HEALTH_RECIPIENT (chiffres) et WAHA_ENV (chemin du .env de WAHA,
#   source de la clé d'API, jamais affichée), requis seulement à la création de la config.
# Env, canal Notify : VPS_HEALTH_CHANNEL=notify et VPS_HEALTH_NOTIFY_URL=https://… ; le jeton est déposé
#   à part dans /etc/vps-health.token. Sur une config existante, seules ces lignes sont modifiées.
# Usage : sudo -E ./install.sh [--uninstall [--purge]]
set -euo pipefail
SRC=$(cd "$(dirname "$0")" && pwd); DEST=/opt/vps-health; CONF=/etc/vps-health.env; STATE=/var/lib/vps-health
TOKEN=/etc/vps-health.token
[ "$(id -u)" = 0 ] || { echo "lancer avec sudo" >&2; exit 2; }
if [ "${1:-}" = --uninstall ]; then
  systemctl disable --now vps-health.timer 2>/dev/null || true
  rm -f /etc/systemd/system/vps-health.service /etc/systemd/system/vps-health.timer; systemctl daemon-reload
  if [ "${2:-}" = --purge ]; then
    rm -rf "$DEST" "$STATE"; rm -f "$CONF" "$CONF.bak" "$TOKEN"
    echo "unités, programme, config, jeton et état supprimés"; exit 0
  fi
  echo "unités retirées ; conservés : $DEST $CONF $TOKEN $STATE (--uninstall --purge pour tout supprimer)"; exit 0
fi
[ -z "${1:-}" ] || { echo "argument inconnu : $1" >&2; exit 2; }
for tool in bash curl jq flock sha256sum md5sum systemctl; do
  command -v "$tool" >/dev/null || { echo "outil requis absent : $tool" >&2; exit 2; }
done
channel=${VPS_HEALTH_CHANNEL:-}
case "$channel" in
  ""|waha) ;;
  notify)
    [[ ${VPS_HEALTH_NOTIFY_URL:-} =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/?$ ]] \
      || { echo "VPS_HEALTH_NOTIFY_URL requis (https://hôte)" >&2; exit 2; } ;;
  *) echo "VPS_HEALTH_CHANNEL inconnu : $channel" >&2; exit 2 ;;
esac

changed=0
put() { # src dest mode
  if [ ! -f "$2" ] || ! cmp -s "$1" "$2"; then install -m "$3" -o root -g root "$1" "$2"; echo "écrit : $2"; changed=1
  elif [ "$(stat -c %a "$2")" != "$3" ]; then chmod "$3" "$2"; echo "droits : $2"; changed=1; fi
}
set_conf() { # clé valeur ; ne touche qu'à cette ligne, sauvegarde l'ancienne config avant la première écriture
  if grep -qxF "$1=$2" "$CONF"; then return 0; fi
  if [ "${backed_up:-0}" = 0 ]; then cp -p "$CONF" "$CONF.bak"; backed_up=1; fi
  if grep -q "^$1=" "$CONF"; then sed -i "s|^$1=.*|$1=$2|" "$CONF"; else
    [ -z "$(tail -c1 "$CONF")" ] || echo >>"$CONF"
    echo "$1=$2" >>"$CONF"
  fi
  echo "config : $1 mis à jour"; changed=1
}

# La config est vérifiée avant toute écriture.
if [ ! -f "$CONF" ] && [ "$channel" != notify ]; then
  : "${VPS_HEALTH_RECIPIENT:?VPS_HEALTH_RECIPIENT requis pour créer $CONF}"
  WAHA_ENV="${WAHA_ENV:?WAHA_ENV requis : chemin du .env de WAHA}"
  key=$(grep -E '^WAHA_API_KEY=' "$WAHA_ENV" | head -1 | cut -d= -f2- | tr -d "\"' ")
  [ -n "$key" ] || { echo "WAHA_API_KEY introuvable dans $WAHA_ENV" >&2; exit 2; }
fi

install -d -m 755 "$DEST"; install -d -m 750 "$STATE"
put "$SRC/check.sh" "$DEST/check.sh" 755
put "$SRC/install.sh" "$DEST/install.sh" 755
put "$SRC/vps-health.service" "$DEST/vps-health.service" 644
put "$SRC/vps-health.timer" "$DEST/vps-health.timer" 644
put "$SRC/vps-health.service" /etc/systemd/system/vps-health.service 644
put "$SRC/vps-health.timer" /etc/systemd/system/vps-health.timer 644
if [ ! -f "$CONF" ]; then
  umask 077
  {
    echo "# vps-health : fichier privé (root:root 0600), jamais versionné"
    if [ "$channel" = notify ]; then
      printf 'CHANNEL=notify\nNOTIFY_URL=%s\n' "$VPS_HEALTH_NOTIFY_URL"
    else
      printf 'WAHA_URL=http://127.0.0.1:3000\nWAHA_SESSION=%s\nWAHA_API_KEY=%s\nRECIPIENT=%s\n' \
        "${WAHA_SESSION:-default}" "$key" "$VPS_HEALTH_RECIPIENT"
    fi
    printf 'DISK_PCT_MAX=85\nSWAP_MB_MAX=1536\nHOST_LABEL=%s\n' "$(hostname)"
  } >"$CONF"
  chmod 600 "$CONF"; echo "écrit : $CONF (0600)"; changed=1
elif [ "$channel" = notify ]; then
  set_conf CHANNEL notify; set_conf NOTIFY_URL "$VPS_HEALTH_NOTIFY_URL"
elif [ "$channel" = waha ] && grep -q '^CHANNEL=' "$CONF"; then
  set_conf CHANNEL waha
fi
[ "$changed" = 1 ] && systemctl daemon-reload
if ! systemctl is-enabled -q vps-health.timer 2>/dev/null || ! systemctl is-active -q vps-health.timer; then
  systemctl enable --now vps-health.timer; echo "timer activé"; changed=1
fi
if grep -qx 'CHANNEL=notify' "$CONF" && [ ! -s "$TOKEN" ]; then
  echo "attention : jeton absent ($TOKEN) ; les alertes restent en file jusqu'à son dépôt"
fi
[ -f "$STATE/state.baseline" ] || echo "à faire après vérification du serveur : sudo $DEST/check.sh --accept"
if [ "$changed" = 1 ]; then echo "install.sh : modifications appliquées"; else echo "install.sh : aucun changement (convergé)"; fi
