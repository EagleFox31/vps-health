# vps-health

Supervision légère d'un serveur Linux. Un timer systemd lance `check.sh` toutes les 15 minutes ;
un message part à l'entrée en alerte et un autre au retour à la normale, jamais entre les deux.
Aucune dépendance au-delà de `bash`, `curl`, `jq` et systemd.

Deux canaux, au choix par configuration (`CHANNEL`) :

- `waha` (défaut) : WhatsApp via [WAHA](https://waha.devlike.pro/) ;
- `notify` : API d'alertes `POST /v1/alerts` de Trigenys Notify.

## Contrôles

- disque (`/` par défaut) et swap au-dessus d'un seuil ;
- conteneurs Docker à politique `unless-stopped`/`always` arrêtés ou `unhealthy` ;
- CPU au-dessus d'un seuil sur trois passages consécutifs, avec le nom du processus le plus actif
  (jamais ses arguments) ;
- persistance : écart avec une référence acceptée par l'administrateur, portant sur les clés SSH
  autorisées et la configuration SSH, les comptes et groupes, sudoers, les tâches cron et at, les unités
  et minuteries systemd (système et utilisateur), `ld.so.preload`, `rc.local`, les ports en écoute et,
  en option, les modules du noyau.

Les messages nomment le fichier, le compte ou le port qui a changé. Ils ne contiennent ni clé ni
contenu de fichier, et l'état local ne garde que des empreintes.

## Installation

Canal Notify :

```bash
git clone https://github.com/EagleFox31/vps-health.git /tmp/vps-health
cd /tmp/vps-health
sudo VPS_HEALTH_CHANNEL=notify VPS_HEALTH_NOTIFY_URL=https://notify.example.org ./install.sh
```

Le jeton d'appelant est lu dans `/etc/vps-health.token` (root, 0600, une ligne, 32 à 256 caractères).
L'installeur ne le crée pas : il doit être déposé par l'outil qui gère vos secrets. Sans lui, les
alertes restent en file et partent dès qu'il est là. Demander à Notify un appelant limité aux alertes
(déclaré sans aucun produit).

Canal WAHA :

```bash
sudo VPS_HEALTH_RECIPIENT=2376XXXXXXXX WAHA_ENV=/chemin/vers/waha/.env ./install.sh
```

La clé d'API WAHA est lue dans le `.env` de WAHA (`WAHA_API_KEY=`) et recopiée dans
`/etc/vps-health.env`. Ni la clé ni le jeton n'apparaissent sur la ligne de commande ou dans les journaux.

`install.sh` est idempotent : il copie les fichiers dans `/opt/vps-health`, pose les unités systemd,
crée `/etc/vps-health.env` (root, 0600) uniquement s'il n'existe pas, puis active le timer. Une relance
sans changement n'écrit rien (`aucun changement (convergé)`).

### Référence de persistance

Rien n'est considéré comme normal tant que vous ne l'avez pas dit. Après l'installation, vérifier le
serveur puis enregistrer son état :

```bash
sudo /opt/vps-health/check.sh --accept   # enregistre la référence, et l'annonce par le canal
sudo /opt/vps-health/check.sh --diff     # écarts avec la référence, sans rien modifier
```

Sans référence, un rappel part une fois par jour. Après une maintenance, relire `--diff` puis relancer
`--accept`. La référence n'est jamais mise à jour automatiquement.

## Configuration (`/etc/vps-health.env`)

| Clé | Défaut | Rôle |
|---|---|---|
| `CHANNEL` | `waha` | `waha` ou `notify` |
| `NOTIFY_URL` | — | URL de Notify, HTTPS (HTTP accepté en boucle locale seulement) |
| `NOTIFY_TOKEN_FILE` | `/etc/vps-health.token` | Fichier du jeton d'appelant |
| `WAHA_URL` | `http://127.0.0.1:3000` | URL de l'API WAHA |
| `WAHA_SESSION` | `default` | Session WAHA utilisée pour l'envoi |
| `WAHA_API_KEY` | — | Clé d'API (canal `waha`) |
| `RECIPIENT` | — | Numéro destinataire, chiffres seulement (canal `waha`) |
| `DISK_PCT_MAX` | `85` | Seuil disque en % |
| `SWAP_MB_MAX` | `1536` | Seuil swap en Mo |
| `DISK_PATH` | `/` | Point de montage surveillé |
| `CPU_PCT_MAX` | `80` | Seuil CPU en % de la machine entière |
| `CPU_PASSES` | `3` | Passages consécutifs avant l'alerte |
| `CPU_MIN_INTERVAL_S` | `600` | Écart minimal entre deux mesures CPU |
| `PERSIST_CHECK` | `1` | `0` désactive le contrôle de persistance |
| `PERSIST_MODULES` | `0` | `1` suit aussi les modules du noyau |
| `PERSIST_LOOPBACK` | `0` | `1` suit aussi les ports en boucle locale |
| `PERSIST_IGNORE` | — | Expression régulière étendue sur le chemin, le compte ou le port à ignorer |
| `SEND_MAX_PER_RUN` | `10` | Messages envoyés au plus par passage |
| `HOST_LABEL` | `hostname` | Libellé dans les messages |
| `STATE_FILE` | `/var/lib/vps-health/state` | État ; la référence, la file et l'état CPU portent le même préfixe |

Le fichier est lu comme du shell : mettre entre apostrophes une valeur qui contient `|`, des espaces
ou des parenthèses.

## Envoi

Un message est d'abord écrit dans une file (`<STATE_FILE>.outbox/`), puis envoyé dans l'ordre. En cas
d'échec, le service sort en erreur et le message repart au passage suivant ; côté Notify, chaque essai
garde le même `X-Request-Id`. Un message que Notify refuse comme invalide (400, 413) est mis de côté dans
`outbox/rejected/`. Un message long part en plusieurs alertes de 500 caractères au plus.

## Essais

```bash
sudo /opt/vps-health/check.sh --test                       # message de test réel
sudo /opt/vps-health/check.sh --dry-run                    # mesure sans envoi ni écriture d'état
sudo /opt/vps-health/check.sh --simulate disk=90,swap=2000 # alerte simulée (état séparé)
sudo /opt/vps-health/check.sh --simulate none              # retour à la normale simulé
```

Développement : `tests/docker.sh` lance shellcheck et les tests dans un conteneur jetable, avec un faux
serveur HTTP local ; `tests/systemd.sh` éprouve le service durci sur un runner CI jetable.

## Mise à jour et retour arrière

Mise à jour : relancer `install.sh` depuis une copie à jour. La configuration et l'état sont conservés.
Une installation existante reste sur WAHA ; elle reçoit un rappel tant qu'aucune référence n'est
acceptée. Pour passer à Notify, relancer avec `VPS_HEALTH_CHANNEL=notify` et `VPS_HEALTH_NOTIFY_URL` :
seules ces deux lignes changent, l'ancienne configuration est copiée dans `/etc/vps-health.env.bak`.
`VPS_HEALTH_CHANNEL=waha` revient en arrière. Pour revenir à une version précédente, relancer
l'`install.sh` de cette version.

## Exploitation

```bash
systemctl list-timers vps-health.timer
journalctl -u vps-health.service -n 20
sudo /opt/vps-health/install.sh --uninstall           # retire les unités, garde /opt, config, jeton et état
sudo /opt/vps-health/install.sh --uninstall --purge   # supprime tout
```

Le service tourne avec `MemoryMax=64M`, `CPUQuota=20%`, `ProtectSystem=strict`, `ProtectHome=read-only`
et une seule capacité (`CAP_DAC_READ_SEARCH`, lecture des fichiers des autres comptes).

## Alertes attendues sans incident

- Installation ou mise à jour d'un paquet : nouveaux comptes, groupes, unités, liens d'activation ou
  tâches cron. Les unités identiques au contenu de leur paquet sont ignorées.
- Mise à jour d'un snap : les unités de montage changent dans `/etc/systemd/system`.
- Tâche de CI ou d'administration qui ouvre un port hors boucle locale, ou compilation qui occupe le CPU
  plus de 30 à 45 minutes.

## Limites

C'est un filet d'alerte, pas une preuve : il compare des états toutes les 15 minutes. Un changement
annulé entre deux passages n'est pas vu ; les fichiers de démarrage des shells, PAM et udev ne sont pas suivis ; et un
attaquant devenu root peut le désactiver ou réécrire sa référence. Pour une trace horodatée, utiliser
auditd avec export hors du serveur.

## Licence

MIT.
