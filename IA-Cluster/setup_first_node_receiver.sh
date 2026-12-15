#!/usr/bin/env bash
# ==============================================================================
#  INFORMATIONS SUR LE SCRIPT
# ==============================================================================
#  Nom                 : setup_first_node_receiver.sh
#  Version             : 1.0.0
#  Date de création    : 2026-10-23
#  Auteur              : Claude Sonnet 5.5 (Anthropic), généré à la demande de
#                        l'utilisateur via claude.ai
#  Mainteneur          : (à renseigner)
#  Outils de développement :
#      - Claude Sonnet 5.5 (Anthropic) via claude.ai : rédaction et itérations du script
#      - GNU Bash 5.2 : contrôle de syntaxe (bash -n) et tests en bac à sable (conteneur)
#      - Python 3 : bibliothèque standard uniquement (http.server, ssl) pour le récepteur
#      - OpenSSL, curl, useradd, tar : outils réels exercés lors des tests
#  Plateforme cible    : Ubuntu (apt, systemd), exécution en root (sudo)
#  Statut des tests    : récepteur testé en bac à sable (HTTP et HTTPS) ; installation du
#                        service systemd et pare-feu à valider sur une machine/VM cible
#
#  Historique des versions :
#      1.0.0 (2026-10-23)  Version initiale : récepteur HTTP(S) des messages envoyés par
#                          l'étape 10 de setup_ia_cluster_user.sh (service systemd durci,
#                          jeton Bearer, TLS, filtrage réseau, registre des nœuds).
# ==============================================================================
#
# setup_first_node_receiver.sh
# Configure le PREMIER NŒUD (FIRST_NODE) du cluster pour RECEVOIR les messages de connexion
# envoyés par les autres nœuds (POST JSON) à la fin de setup_ia_cluster_user.sh.
#
# Ce que le script installe :
#   - un service systemd "ia-cluster-receiver" (Python 3, bibliothèque standard uniquement)
#     exécuté par un utilisateur système dédié, sans droits, avec durcissement systemd
#   - une authentification par jeton Bearer (généré aléatoirement), comparé en temps constant
#   - HTTPS (certificat auto-signé généré, ou le vôtre) ; HTTP possible mais déconseillé
#   - un filtrage optionnel par réseaux autorisés (application + pare-feu UFW)
#   - la validation stricte des messages (taille, JSON, champs, formats)
#   - le stockage des messages, un registre des nœuds (nodes.json) et un fichier
#     known_hosts_cluster généré à partir des clés d'hôte reçues
#   Les clés publiques reçues sont STOCKÉES, jamais ajoutées automatiquement à
#   authorized_keys : l'ajout reste une décision de l'administrateur.
#
# CHAQUE ÉTAPE :
#   1. décrit l'action à venir et demande confirmation
#        [O]ui (défaut) = exécuter | [n]on = passer | [q]uitter = arrêter
#   2. affiche, après exécution, un RÉSUMÉ : actions et vérifications effectuées,
#        avertissements et problèmes rencontrés
#
# Usage :
#   sudo ./setup_first_node_receiver.sh [-y]
#   sudo RECEIVER_PORT=8443 ALLOWED_NETWORKS=10.0.0.0/24 ./setup_first_node_receiver.sh
#
# Options :
#   -y, --yes               pas de confirmation (mode automatique)
#   -h, --help              affiche cette aide
#   -V, --version           affiche la version du script
#
# Variables d'environnement (valeurs par défaut entre parenthèses) :
#   FIRST_NODE_ADDR         adresse annoncée aux nœuds (IP ou nom) : sert au certificat TLS et
#                           à l'aide finale                     (défaut : IP principale)
#   RECEIVER_PORT           port d'écoute                       (8080)
#   RECEIVER_PATH           chemin de l'API de réception        (/register)
#   RECEIVER_LISTEN         adresse d'écoute                    (0.0.0.0)
#   RECEIVER_TLS=yes|no     chiffrement HTTPS                   (yes)
#   TLS_CERT / TLS_KEY      certificat et clé existants (sinon auto-signé généré)
#   FORCE_NEW_CERT=yes|no   régénérer le certificat auto-signé  (no)
#   EXTRA_SAN               noms/IP supplémentaires du certificat, séparés par des virgules
#   RECEIVER_TOKEN          jeton à utiliser                    (généré si absent)
#   ROTATE_TOKEN=yes|no     générer un nouveau jeton            (no)
#   ALLOWED_NETWORKS        réseaux autorisés, ex. 10.0.0.0/24,192.168.1.0/24 (tous)
#   MAX_BODY                taille maximale d'un message, en octets (65536)

set -Eeuo pipefail

SCRIPT_NAME="setup_first_node_receiver.sh"
SCRIPT_VERSION="1.0.0"
SCRIPT_DATE="2026-10-23"

# ==============================================================================
# CONFIGURATION
# ==============================================================================
FIRST_NODE_ADDR="${FIRST_NODE_ADDR:-}"
RECEIVER_PORT="${RECEIVER_PORT:-8080}"
RECEIVER_PATH="${RECEIVER_PATH:-/register}"
RECEIVER_LISTEN="${RECEIVER_LISTEN:-0.0.0.0}"
RECEIVER_TLS="${RECEIVER_TLS:-yes}"
TLS_CERT="${TLS_CERT:-}"
TLS_KEY="${TLS_KEY:-}"
FORCE_NEW_CERT="${FORCE_NEW_CERT:-no}"
EXTRA_SAN="${EXTRA_SAN:-}"
RECEIVER_TOKEN="${RECEIVER_TOKEN:-}"
ROTATE_TOKEN="${ROTATE_TOKEN:-no}"
ALLOWED_NETWORKS="${ALLOWED_NETWORKS:-}"
MAX_BODY="${MAX_BODY:-65536}"
AUTO_YES="${AUTO_YES:-no}"

SERVICE_NAME="ia-cluster-receiver"
SERVICE_USER="ia-receiver"
APP_DIR="/opt/ia-cluster-receiver"
CONF_DIR="/etc/ia-cluster-receiver"
TLS_DIR="${CONF_DIR}/tls"
DATA_DIR="/var/lib/ia-cluster-receiver"
TOKEN_FILE="${CONF_DIR}/token"
CONF_FILE="${CONF_DIR}/receiver.conf"
UNIT_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
REQUIRED_PKGS=(python3 openssl curl ca-certificates iproute2)
TOTAL_STEPS=9

# --- État global --------------------------------------------------------------
FAILS=0
WARNS=0
STEP_STATE="ok"
STEP_RESULTS=()
STEP_OK=()
STEP_WARN=()
STEP_PROBLEMS=()
ALL_WARN=()
ALL_PROB=()
CURRENT_STEP=""
CURRENT_NAME=""
STEP_START=0
LAST_ERR=""
ADV_ADDR=""
USE_TLS="no"
TOKEN_NEW="no"
SELF_SIGNED="no"

# --- Journalisation (chaque message est aussi mémorisé pour le résumé) ---------
log()   { echo -e "\e[32m[OK]\e[0m   $*";   STEP_OK+=("$*"); }
warn()  { echo -e "\e[33m[!!]\e[0m   $*";   STEP_WARN+=("$*"); WARNS=$((WARNS+1)); }
fail()  { echo -e "\e[31m[FAIL]\e[0m $*";    STEP_PROBLEMS+=("$*"); FAILS=$((FAILS+1)); }
info()  { echo -e "\e[36m[..]\e[0m   $*"; }
die()   { echo -e "\e[31m[ERREUR]\e[0m $*" >&2; STEP_PROBLEMS+=("$*"); FAILS=$((FAILS+1)); exit 1; }

usage() { awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; }

trap 'LAST_ERR="ligne ${LINENO} : ${BASH_COMMAND}"' ERR

# ------------------------------------------------------------------------------
# Résumé d'une étape
# ------------------------------------------------------------------------------
print_step_summary() {   # <num> <nom> [normal|interrupted]
    local num="$1" name="$2" mode="${3:-normal}" item
    local elapsed=$(( SECONDS - STEP_START ))
    local nok=${#STEP_OK[@]} nw=${#STEP_WARN[@]} np=${#STEP_PROBLEMS[@]}
    local color plain

    if [[ "$mode" == "interrupted" ]]; then
        color="\e[1;31m"; plain="INTERROMPUE"
    elif [[ "$STEP_STATE" != "ok" ]]; then
        color="\e[1;33m"; plain="IMPOSSIBLE (${STEP_STATE})"
    elif (( np > 0 )); then
        color="\e[1;31m"; plain="TERMINÉE AVEC DES PROBLÈMES"
    elif (( nw > 0 )); then
        color="\e[1;33m"; plain="TERMINÉE AVEC AVERTISSEMENTS"
    else
        color="\e[1;32m"; plain="RÉUSSIE"
    fi

    echo
    echo -e "\e[1;36m┌─ Résumé de l'étape ${num}/${TOTAL_STEPS} : ${name}\e[0m"
    echo -e "│ Statut : ${color}${plain}\e[0m   (durée : ${elapsed}s)"
    echo "│"
    echo "│ Actions et vérifications effectuées (${nok}) :"
    if (( nok == 0 )); then echo "│     (aucune)"; fi
    if (( nok > 0 )); then for item in "${STEP_OK[@]}"; do echo -e "│     \e[32m✔\e[0m $item"; done; fi
    echo "│"
    echo "│ Avertissements (${nw}) :"
    if (( nw == 0 )); then echo "│     aucun"; fi
    if (( nw > 0 )); then
        for item in "${STEP_WARN[@]}"; do
            echo -e "│     \e[33m⚠\e[0m $item"
            ALL_WARN+=("Étape $num : $item")
        done
    fi
    echo "│"
    echo "│ Problèmes rencontrés (${np}) :"
    if (( np == 0 )); then echo "│     aucun"; fi
    if (( np > 0 )); then
        for item in "${STEP_PROBLEMS[@]}"; do
            echo -e "│     \e[31m✘\e[0m $item"
            ALL_PROB+=("Étape $num : $item")
        done
    fi
    echo -e "\e[1;36m└─────────────────────────────────────────────\e[0m"

    STEP_RESULTS+=("Étape $num – $name : $plain [${nok} action(s)/vérif(s), ${nw} avertissement(s), ${np} problème(s), ${elapsed}s]")
}

on_exit() {
    local rc=$?
    if [[ -n "$CURRENT_STEP" && $rc -ne 0 ]]; then
        if (( ${#STEP_PROBLEMS[@]} == 0 )); then
            STEP_PROBLEMS+=("Arrêt inattendu (code $rc)${LAST_ERR:+ — $LAST_ERR}")
        fi
        print_step_summary "$CURRENT_STEP" "$CURRENT_NAME" "interrupted"
        local r
        echo -e "\n\e[1;31mLe script s'est arrêté pendant l'étape $CURRENT_STEP.\e[0m"
        if (( ${#STEP_RESULTS[@]} > 1 )); then
            echo "Récapitulatif des étapes traitées :"
            for r in "${STEP_RESULTS[@]}"; do echo "  $r"; done
        fi
    fi
    return 0
}
trap on_exit EXIT

# ------------------------------------------------------------------------------
# Arguments
# ------------------------------------------------------------------------------
for arg in "$@"; do
    case "$arg" in
        -y|--yes)     AUTO_YES="yes" ;;
        -h|--help)    usage; exit 0 ;;
        -V|--version) echo "${SCRIPT_NAME} version ${SCRIPT_VERSION} (${SCRIPT_DATE})"; exit 0 ;;
        *)            die "Argument inconnu : $arg (voir --help)" ;;
    esac
done

[[ $EUID -eq 0 ]] || die "Ce script doit être exécuté en root (sudo)."

TTY="/dev/tty"
if [[ "$AUTO_YES" != "yes" ]]; then
    { : < "$TTY"; } 2>/dev/null || die "Aucun terminal interactif disponible. Relancez avec -y pour désactiver les confirmations."
fi

# ------------------------------------------------------------------------------
# Confirmation interactive
# ------------------------------------------------------------------------------
confirm_step() {   # <num> <nom> <description multi-ligne> [required=yes|no]
    local num="$1" name="$2" desc="$3" required="${4:-no}" prompt ans line

    echo
    echo -e "\e[1;34m━━━ Étape ${num}/${TOTAL_STEPS} : ${name} ━━━\e[0m"
    echo -e "\e[1mAction à exécuter :\e[0m"
    while IFS= read -r line; do echo "   $line"; done <<< "$desc"
    echo

    if [[ "$AUTO_YES" == "yes" ]]; then
        info "Mode automatique (-y) : exécution sans confirmation."
        return 0
    fi

    if [[ "$required" == "yes" ]]; then
        prompt="Continuer ? [O]ui / [q]uitter : "
    else
        prompt="Exécuter cette étape ? [O]ui / [n]on (passer) / [q]uitter : "
    fi

    while true; do
        read -r -p "$prompt" ans < "$TTY" || die "Lecture de la réponse impossible."
        ans="${ans,,}"
        case "$ans" in
            ""|o|oui|y|yes) return 0 ;;
            n|non|no)
                if [[ "$required" == "yes" ]]; then
                    echo "Cette étape est obligatoire : répondez O pour continuer ou Q pour quitter."
                else
                    return 1
                fi ;;
            q|quit|quitter)
                echo -e "\n\e[33m[!!]\e[0m   Arrêt demandé par l'utilisateur. Les étapes déjà exécutées ne sont pas annulées."
                exit 0 ;;
            *) echo "Réponse invalide." ;;
        esac
    done
}

run_step() {   # <num> <nom> <description> <fonction> [required]
    local num="$1" name="$2" desc="$3" fn="$4" required="${5:-no}"
    if confirm_step "$num" "$name" "$desc" "$required"; then
        STEP_STATE="ok"; STEP_OK=(); STEP_WARN=(); STEP_PROBLEMS=(); LAST_ERR=""
        CURRENT_STEP="$num"; CURRENT_NAME="$name"; STEP_START=$SECONDS
        "$fn"
        print_step_summary "$num" "$name"
        CURRENT_STEP=""
    else
        echo -e "\e[33m[!!]\e[0m   Étape $num ignorée à votre demande."
        STEP_RESULTS+=("Étape $num – $name : IGNORÉE")
    fi
}

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------
apt_run() {
    DEBIAN_FRONTEND=noninteractive apt-get \
        -o DPkg::Lock::Timeout=300 \
        -o Dpkg::Options::=--force-confold \
        -o Dpkg::Options::=--force-confdef \
        -y "$@"
}

is_ip() { [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ || "$1" == *:* ]]; }

primary_ip() {
    local ip all
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)"
    all="$(hostname -I 2>/dev/null || true)"
    ip="${ip:-${all%% *}}"
    printf '%s' "${ip:-127.0.0.1}"
}

require_dirs() {
    if [[ ! -d "$CONF_DIR" || ! -d "$DATA_DIR" ]] || ! id "$SERVICE_USER" >/dev/null 2>&1; then
        warn "Utilisateur/dossiers du service absents (étape 3 ignorée ?) : action impossible."
        STEP_STATE="étape 3 requise"
        return 1
    fi
}

# ==============================================================================
# ÉTAPE 1 : prérequis et validation de la configuration
# ==============================================================================
step_prereq() {
    log "Exécution avec les droits root confirmée."

    if [[ -r /etc/os-release ]]; then
        . /etc/os-release
        log "Système détecté : ${PRETTY_NAME:-inconnu}"
        [[ "${ID:-}" == "ubuntu" ]] || warn "Ce système n'est pas Ubuntu : le script est prévu pour Ubuntu."
    else
        warn "Impossible de lire /etc/os-release : système non identifié."
    fi

    command -v apt-get >/dev/null   || die "apt-get introuvable : gestionnaire de paquets non supporté."
    command -v systemctl >/dev/null || die "systemd (systemctl) est requis pour installer le service."
    log "apt-get et systemd disponibles."

    # --- Validation des paramètres ---
    if ! [[ "$RECEIVER_PORT" =~ ^[0-9]+$ ]] || (( RECEIVER_PORT < 1 || RECEIVER_PORT > 65535 )); then
        die "RECEIVER_PORT invalide : $RECEIVER_PORT"
    fi
    [[ "$RECEIVER_PATH" =~ ^/[A-Za-z0-9._~/%-]*$ ]] || die "RECEIVER_PATH invalide : $RECEIVER_PATH"
    [[ "$RECEIVER_LISTEN" =~ ^[0-9.]+$ || "$RECEIVER_LISTEN" =~ ^[0-9a-fA-F:]+$ ]] || die "RECEIVER_LISTEN invalide : $RECEIVER_LISTEN"
    [[ "$RECEIVER_TLS" == "yes" || "$RECEIVER_TLS" == "no" ]] || die "RECEIVER_TLS doit valoir yes ou no."
    [[ "$MAX_BODY" =~ ^[0-9]+$ ]] || die "MAX_BODY invalide : $MAX_BODY"
    if [[ -n "$ALLOWED_NETWORKS" ]]; then
        local net
        IFS=',' read -ra _nets <<< "$ALLOWED_NETWORKS"
        for net in "${_nets[@]}"; do
            net="${net// /}"
            [[ "$net" =~ ^[0-9a-fA-F:.]+/[0-9]{1,3}$ ]] || die "ALLOWED_NETWORKS : réseau invalide « $net » (attendu : 10.0.0.0/24)."
        done
    fi
    if [[ -n "$TLS_CERT" || -n "$TLS_KEY" ]]; then
        [[ -f "$TLS_CERT" && -f "$TLS_KEY" ]] || die "TLS_CERT et TLS_KEY doivent désigner deux fichiers existants."
    fi
    log "Paramètres valides : port ${RECEIVER_PORT}, chemin ${RECEIVER_PATH}, écoute ${RECEIVER_LISTEN}, TLS=${RECEIVER_TLS}, réseaux autorisés=${ALLOWED_NETWORKS:-tous}."
    if [[ "$RECEIVER_TLS" == "no" ]]; then
        warn "HTTPS désactivé : le jeton d'authentification et les messages circuleront EN CLAIR sur le réseau."
    fi

    # --- Port déjà utilisé ? ---
    local listening
    listening="$(ss -tln 2>/dev/null || true)"
    if grep -qE "[:.]${RECEIVER_PORT}[[:space:]]" <<< "$listening"; then
        if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
            warn "Le service $SERVICE_NAME écoute déjà sur ${RECEIVER_PORT} : il sera reconfiguré puis redémarré."
        else
            die "Le port ${RECEIVER_PORT}/tcp est déjà utilisé par un autre processus. Choisissez RECEIVER_PORT=..."
        fi
    else
        log "Le port ${RECEIVER_PORT}/tcp est libre."
    fi

    ADV_ADDR="${FIRST_NODE_ADDR:-$(primary_ip)}"
    log "Adresse annoncée aux nœuds : ${ADV_ADDR}$( [[ -z "$FIRST_NODE_ADDR" ]] && echo ' (IP principale détectée)' )."
}

# ==============================================================================
# ÉTAPE 2 : paquets
# ==============================================================================
step_packages() {
    info "apt update..."
    apt_run update >/dev/null || die "apt update a échoué (réseau ou dépôts inaccessibles ?)."
    log "Index des paquets mis à jour (apt update)."

    local present=() missing=() pkg
    for pkg in "${REQUIRED_PKGS[@]}"; do
        if dpkg -s "$pkg" 2>/dev/null | grep -q '^Status: install ok installed'; then
            present+=("$pkg ($(dpkg-query -W -f='${Version}' "$pkg"))")
        else
            missing+=("$pkg")
        fi
    done
    if (( ${#present[@]} > 0 )); then log "Paquets déjà présents : ${present[*]}"; fi

    if (( ${#missing[@]} > 0 )); then
        warn "Paquets manquants : ${missing[*]}"
        info "Installation..."
        if apt_run install "${missing[@]}"; then
            for pkg in "${missing[@]}"; do
                if dpkg -s "$pkg" 2>/dev/null | grep -q '^Status: install ok installed'; then
                    log "Paquet installé et vérifié : $pkg ($(dpkg-query -W -f='${Version}' "$pkg"))"
                else
                    fail "Le paquet $pkg n'est pas dans l'état « installé » après installation."
                fi
            done
        else
            fail "Installation de ${missing[*]} échouée."
        fi
    fi

    if python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' 2>/dev/null; then
        log "Python $(python3 -c 'import platform; print(platform.python_version())') : version suffisante (≥ 3.8)."
    else
        fail "Python 3.8 ou supérieur est requis."
    fi
    if python3 -c 'import ssl, http.server, ipaddress, hmac' 2>/dev/null; then
        log "Modules Python requis présents (ssl, http.server, ipaddress, hmac)."
    else
        fail "Des modules Python de la bibliothèque standard sont manquants."
    fi
}

# ==============================================================================
# ÉTAPE 3 : utilisateur système et dossiers
# ==============================================================================
step_system() {
    if id "$SERVICE_USER" >/dev/null 2>&1; then
        warn "L'utilisateur système $SERVICE_USER existe déjà : conservé."
    else
        useradd --system --user-group --home-dir "$DATA_DIR" --no-create-home \
                --shell /usr/sbin/nologin --comment "IA-Cluster receiver" "$SERVICE_USER"
        log "Utilisateur système $SERVICE_USER créé (sans shell, sans mot de passe)."
    fi

    install -d -m 755 -o root -g root "$APP_DIR"
    install -d -m 750 -o root -g "$SERVICE_USER" "$CONF_DIR"
    install -d -m 750 -o root -g "$SERVICE_USER" "$TLS_DIR"
    install -d -m 750 -o "$SERVICE_USER" -g "$SERVICE_USER" "$DATA_DIR"
    install -d -m 750 -o "$SERVICE_USER" -g "$SERVICE_USER" "$DATA_DIR/messages"
    log "Dossiers créés : $APP_DIR (755), $CONF_DIR et $TLS_DIR (750 root:$SERVICE_USER), $DATA_DIR et messages/ (750 $SERVICE_USER)."

    local p
    p="$(stat -c '%a %U:%G' "$DATA_DIR")"
    if [[ "$p" == "750 ${SERVICE_USER}:${SERVICE_USER}" ]]; then
        log "Vérification : $DATA_DIR = $p."
    else
        fail "Permissions inattendues sur $DATA_DIR : $p"
    fi
}

# ==============================================================================
# ÉTAPE 4 : jeton d'authentification
# ==============================================================================
step_token() {
    require_dirs || return 0
    local token=""

    if [[ -n "$RECEIVER_TOKEN" ]]; then
        if [[ ${#RECEIVER_TOKEN} -lt 24 || ! "$RECEIVER_TOKEN" =~ ^[A-Za-z0-9._~+/=-]+$ ]]; then
            die "RECEIVER_TOKEN invalide : 24 caractères minimum parmi A-Z a-z 0-9 . _ ~ + / = -"
        fi
        token="$RECEIVER_TOKEN"
        log "Jeton fourni par RECEIVER_TOKEN (${#token} caractères)."
        TOKEN_NEW="yes"
    elif [[ -s "$TOKEN_FILE" && "$ROTATE_TOKEN" != "yes" ]]; then
        log "Jeton existant conservé : $TOKEN_FILE (ROTATE_TOKEN=yes pour en générer un nouveau)."
    else
        token="$(openssl rand -hex 32)"
        log "Nouveau jeton aléatoire généré (256 bits, openssl rand)."
        TOKEN_NEW="yes"
    fi

    if [[ -n "$token" ]]; then
        ( umask 077; printf '%s\n' "$token" > "$TOKEN_FILE" )
        log "Jeton enregistré dans $TOKEN_FILE (il sera affiché à la fin du script)."
    fi
    chown "root:${SERVICE_USER}" "$TOKEN_FILE"
    chmod 640 "$TOKEN_FILE"

    local p
    p="$(stat -c '%a %U:%G' "$TOKEN_FILE")"
    if [[ "$p" == "640 root:${SERVICE_USER}" ]]; then
        log "Vérification : $TOKEN_FILE = $p (lisible par le service uniquement)."
    else
        fail "Permissions inattendues sur $TOKEN_FILE : $p"
    fi
}

# ==============================================================================
# ÉTAPE 5 : certificat TLS
# ==============================================================================
add_san() {  # add_san <valeur> : ajoute DNS:/IP: sans doublon (tableau SAN_SEEN, liste SAN_LIST)
    local v="${1// /}"
    [[ -n "$v" ]] || return 0
    [[ -n "${SAN_SEEN[$v]:-}" ]] && return 0
    SAN_SEEN[$v]=1
    if is_ip "$v"; then SAN_LIST+=("IP:$v"); else SAN_LIST+=("DNS:$v"); fi
}

step_tls() {
    require_dirs || return 0

    if [[ "$RECEIVER_TLS" == "no" ]]; then
        USE_TLS="no"
        warn "HTTPS désactivé (RECEIVER_TLS=no) : aucun certificat généré."
        return 0
    fi
    USE_TLS="yes"
    local crt="$TLS_DIR/server.crt" key="$TLS_DIR/server.key"

    if [[ -n "$TLS_CERT" ]]; then
        # Certificat fourni : vérifier que la clé correspond
        local h1 h2
        h1="$(openssl x509 -noout -pubkey -in "$TLS_CERT" 2>/dev/null | sha256sum | cut -d' ' -f1)"
        h2="$(openssl pkey -pubout -in "$TLS_KEY" 2>/dev/null | sha256sum | cut -d' ' -f1)"
        if [[ "$h1" != "$h2" ]]; then
            die "Le certificat $TLS_CERT et la clé $TLS_KEY ne correspondent pas."
        fi
        install -m 644 -o root -g root "$TLS_CERT" "$crt"
        install -m 640 -o root -g "$SERVICE_USER" "$TLS_KEY" "$key"
        log "Certificat et clé fournis installés dans $TLS_DIR (correspondance vérifiée)."
    elif [[ -s "$crt" && -s "$key" && "$FORCE_NEW_CERT" != "yes" ]] \
         && openssl x509 -noout -checkend $((30*86400)) -in "$crt" >/dev/null 2>&1; then
        log "Certificat existant conservé (valide plus de 30 jours) : $crt."
    else
        local host fqdn ip
        host="$(hostname -s 2>/dev/null || hostname)"
        fqdn="$(hostname -f 2>/dev/null || echo "$host")"
        declare -gA SAN_SEEN=()
        SAN_LIST=()
        add_san "$host"; add_san "$fqdn"; add_san "localhost"; add_san "127.0.0.1"; add_san "$ADV_ADDR"
        for ip in $(hostname -I 2>/dev/null || true); do add_san "$ip"; done
        local x
        IFS=',' read -ra _extra <<< "$EXTRA_SAN"
        for x in "${_extra[@]}"; do add_san "$x"; done
        local san
        san="$(IFS=','; echo "${SAN_LIST[*]}")"

        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
            -keyout "$key" -out "$crt" -days 825 \
            -subj "/O=IA-Cluster/CN=${fqdn}" -addext "subjectAltName=${san}" >/dev/null 2>&1 \
            || die "Génération du certificat auto-signé impossible (openssl)."
        chown root:root "$crt"; chmod 644 "$crt"
        chown "root:${SERVICE_USER}" "$key"; chmod 640 "$key"
        SELF_SIGNED="yes"
        log "Certificat auto-signé généré (ECDSA P-256, 825 jours). Noms/IP couverts : ${san}"
    fi

    if openssl x509 -noout -checkend 86400 -in "$crt" >/dev/null 2>&1; then
        log "Vérification : le certificat est valide ($(openssl x509 -noout -enddate -in "$crt" | cut -d= -f2))."
    else
        fail "Le certificat $crt est expiré ou illisible."
    fi
    log "Empreinte du certificat : $(openssl x509 -noout -fingerprint -sha256 -in "$crt" | cut -d= -f2)"

    local pk pc
    pk="$(stat -c '%a %U:%G' "$key")"; pc="$(stat -c '%a' "$crt")"
    if [[ "$pk" == "640 root:${SERVICE_USER}" ]]; then log "Vérification : clé privée = $pk, certificat = $pc."
    else fail "Permissions inattendues sur la clé privée : $pk"; fi
}

# ==============================================================================
# ÉTAPE 6 : application réceptrice et configuration
# ==============================================================================
step_app() {
    require_dirs || return 0

    install -d -m 755 -o root -g root "$APP_DIR"
    cat > "$APP_DIR/receiver.py" <<'PYEOF'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""IA-Cluster : récepteur des messages de connexion envoyés par les nœuds.

Reçoit les POST JSON émis par l'étape 10 de setup_ia_cluster_user.sh.
Bibliothèque standard uniquement. Configuration par variables d'environnement
(fichier /etc/ia-cluster-receiver/receiver.conf chargé par systemd).

  POST <RECEIVER_PATH>  : enregistre un message (jeton Bearer obligatoire)
                          en-tête X-Dry-Run: 1 -> valide sans rien enregistrer
  GET  /nodes           : registre des nœuds (jeton Bearer obligatoire)
  GET  /health          : état du service (sans jeton)
"""
import hmac
import ipaddress
import json
import logging
import os
import re
import socket
import ssl
import sys
import tempfile
import threading
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = "1.0.0"


def env(name, default=""):
    return os.environ.get(name, default).strip()


LISTEN = env("RECEIVER_LISTEN", "0.0.0.0")
PORT = int(env("RECEIVER_PORT", "8080"))
PATH = env("RECEIVER_PATH", "/register")
DATA_DIR = env("RECEIVER_DATA_DIR", "/var/lib/ia-cluster-receiver")
TOKEN_FILE = env("RECEIVER_TOKEN_FILE", "/etc/ia-cluster-receiver/token")
TLS_CERT = env("RECEIVER_TLS_CERT")
TLS_KEY = env("RECEIVER_TLS_KEY")
MAX_BODY = int(env("RECEIVER_MAX_BODY", "65536"))
NETWORKS = [ipaddress.ip_network(n.strip(), strict=False)
            for n in env("RECEIVER_ALLOWED_NETWORKS").split(",") if n.strip()]

MSG_DIR = os.path.join(DATA_DIR, "messages")
REGISTRY = os.path.join(DATA_DIR, "nodes.json")
KNOWN_HOSTS = os.path.join(DATA_DIR, "known_hosts_cluster")
LOCK = threading.Lock()

log = logging.getLogger("receiver")

HOST_RE = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9._-]{0,251}[A-Za-z0-9])?")
USER_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_.-]{0,31}")
ADDR_RE = re.compile(r"[A-Za-z0-9._:-]{1,253}")
FP_RE = re.compile(r"(SHA256:[A-Za-z0-9+/=]{20,100})?")
KEY_TYPES = (r"(?:ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(?:256|384|521)"
             r"|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)")
KEY_RE = re.compile(KEY_TYPES + r" [A-Za-z0-9+/=]+(?: [^\r\n]{0,400})?")
HKEY_RE = re.compile(r"(?:ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(?:256|384|521)) [A-Za-z0-9+/=]+")


# --------------------------------------------------------------------------- sécurité
_token_cache = {"mtime": None, "value": ""}


def current_token():
    """Lit le jeton (relu automatiquement s'il change : rotation sans redémarrage)."""
    try:
        st = os.stat(TOKEN_FILE)
        if _token_cache["mtime"] != st.st_mtime_ns:
            with open(TOKEN_FILE, "r", encoding="utf-8") as f:
                _token_cache["value"] = f.read().strip()
            _token_cache["mtime"] = st.st_mtime_ns
    except OSError:
        return ""
    return _token_cache["value"]


def authorized(headers):
    token = current_token()
    if not token:                      # aucun jeton configuré : on refuse tout (fail closed)
        return False
    auth = headers.get("Authorization", "")
    if not auth.startswith("Bearer "):
        return False
    return hmac.compare_digest(auth[7:].strip().encode(), token.encode())


def ip_allowed(addr):
    if not NETWORKS:
        return True
    try:
        ip = ipaddress.ip_address(addr.split("%")[0])
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
        ip = ip.ipv4_mapped
    return any(ip in n for n in NETWORKS if n.version == ip.version)


# ------------------------------------------------------------------------- validation
def validate(m):
    """Retourne None si le message est valide, sinon un message d'erreur."""
    if not isinstance(m, dict) or m.get("event") != "ia_cluster_user_configured":
        return "message inattendu (champ event)"
    node, ssh, user = m.get("node"), m.get("ssh"), m.get("user")
    if not (isinstance(node, dict) and isinstance(ssh, dict) and isinstance(user, dict)):
        return "sections node, ssh et user obligatoires"
    host = node.get("hostname")
    if not (isinstance(host, str) and HOST_RE.fullmatch(host)):
        return "node.hostname invalide"
    port = ssh.get("port")
    if not (isinstance(port, int) and not isinstance(port, bool) and 1 <= port <= 65535):
        return "ssh.port invalide"
    if not (isinstance(ssh.get("user"), str) and USER_RE.fullmatch(ssh["user"])):
        return "ssh.user invalide"
    key = user.get("public_key")
    if not (isinstance(key, str) and KEY_RE.fullmatch(key)):
        return "user.public_key invalide"
    for name, value in (("node.ip_addresses", node.get("ip_addresses", [])),
                        ("ssh.host_keys", ssh.get("host_keys", []))):
        if not isinstance(value, list) or len(value) > 32:
            return name + " invalide"
    return None


def clean_str(value, rx, default=""):
    return value if isinstance(value, str) and rx.fullmatch(value) else default


def build_entry(msg, client_ip, fname, previous):
    node, ssh, user = msg["node"], msg["ssh"], msg["user"]
    setup = msg.get("setup") if isinstance(msg.get("setup"), dict) else {}
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    host_keys = []
    for hk in ssh.get("host_keys", []):
        if isinstance(hk, dict) and isinstance(hk.get("public_key"), str) and HKEY_RE.fullmatch(hk["public_key"]):
            host_keys.append({"type": hk["public_key"].split(" ")[0],
                              "public_key": hk["public_key"],
                              "fingerprint": clean_str(hk.get("fingerprint"), FP_RE)})
    ips = []
    for ip in node.get("ip_addresses", []):
        if isinstance(ip, str) and ADDR_RE.fullmatch(ip) and ip not in ips:
            ips.append(ip)
    return {
        "hostname": node["hostname"],
        "fqdn": clean_str(node.get("fqdn"), HOST_RE),
        "primary_ip": clean_str(node.get("primary_ip"), ADDR_RE),
        "ip_addresses": ips,
        "os": str(node.get("os", ""))[:200],
        "ssh_port": ssh["port"],
        "ssh_user": ssh["user"],
        "sudo": str(user.get("sudo", ""))[:20],
        "public_key": user["public_key"],
        "public_key_fingerprint": clean_str(user.get("public_key_fingerprint"), FP_RE),
        "public_key_installed": bool(user.get("public_key_installed", False)),
        "host_keys": host_keys,
        "script_version": str(setup.get("script_version", ""))[:20],
        "setup_status": str(setup.get("status", ""))[:20],
        "source_ip": client_ip,
        "message_file": fname,
        "first_seen": (previous or {}).get("first_seen", now),
        "last_seen": now,
    }


# ------------------------------------------------------------------------- stockage
def atomic_write(path, data, mode=0o640):
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".tmp-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(data)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def load_registry():
    try:
        with open(REGISTRY, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def render_known_hosts(registry):
    lines = ["# Généré automatiquement par ia-cluster-receiver : ne pas modifier à la main"]
    for host, e in sorted(registry.items()):
        names = []
        for n in [host, e.get("fqdn", ""), e.get("primary_ip", "")] + list(e.get("ip_addresses", [])):
            if n and n != "inconnue" and n not in names:
                names.append(n)
        port = e.get("ssh_port", 22)
        patterns = ",".join(n if port == 22 else "[%s]:%d" % (n, port) for n in names)
        for hk in e.get("host_keys", []):
            lines.append("%s %s" % (patterns, hk["public_key"]))
    return "\n".join(lines) + "\n"


def store(raw, msg, client_ip):
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    host = msg["node"]["hostname"]
    with LOCK:
        os.makedirs(MSG_DIR, exist_ok=True)
        fname, n = "%s-%s.json" % (stamp, host), 1
        while os.path.exists(os.path.join(MSG_DIR, fname)):
            fname, n = "%s-%s-%d.json" % (stamp, host, n), n + 1
        atomic_write(os.path.join(MSG_DIR, fname), raw.decode("utf-8"))
        registry = load_registry()
        registry[host] = build_entry(msg, client_ip, fname, registry.get(host))
        atomic_write(REGISTRY, json.dumps(registry, indent=2, ensure_ascii=False) + "\n")
        atomic_write(KNOWN_HOSTS, render_known_hosts(registry))
    return fname


# ------------------------------------------------------------------------- serveur HTTP
class Handler(BaseHTTPRequestHandler):
    server_version = "ia-cluster-receiver/" + VERSION
    sys_version = ""
    timeout = 15

    def log_message(self, fmt, *args):
        log.info("%s %s", self.client_address[0], fmt % args)

    def handle(self):
        if isinstance(self.request, ssl.SSLSocket):
            try:
                self.request.do_handshake()
            except (ssl.SSLError, OSError) as exc:
                log.info("%s échec TLS (%s)", self.client_address[0], exc.__class__.__name__)
                return
        super().handle()

    def _send(self, code, payload, extra=None):
        body = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _net_ok(self):
        if ip_allowed(self.client_address[0]):
            return True
        log.warning("%s refusé : réseau non autorisé", self.client_address[0])
        self._send(403, {"error": "forbidden"})
        return False

    def _auth_ok(self):
        if authorized(self.headers):
            return True
        log.warning("%s authentification refusée", self.client_address[0])
        time.sleep(0.5)                # ralentit les tentatives de devinette
        self._send(401, {"error": "unauthorized"}, {"WWW-Authenticate": "Bearer"})
        return False

    def do_GET(self):
        path = self.path.split("?")[0]
        if not self._net_ok():
            return
        if path == "/health":
            return self._send(200, {"status": "ok", "version": VERSION})
        if path == "/nodes":
            if not self._auth_ok():
                return
            with LOCK:
                registry = load_registry()
            return self._send(200, {"count": len(registry), "nodes": registry})
        self._send(404, {"error": "not found"})

    def do_POST(self):
        path = self.path.split("?")[0]
        if not self._net_ok():
            return
        if path != PATH:
            return self._send(404, {"error": "not found"})
        if not self._auth_ok():
            return
        if self.headers.get("Content-Type", "").split(";")[0].strip().lower() != "application/json":
            return self._send(415, {"error": "Content-Type doit être application/json"})
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self._send(411, {"error": "Content-Length requis"})
        if length <= 0:
            return self._send(400, {"error": "corps vide"})
        if length > MAX_BODY:
            return self._send(413, {"error": "message trop volumineux (max %d octets)" % MAX_BODY})
        raw = self.rfile.read(length)
        if len(raw) != length:
            return self._send(400, {"error": "corps incomplet"})
        try:
            msg = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            return self._send(400, {"error": "JSON invalide"})
        error = validate(msg)
        if error:
            log.warning("%s message rejeté : %s", self.client_address[0], error)
            return self._send(422, {"error": error})
        if self.headers.get("X-Dry-Run") == "1":
            return self._send(200, {"status": "ok", "dry_run": True})
        try:
            fname = store(raw, msg, self.client_address[0])
        except OSError as exc:
            log.error("écriture impossible : %s", exc)
            return self._send(500, {"error": "stockage impossible"})
        log.info("%s enregistré : %s -> %s", self.client_address[0], msg["node"]["hostname"], fname)
        self._send(200, {"status": "registered", "hostname": msg["node"]["hostname"], "message_file": fname})


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 32
    address_family = socket.AF_INET6 if ":" in LISTEN else socket.AF_INET
    ssl_ctx = None

    def get_request(self):
        sock, addr = self.socket.accept()
        if self.ssl_ctx is not None:   # poignée de main TLS dans le thread de la requête
            sock = self.ssl_ctx.wrap_socket(sock, server_side=True, do_handshake_on_connect=False)
        return sock, addr

    def handle_error(self, request, client_address):
        log.info("%s connexion interrompue (%s)", client_address[0], sys.exc_info()[0].__name__)


def main():
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s", stream=sys.stderr)
    os.makedirs(MSG_DIR, exist_ok=True)
    server = Server((LISTEN, PORT), Handler)
    scheme = "http"
    if TLS_CERT and TLS_KEY:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(TLS_CERT, TLS_KEY)
        server.ssl_ctx = ctx
        scheme = "https"
    else:
        log.warning("TLS désactivé : le jeton et les messages circulent en clair")
    if not current_token():
        log.warning("Aucun jeton lisible (%s) : toutes les requêtes authentifiées seront refusées", TOKEN_FILE)
    log.info("ia-cluster-receiver %s : écoute sur %s://%s:%d%s (réseaux autorisés : %s)", VERSION, scheme,
             LISTEN, PORT, PATH, ", ".join(str(n) for n in NETWORKS) or "tous")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
PYEOF
    chown root:root "$APP_DIR/receiver.py"; chmod 755 "$APP_DIR/receiver.py"
    log "Application installée : $APP_DIR/receiver.py (root:root, 755)."

    if python3 -c 'import ast,sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$APP_DIR/receiver.py" 2>/dev/null; then
        log "Vérification : la syntaxe Python de l'application est valide."
    else
        fail "Erreur de syntaxe dans $APP_DIR/receiver.py."
        return 0
    fi

    if [[ -n "$ALLOWED_NETWORKS" ]]; then
        if python3 -c 'import ipaddress,sys; [ipaddress.ip_network(n.strip(), strict=False) for n in sys.argv[1].split(",") if n.strip()]' "$ALLOWED_NETWORKS" 2>/dev/null; then
            log "Vérification : ALLOWED_NETWORKS est valide (${ALLOWED_NETWORKS})."
        else
            fail "ALLOWED_NETWORKS contient un réseau invalide : ${ALLOWED_NETWORKS}"
            return 0
        fi
    fi

    local cert="" key=""
    if [[ "$RECEIVER_TLS" == "yes" ]]; then
        if [[ -s "$TLS_DIR/server.crt" && -s "$TLS_DIR/server.key" ]]; then
            cert="$TLS_DIR/server.crt"; key="$TLS_DIR/server.key"; USE_TLS="yes"
        else
            fail "Certificat TLS absent dans $TLS_DIR (étape 5 ignorée ?) : configuration non écrite."
            STEP_STATE="certificat absent"
            return 0
        fi
    else
        USE_TLS="no"
    fi

    cat > "$CONF_FILE" <<EOF
# Configuration du récepteur ia-cluster-receiver (générée par ${SCRIPT_NAME} v${SCRIPT_VERSION})
RECEIVER_LISTEN=${RECEIVER_LISTEN}
RECEIVER_PORT=${RECEIVER_PORT}
RECEIVER_PATH=${RECEIVER_PATH}
RECEIVER_DATA_DIR=${DATA_DIR}
RECEIVER_TOKEN_FILE=${TOKEN_FILE}
RECEIVER_TLS_CERT=${cert}
RECEIVER_TLS_KEY=${key}
RECEIVER_ALLOWED_NETWORKS=${ALLOWED_NETWORKS// /}
RECEIVER_MAX_BODY=${MAX_BODY}
EOF
    chown "root:${SERVICE_USER}" "$CONF_FILE"; chmod 640 "$CONF_FILE"
    log "Configuration écrite : $CONF_FILE (640 root:${SERVICE_USER}) — TLS=${USE_TLS}."
}

# ==============================================================================
# ÉTAPE 7 : service systemd
# ==============================================================================
step_service() {
    require_dirs || return 0
    if [[ ! -f "$APP_DIR/receiver.py" || ! -f "$CONF_FILE" ]]; then
        fail "Application ou configuration absente (étape 6 ignorée ?) : service non installé."
        STEP_STATE="étape 6 requise"
        return 0
    fi

    local caps="CapabilityBoundingSet=" ambient=""
    if (( RECEIVER_PORT < 1024 )); then
        caps="CapabilityBoundingSet=CAP_NET_BIND_SERVICE"
        ambient="AmbientCapabilities=CAP_NET_BIND_SERVICE"
        log "Port privilégié (<1024) : capacité CAP_NET_BIND_SERVICE accordée au service."
    fi

    cat > "$UNIT_FILE" <<EOF
[Unit]
Description=IA-Cluster : récepteur des messages de connexion des nœuds
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
EnvironmentFile=${CONF_FILE}
ExecStart=/usr/bin/python3 ${APP_DIR}/receiver.py
Restart=on-failure
RestartSec=3
UMask=0027

# Durcissement
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6
RestrictNamespaces=yes
RestrictRealtime=yes
LockPersonality=yes
SystemCallArchitectures=native
ReadWritePaths=${DATA_DIR}
${caps}
${ambient}

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$UNIT_FILE"
    log "Unité systemd écrite : $UNIT_FILE (service non-root, durcissement activé)."

    systemctl daemon-reload
    if systemctl enable "$SERVICE_NAME" >/dev/null 2>&1; then log "Service activé au démarrage."
    else warn "Impossible d'activer le service au démarrage."; fi

    if systemctl restart "$SERVICE_NAME" 2>/dev/null; then
        log "Service $SERVICE_NAME (re)démarré."
    else
        fail "Le démarrage du service $SERVICE_NAME a échoué."
    fi

    local i active=no
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if systemctl is-active --quiet "$SERVICE_NAME"; then active=yes; break; fi
        sleep 1
    done
    if [[ "$active" == "yes" ]]; then
        log "Vérification : le service est actif."
    else
        fail "Le service $SERVICE_NAME n'est pas actif. Dernières lignes du journal :"
        journalctl -u "$SERVICE_NAME" -n 15 --no-pager 2>/dev/null | sed 's/^/        /' || true
    fi
}

# ==============================================================================
# ÉTAPE 8 : pare-feu
# ==============================================================================
step_firewall() {
    local status=""
    if command -v ufw >/dev/null 2>&1; then status="$(ufw status 2>/dev/null || true)"; fi

    if [[ "$status" != *"Status: active"* ]]; then
        if command -v ufw >/dev/null 2>&1; then log "UFW installé mais inactif : aucune règle nécessaire."
        else log "UFW absent : aucune règle nécessaire."; fi
        if [[ -n "$ALLOWED_NETWORKS" ]]; then
            log "Le filtrage par réseaux (${ALLOWED_NETWORKS}) reste appliqué par l'application elle-même."
        fi
        return 0
    fi

    local net rules=0
    if [[ -n "$ALLOWED_NETWORKS" ]]; then
        IFS=',' read -ra _nets <<< "$ALLOWED_NETWORKS"
        for net in "${_nets[@]}"; do
            net="${net// /}"
            if ufw allow from "$net" to any port "$RECEIVER_PORT" proto tcp >/dev/null 2>&1; then
                log "UFW : accès à ${RECEIVER_PORT}/tcp autorisé depuis ${net}."; rules=$((rules+1))
            else
                fail "Impossible d'ajouter la règle UFW pour ${net}."
            fi
        done
    else
        if ufw allow "${RECEIVER_PORT}/tcp" >/dev/null 2>&1; then
            log "UFW actif : ${RECEIVER_PORT}/tcp autorisé depuis toutes les adresses."; rules=1
            warn "Aucune restriction réseau : pensez à définir ALLOWED_NETWORKS pour limiter l'accès aux nœuds du cluster."
        else
            fail "Impossible d'ajouter la règle UFW pour ${RECEIVER_PORT}/tcp."
        fi
    fi
    if (( rules > 0 )) && ufw status 2>/dev/null | grep -q "${RECEIVER_PORT}"; then
        log "Vérification : ${RECEIVER_PORT} apparaît dans « ufw status »."
    elif (( rules > 0 )); then
        warn "Le port ${RECEIVER_PORT} n'apparaît pas clairement dans « ufw status » : vérifiez manuellement."
    fi
}

# ==============================================================================
# ÉTAPE 9 : vérifications finales (tests réels contre le service)
# ==============================================================================
probe() {   # probe <code attendu> <description> <arguments curl...>
    local expected="$1" desc="$2" code; shift 2
    code="$(curl -sS -k -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 15 "$@" 2>/dev/null || true)"
    code="${code:-000}"
    if [[ "$code" == "$expected" ]]; then log "$desc (HTTP $code)."
    else fail "ÉCHEC : $desc : HTTP $code au lieu de $expected."; fi
}

step_verify() {
    local scheme="http" base crt="$TLS_DIR/server.crt"
    if [[ -s "$crt" && "$RECEIVER_TLS" == "yes" ]]; then scheme="https"; fi
    base="${scheme}://127.0.0.1:${RECEIVER_PORT}"

    if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then log "Service $SERVICE_NAME actif."
    else fail "ÉCHEC : le service $SERVICE_NAME n'est pas actif."; fi
    if systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null; then log "Service activé au démarrage."
    else warn "Le service n'est pas activé au démarrage."; fi

    local listening
    listening="$(ss -tln 2>/dev/null || true)"
    if grep -qE "[:.]${RECEIVER_PORT}[[:space:]]" <<< "$listening"; then log "Port ${RECEIVER_PORT}/tcp en écoute."
    else fail "ÉCHEC : le port ${RECEIVER_PORT}/tcp n'est pas en écoute."; fi

    local pid owner
    pid="$(systemctl show -p MainPID --value "$SERVICE_NAME" 2>/dev/null || true)"
    if [[ -n "$pid" && "$pid" != "0" ]]; then
        owner="$(ps -o user= -p "$pid" 2>/dev/null | tr -d ' ' || true)"
        if [[ "$owner" == "$SERVICE_USER" ]]; then log "Le service s'exécute sous l'utilisateur $SERVICE_USER (pas root)."
        else fail "ÉCHEC : le service s'exécute sous « ${owner:-inconnu} » au lieu de $SERVICE_USER."; fi
    fi

    if runuser -u "$SERVICE_USER" -- test -w "$DATA_DIR/messages" 2>/dev/null; then
        log "Le service peut écrire dans $DATA_DIR/messages."
    else
        fail "ÉCHEC : $SERVICE_USER ne peut pas écrire dans $DATA_DIR/messages."
    fi

    # --- Tests applicatifs (sans rien enregistrer : X-Dry-Run) ---
    local authf=""
    authf="$(mktemp)"; chmod 600 "$authf"
    printf 'Authorization: Bearer %s\n' "$(cat "$TOKEN_FILE" 2>/dev/null || true)" > "$authf"
    local ok_msg
    ok_msg='{"event":"ia_cluster_user_configured","node":{"hostname":"selftest","primary_ip":"127.0.0.1","ip_addresses":["127.0.0.1"]},"ssh":{"port":22,"user":"IA-Cluster_user","host_keys":[]},"user":{"name":"IA-Cluster_user","public_key":"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl selftest","public_key_fingerprint":"","public_key_installed":true},"setup":{"status":"ok","warnings":0,"problems":0}}'
    local JSON=(-H 'Content-Type: application/json')

    probe 200 "GET /health répond"                                   "${base}/health"
    probe 401 "POST sans jeton refusé"                               -X POST "${JSON[@]}" --data-binary "$ok_msg" "${base}${RECEIVER_PATH}"
    probe 401 "POST avec un mauvais jeton refusé"                    -X POST "${JSON[@]}" -H 'Authorization: Bearer mauvais-jeton' --data-binary "$ok_msg" "${base}${RECEIVER_PATH}"
    probe 400 "POST avec un corps non JSON rejeté"                   -X POST "${JSON[@]}" -H "@${authf}" --data-binary 'pas du json' "${base}${RECEIVER_PATH}"
    probe 422 "POST avec un message incomplet rejeté"                -X POST "${JSON[@]}" -H "@${authf}" --data-binary '{"event":"ia_cluster_user_configured"}' "${base}${RECEIVER_PATH}"
    probe 200 "POST valide accepté (essai à blanc, rien enregistré)" -X POST "${JSON[@]}" -H "@${authf}" -H 'X-Dry-Run: 1' --data-binary "$ok_msg" "${base}${RECEIVER_PATH}"
    probe 401 "GET /nodes sans jeton refusé"                         "${base}/nodes"
    probe 200 "GET /nodes avec jeton accepté"                        -H "@${authf}" "${base}/nodes"
    probe 404 "Un chemin inconnu renvoie 404"                        -X POST "${JSON[@]}" -H "@${authf}" --data-binary "$ok_msg" "${base}/inconnu"

    if [[ "$scheme" == "https" && "$SELF_SIGNED" == "yes" || "$scheme" == "https" ]]; then
        # Contrôle strict du certificat (sans -k) sur l'adresse annoncée aux nœuds
        local code
        code="$(curl -sS --cacert "$crt" -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 15 \
                "https://${ADV_ADDR}:${RECEIVER_PORT}/health" 2>/dev/null || true)"
        if [[ "$code" == "200" ]]; then
            log "Vérification TLS stricte : le certificat est valide pour ${ADV_ADDR} (--cacert)."
        else
            warn "Vérification TLS stricte impossible sur ${ADV_ADDR}:${RECEIVER_PORT} (HTTP ${code:-000}) : adresse hors du certificat ou non joignable depuis ce serveur."
        fi
    fi
    rm -f "$authf"
}

# ==============================================================================
# DÉROULEMENT
# ==============================================================================
echo -e "\e[1mConfiguration de la réception des messages sur le premier nœud\e[0m   (${SCRIPT_NAME} v${SCRIPT_VERSION}, ${SCRIPT_DATE})"
echo "Chaque étape demande une confirmation, puis affiche un résumé de ce qui a été fait."

run_step 1 "Prérequis et validation de la configuration" "\
• Détecter le système (Ubuntu attendu), apt-get et systemd
• Valider les paramètres : port ${RECEIVER_PORT}, chemin ${RECEIVER_PATH}, écoute ${RECEIVER_LISTEN}, TLS=${RECEIVER_TLS}, réseaux autorisés=${ALLOWED_NETWORKS:-tous}
• Vérifier que le port ${RECEIVER_PORT}/tcp n'est pas déjà utilisé par un autre processus
• Aucune modification du système n'est faite à cette étape" \
    step_prereq yes

run_step 2 "Installation des paquets nécessaires" "\
• Mettre à jour l'index des paquets (apt update)
• Installer les paquets manquants parmi : ${REQUIRED_PKGS[*]}
• Vérifier Python 3 (≥ 3.8) et ses modules ssl, http.server, ipaddress, hmac" \
    step_packages

run_step 3 "Utilisateur système et dossiers" "\
• Créer l'utilisateur système $SERVICE_USER (sans shell, sans mot de passe, sans droits)
• Créer $APP_DIR (application), $CONF_DIR (configuration, jeton, TLS) et $DATA_DIR (messages, registre)
• Appliquer des permissions strictes (750) et les vérifier" \
    step_system

run_step 4 "Jeton d'authentification" "\
• Générer un jeton aléatoire de 256 bits (openssl rand), ou utiliser RECEIVER_TOKEN
• L'enregistrer dans $TOKEN_FILE (640 root:$SERVICE_USER) ; un jeton existant est conservé (ROTATE_TOKEN=${ROTATE_TOKEN})
• Le jeton sera affiché UNE FOIS à la fin du script : il devra être reporté sur les nœuds (FIRST_NODE_TOKEN)" \
    step_token

if [[ "$RECEIVER_TLS" == "no" ]]; then
    tls_desc="\
• HTTPS désactivé (RECEIVER_TLS=no) : aucun certificat ne sera créé
  ⚠ Le jeton et les messages circuleront EN CLAIR sur le réseau"
elif [[ -n "$TLS_CERT" ]]; then
    tls_desc="\
• Installer le certificat $TLS_CERT et la clé $TLS_KEY fournis dans $TLS_DIR
• Vérifier que la clé correspond bien au certificat"
else
    tls_desc="\
• Générer un certificat auto-signé (ECDSA P-256, 825 jours) dans $TLS_DIR, ou conserver l'existant s'il est valide plus de 30 jours
• Y inscrire le nom d'hôte, localhost, 127.0.0.1, l'adresse annoncée (${FIRST_NODE_ADDR:-IP principale}) et les IP du serveur
• Vérifier la validité du certificat et afficher son empreinte"
fi
run_step 5 "Chiffrement TLS (HTTPS)" "$tls_desc" step_tls

run_step 6 "Application réceptrice et configuration" "\
• Installer le récepteur Python dans $APP_DIR/receiver.py (bibliothèque standard uniquement) et vérifier sa syntaxe
• Valider ALLOWED_NETWORKS (${ALLOWED_NETWORKS:-aucune restriction})
• Écrire la configuration $CONF_FILE
• Le récepteur valide chaque message (taille ≤ ${MAX_BODY} octets, JSON, formats), stocke les messages et tient à jour nodes.json et known_hosts_cluster" \
    step_app

run_step 7 "Service systemd" "\
• Écrire l'unité $UNIT_FILE (utilisateur $SERVICE_USER, durcissement systemd)
• Recharger systemd, activer le service au démarrage et le (re)démarrer
• Vérifier qu'il est actif (journal affiché en cas d'échec)" \
    step_service

run_step 8 "Pare-feu" "\
• Si UFW est actif : autoriser ${RECEIVER_PORT}/tcp$( [[ -n "$ALLOWED_NETWORKS" ]] && echo " uniquement depuis : ${ALLOWED_NETWORKS}" )
• Sinon : aucune modification" \
    step_firewall

run_step 9 "Vérifications finales (tests réels)" "\
• Contrôler le service, le port, l'utilisateur d'exécution et l'accès en écriture aux données
• Tester l'API : /health, refus sans jeton / avec mauvais jeton, rejet des messages invalides, acceptation d'un message valide (essai à blanc : rien n'est enregistré)
• Contrôler le certificat TLS sur l'adresse annoncée
• Aucune donnée n'est enregistrée par ces tests" \
    step_verify

# ------------------------------------------------------------------------------
# Récapitulatif final
# ------------------------------------------------------------------------------
echo
echo -e "\e[1;34m━━━ Récapitulatif général ━━━\e[0m"
for r in "${STEP_RESULTS[@]}"; do echo "  $r"; done

if (( ${#ALL_PROB[@]} > 0 )); then
    echo -e "\n\e[1;31mProblèmes à traiter :\e[0m"
    for r in "${ALL_PROB[@]}"; do echo -e "  \e[31m✘\e[0m $r"; done
fi
if (( ${#ALL_WARN[@]} > 0 )); then
    echo -e "\n\e[1;33mAvertissements :\e[0m"
    for r in "${ALL_WARN[@]}"; do echo -e "  \e[33m⚠\e[0m $r"; done
fi

# --- Configuration à reporter sur les nœuds (jeton affiché ici, jamais dans les résumés) ---
if [[ -s "$TOKEN_FILE" ]]; then
    [[ -n "$ADV_ADDR" ]] || ADV_ADDR="${FIRST_NODE_ADDR:-$(primary_ip)}"
    proto="https"; [[ "$USE_TLS" == "yes" || ( "$RECEIVER_TLS" == "yes" && -s "$TLS_DIR/server.crt" ) ]] || proto="http"
    echo
    echo -e "\e[1;34m━━━ À reporter dans setup_ia_cluster_user.sh (section CONFIGURATION des nœuds) ━━━\e[0m"
    echo "   FIRST_NODE_ADDR=\"${ADV_ADDR}\""
    echo "   FIRST_NODE_PROTO=\"${proto}\""
    echo "   FIRST_NODE_PORT=\"${RECEIVER_PORT}\""
    echo "   FIRST_NODE_PATH=\"${RECEIVER_PATH}\""
    if [[ "$TOKEN_NEW" == "yes" ]]; then
        echo -e "   FIRST_NODE_TOKEN=\"$(cat "$TOKEN_FILE")\"   \e[33m<- affiché une seule fois ici, ne le partagez pas\e[0m"
    else
        echo "   FIRST_NODE_TOKEN=\"<contenu de ${TOKEN_FILE}>\"   (sudo cat ${TOKEN_FILE})"
    fi
    if [[ "$proto" == "https" ]]; then
        echo "   FIRST_NODE_INSECURE=\"yes\"   # nécessaire avec un certificat auto-signé (voir remarque ci-dessous)"
        if [[ -s "$TLS_DIR/server.crt" ]]; then
            echo
            echo "   Empreinte du certificat : $(openssl x509 -noout -fingerprint -sha256 -in "$TLS_DIR/server.crt" 2>/dev/null | cut -d= -f2)"
            echo "   Certificat à copier sur les nœuds pour une vérification stricte : $TLS_DIR/server.crt"
        fi
    fi
    echo
    echo -e "\e[1mUtile :\e[0m"
    echo "   Journal du service    : journalctl -u ${SERVICE_NAME} -f"
    echo "   Messages reçus        : ${DATA_DIR}/messages/"
    echo "   Registre des nœuds    : ${DATA_DIR}/nodes.json"
    echo "   known_hosts du cluster: ${DATA_DIR}/known_hosts_cluster"
    echo "   Lister les nœuds      : curl -k -H \"Authorization: Bearer \$(sudo cat ${TOKEN_FILE})\" ${proto}://127.0.0.1:${RECEIVER_PORT}/nodes"
    echo "   Rotation du jeton     : sudo ROTATE_TOKEN=yes ./${SCRIPT_NAME}"
fi

echo
echo "  Total : ${WARNS} avertissement(s), ${FAILS} problème(s)"
if (( FAILS > 0 )); then
    echo -e "\n\e[31mDes problèmes ont été rencontrés : corrigez-les avant d'utiliser le récepteur.\e[0m"
    exit 1
fi
echo -e "\n\e[32mTerminé.\e[0m Testez ensuite l'envoi depuis un nœud (étape 10 de setup_ia_cluster_user.sh)."
