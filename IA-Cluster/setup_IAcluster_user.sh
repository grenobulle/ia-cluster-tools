#!/usr/bin/env bash
# ==============================================================================
#  INFORMATIONS SUR LE SCRIPT
# ==============================================================================
#  Nom                 : setup_IAcluster_user.sh
#  Version             : 1.0.0
#  Date de création    : 2026-10-23
#  Auteur              : Claude Sonnet 5.5 (Anthropic), généré à la demande de
#                        l'utilisateur Ayman SARHAN via claude.ai
#  Mainteneur          : (à renseigner)
#  Outils de développement :
#      - Claude Sonnet 5.5 (Anthropic) via claude.ai : rédaction et itérations du script
#      - GNU Bash 5.2 : contrôle de syntaxe (bash -n) et tests en bac à sable (conteneur)
#      - Python 3 : validation JSON et faux serveur HTTP pour tester l'étape d'envoi
#      - curl, useradd/userdel, tar : outils réels exercés lors des tests
#  Plateforme cible    : Ubuntu (apt, systemd, OpenSSH), exécution en root (sudo)
#  Statut des tests    : validé en bac à sable ; à valider sur une machine/VM cible
#                        avant tout usage en production (voir étapes 3 et 7)
#
#  Historique des versions :
#      1.0.0 (2026-10-23)  Version initiale : mise à jour des paquets, (re)création de
#                          l'utilisateur avec sudo et clé SSH, vérification de SSH,
#                          confirmation et résumé à chaque étape, envoi des données de
#                          connexion au premier nœud.
# ==============================================================================
#
# setup_ia_cluster_user.sh
# - Vérifie / met à jour les paquets système (Ubuntu)
# - Crée l'utilisateur local "IA-Cluster_user" avec droits root (sudo)
# - Configure l'authentification SSH par clé publique
# - Vérifie que SSH fonctionne correctement (config, service, port, pare-feu)
#
# CHAQUE ÉTAPE :
#   1. décrit l'action à venir et demande confirmation
#        [O]ui (défaut) = exécuter | [n]on = passer | [q]uitter = arrêter
#   2. affiche, après exécution, un RÉSUMÉ : actions et vérifications effectuées,
#        avertissements et problèmes rencontrés
#
# CLÉ PUBLIQUE SSH associée au nouvel utilisateur, par ordre de priorité :
#   1. argument en ligne de commande (clé en texte OU chemin d'un fichier .pub)
#   2. variable d'environnement PUBKEY
#   3. variable SSH_PUBLIC_KEY définie en haut de ce script (section CONFIGURATION)
#
# Usage :
#   sudo ./setup_ia_cluster_user.sh                      # utilise SSH_PUBLIC_KEY du script
#   sudo ./setup_ia_cluster_user.sh [-y] "ssh-ed25519 AAAA... commentaire"
#   sudo ./setup_ia_cluster_user.sh [-y] /chemin/vers/cle.pub
#   sudo PUBKEY="ssh-ed25519 AAAA..." ./setup_ia_cluster_user.sh
#
# Options :
#   -y, --yes               pas de confirmation (mode automatique, pour scripts/CI)
#   -h, --help              affiche cette aide
#   -V, --version           affiche la version du script
#
# Variables d'environnement :
#   NOPASSWD=yes|no         sudo sans mot de passe                (défaut : yes)
#   HARDEN_SSH=yes|no       désactive l'auth SSH par mot de passe (défaut : no)
#   UPDATE_PACKAGES=yes|no  apt update + upgrade des paquets      (défaut : yes)
#   FULL_UPGRADE=yes|no     apt full-upgrade au lieu de upgrade   (défaut : no)
#   AUTOREMOVE=yes|no       apt autoremove des paquets inutiles   (défaut : no)
#
# Utilisateur déjà existant (étape 3 : suppression puis recréation) :
#   RECREATE_USER=yes|no    yes = supprimer puis recréer sans autre garde-fou ; no = ne jamais supprimer ; vide = confirmation interactive (refusée en mode -y)
#   BACKUP_HOME=yes|no      sauvegarder le home avant suppression (défaut : yes)
#   KEEP_UID=yes|no         recréer l'utilisateur avec ses anciens UID/GID (défaut : yes)
#
# Envoi des données de connexion au premier nœud (étape 10, section CONFIGURATION) :
#   FIRST_NODE_ADDR         adresse (IP ou nom) du premier nœud, vide si inconnue
#   FIRST_NODE_PROTO        https | http                          (défaut : https)
#   FIRST_NODE_PORT         port du service de réception          (défaut : 8080)
#   FIRST_NODE_PATH         chemin de l'API de réception          (défaut : /register)
#   FIRST_NODE_TOKEN        jeton Bearer optionnel (à passer en variable d'environnement)
#   FIRST_NODE_INSECURE=yes ignore la vérification du certificat TLS (certificat auto-signé)

set -Eeuo pipefail

SCRIPT_NAME="setup_ia_cluster_user.sh"
SCRIPT_VERSION="1.0.0"
SCRIPT_DATE="2026-10-23"

# ==============================================================================
# CONFIGURATION
# ==============================================================================
USERNAME="IA-Cluster_user"

# >>> Clé publique SSH à associer à l'utilisateur (contenu de votre fichier .pub) <<<
# Exemple : SSH_PUBLIC_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIxxxxxxxxxxxxxxxxxxxxxxxx moi@poste"
# Peut aussi contenir le chemin d'un fichier .pub, ex. "/root/cle_ia_cluster.pub".
# Ignorée si une clé est passée en argument ou via la variable d'environnement PUBKEY.
# Ne mettez ICI que la clé PUBLIQUE (jamais la clé privée).
SSH_PUBLIC_KEY=""
SSH_PUBLIC_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGvDA8cjKdAjtaW/fhf8X4QOY5AfLRLDR1cBX5GGBLKM IA-Cluster_user@ayman-HP-Z4-G4-Workstation-20261023"

# >>> Adresse du premier nœud du cluster (IP ou nom d'hôte) — laisser vide si inconnue <<<
# À l'étape 10, un message (JSON) contenant les données de connexion de ce nœud et la clé
# publique de l'utilisateur est envoyé à cette adresse par HTTP(S) POST.
# Si l'adresse est vide, le message est seulement affiché et enregistré localement.
# Renseignez la valeur entre ":-" et "}" (ex. "10.0.0.1" ou "node1.cluster.local"),
# ou passez FIRST_NODE_ADDR=... en variable d'environnement.
FIRST_NODE_ADDR="${FIRST_NODE_ADDR:-}"
FIRST_NODE_PROTO="${FIRST_NODE_PROTO:-https}"      # https (recommandé) ou http
FIRST_NODE_PORT="${FIRST_NODE_PORT:-8080}"         # port du service qui reçoit le message
FIRST_NODE_PATH="${FIRST_NODE_PATH:-/register}"    # chemin de l'API de réception
FIRST_NODE_INSECURE="${FIRST_NODE_INSECURE:-no}"   # yes = ignorer la vérification TLS

FIRST_NODE_ADDR="172.26.22.147"
FIRST_NODE_PROTO="https"
FIRST_NODE_PORT="8080"
FIRST_NODE_PATH="/register"
FIRST_NODE_TOKEN="4c9b1fc6dabc2666618aaf44d1389caf7179c75bc2d43d9a31621a1be37c1934"
FIRST_NODE_INSECURE="yes"   # nécessaire avec un certificat auto-signé (voir remarque ci-dessous)

# Jeton d'authentification optionnel (en-tête "Authorization: Bearer ..."). Préférez le passer
# en variable d'environnement plutôt que de l'écrire dans le script :
FIRST_NODE_TOKEN="${FIRST_NODE_TOKEN:-}"

NOPASSWD="${NOPASSWD:-yes}"
HARDEN_SSH="${HARDEN_SSH:-no}"
UPDATE_PACKAGES="${UPDATE_PACKAGES:-yes}"
FULL_UPGRADE="${FULL_UPGRADE:-no}"
AUTOREMOVE="${AUTOREMOVE:-no}"
AUTO_YES="${AUTO_YES:-no}"
RECREATE_USER="${RECREATE_USER:-}"      # yes | no | vide (confirmation interactive)
BACKUP_HOME="${BACKUP_HOME:-yes}"       # sauvegarde du home avant suppression
KEEP_UID="${KEEP_UID:-yes}"             # réutiliser l'ancien UID/GID à la recréation
BACKUP_DIR="/var/backups/ia-cluster-setup"

REQUIRED_PKGS=(openssh-server openssh-client sudo passwd ca-certificates curl)
TOTAL_STEPS=10

# --- État global --------------------------------------------------------------
FAILS=0
WARNS=0
STEP_STATE="ok"          # ok | <raison> si l'étape n'a pas pu s'exécuter
STEP_RESULTS=()          # une ligne par étape (récapitulatif final)
STEP_OK=()               # actions / vérifications réussies de l'étape en cours
STEP_WARN=()             # avertissements de l'étape en cours
STEP_PROBLEMS=()         # problèmes de l'étape en cours
ALL_WARN=()              # cumul de tous les avertissements
ALL_PROB=()              # cumul de tous les problèmes
CURRENT_STEP=""          # numéro de l'étape en cours d'exécution
CURRENT_NAME=""
STEP_START=0
LAST_ERR=""
PUBLIC_KEY=""
SSH_SERVICE="ssh"
SSH_PORT="22"
DELETED_UID=""             # UID/GID/sauvegarde de l'ancien compte supprimé (étape 3)
DELETED_GID=""
DELETED_BACKUP=""

# --- Journalisation (chaque message est aussi mémorisé pour le résumé) ---------
log()   { echo -e "\e[32m[OK]\e[0m   $*";   STEP_OK+=("$*"); }
warn()  { echo -e "\e[33m[!!]\e[0m   $*";   STEP_WARN+=("$*"); WARNS=$((WARNS+1)); }
fail()  { echo -e "\e[31m[FAIL]\e[0m $*";    STEP_PROBLEMS+=("$*"); FAILS=$((FAILS+1)); }
info()  { echo -e "\e[36m[..]\e[0m   $*"; }   # message transitoire, non mémorisé
die()   { echo -e "\e[31m[ERREUR]\e[0m $*" >&2; STEP_PROBLEMS+=("$*"); FAILS=$((FAILS+1)); exit 1; }

# try "description" commande... : exécute en silence ; OK -> log, échec -> warn (non bloquant)
try() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        log "$desc"
    else
        warn "$desc : ÉCHEC (non bloquant)"
        return 1
    fi
}

usage() { awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; }

# Mémorise la dernière commande en erreur (utile pour le diagnostic en cas d'arrêt)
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

# En cas d'arrêt en cours d'étape (die, erreur inattendue) : résumé de l'étape interrompue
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
INPUT=""
KEY_SOURCE=""
for arg in "$@"; do
    case "$arg" in
        -y|--yes)  AUTO_YES="yes" ;;
        -h|--help) usage; exit 0 ;;
        -V|--version) echo "${SCRIPT_NAME} version ${SCRIPT_VERSION} (${SCRIPT_DATE})"; exit 0 ;;
        *)         if [[ -z "$INPUT" ]]; then INPUT="$arg"; KEY_SOURCE="argument en ligne de commande"; fi ;;
    esac
done
# Priorité : argument > variable d'environnement PUBKEY > variable SSH_PUBLIC_KEY du script
if [[ -z "$INPUT" && -n "${PUBKEY:-}" ]]; then
    INPUT="$PUBKEY"; KEY_SOURCE="variable d'environnement PUBKEY"
fi
if [[ -z "$INPUT" && -n "${SSH_PUBLIC_KEY// /}" ]]; then
    INPUT="$SSH_PUBLIC_KEY"; KEY_SOURCE="variable SSH_PUBLIC_KEY du script"
fi

[[ $EUID -eq 0 ]] || die "Ce script doit être exécuté en root (sudo)."
[[ -n "$INPUT" ]] || die "Aucune clé publique SSH fournie. Renseignez la variable SSH_PUBLIC_KEY en haut du script, ou passez la clé (texte ou fichier .pub) en argument ou via PUBKEY."

# Terminal pour les confirmations (fonctionne même si stdin est redirigé)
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
# apt non interactif, attend le verrou dpkg, conserve les configs existantes
apt_run() {
    DEBIAN_FRONTEND=noninteractive apt-get \
        -o DPkg::Lock::Timeout=300 \
        -o Dpkg::Options::=--force-confold \
        -o Dpkg::Options::=--force-confdef \
        -y "$@"
}

require_user() {
    if ! id "$USERNAME" >/dev/null 2>&1; then
        warn "L'utilisateur $USERNAME n'existe pas (étape 4 ignorée ?) : action impossible."
        STEP_STATE="utilisateur absent"
        return 1
    fi
}

detect_ssh_service() {
    local units
    units="$(systemctl list-unit-files 'ssh.service' 2>/dev/null || true)"
    if [[ "$units" == *ssh.service* ]]; then SSH_SERVICE="ssh"; else SSH_SERVICE="sshd"; fi
}

detect_ssh_port() {
    SSH_PORT="22"
    if command -v sshd >/dev/null 2>&1; then
        SSH_PORT="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}' || true)"
        SSH_PORT="${SSH_PORT:-22}"
    fi
}

# ==============================================================================
# ÉTAPE 1 : prérequis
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

    command -v apt-get >/dev/null || die "apt-get introuvable : gestionnaire de paquets non supporté."
    log "apt-get disponible."

    if [[ -f "$INPUT" ]]; then
        PUBLIC_KEY="$(head -n1 "$INPUT")"
        log "Clé publique lue depuis le fichier $INPUT (source : ${KEY_SOURCE})."
    else
        PUBLIC_KEY="$INPUT"
        log "Clé publique reçue (source : ${KEY_SOURCE})."
    fi
    # Nettoyage : première ligne seulement, sans retours chariot ni espaces superflus
    PUBLIC_KEY="$(head -n1 <<< "$PUBLIC_KEY" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

    if grep -q 'PRIVATE KEY' <<< "$PUBLIC_KEY$INPUT"; then
        die "Une CLÉ PRIVÉE a été fournie : ne fournissez que la clé PUBLIQUE (fichier .pub)."
    fi

    if ! grep -Eq '^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/=]+( .*)?$' <<< "$PUBLIC_KEY"; then
        die "Le format de la clé publique SSH est invalide."
    fi
    log "Format de la clé publique valide."

    if command -v ssh-keygen >/dev/null 2>&1; then
        local fp
        fp="$(ssh-keygen -l -f - <<< "$PUBLIC_KEY" 2>/dev/null)" \
            || die "ssh-keygen ne reconnaît pas cette clé publique."
        log "Clé reconnue par ssh-keygen : $fp"
    else
        warn "ssh-keygen absent : validation approfondie de la clé impossible pour l'instant."
    fi
}

# ==============================================================================
# ÉTAPE 2 : paquets
# ==============================================================================
step_packages() {
    info "Vérification de l'intégrité de dpkg/apt..."
    if [[ -n "$(dpkg --audit 2>/dev/null)" ]]; then
        warn "Des paquets sont dans un état incohérent : tentative de réparation."
        if dpkg --configure -a; then log "dpkg --configure -a : réparation effectuée."
        else warn "dpkg --configure -a : ÉCHEC."; fi
        if apt_run -f install; then log "apt -f install : dépendances réparées."
        else warn "apt -f install : ÉCHEC."; fi
    else
        log "dpkg : aucun paquet dans un état incohérent."
    fi

    if apt-get check >/dev/null 2>&1; then
        log "apt-get check : base de paquets cohérente."
    else
        warn "apt-get check signale un problème : tentative de réparation."
        apt_run -f install || die "Impossible de réparer la base de paquets (apt -f install a échoué)."
        log "Base de paquets réparée."
    fi

    info "apt update..."
    apt_run update >/dev/null || die "apt update a échoué (réseau ou dépôts inaccessibles ?)."
    log "Index des paquets mis à jour (apt update)."

    if [[ "$UPDATE_PACKAGES" == "yes" ]]; then
        local upgradable cmd="upgrade"
        [[ "$FULL_UPGRADE" == "yes" ]] && cmd="full-upgrade"
        upgradable="$(apt list --upgradable 2>/dev/null | grep -c upgradable || true)"
        if [[ "$upgradable" == "0" ]]; then
            log "Système déjà à jour : aucun paquet à mettre à jour."
        else
            info "${upgradable} paquet(s) à mettre à jour (apt $cmd)..."
            if apt_run "$cmd"; then
                log "apt $cmd : ${upgradable} paquet(s) mis à jour."
            else
                fail "apt $cmd a échoué : relancez 'apt-get -f install' puis 'apt $cmd' manuellement."
            fi
        fi
    else
        warn "Mise à jour des paquets ignorée (UPDATE_PACKAGES=no)."
    fi

    local present=() missing=() pkg
    for pkg in "${REQUIRED_PKGS[@]}"; do
        if dpkg -s "$pkg" 2>/dev/null | grep -q '^Status: install ok installed'; then
            present+=("$pkg ($(dpkg-query -W -f='${Version}' "$pkg"))")
        else
            missing+=("$pkg")
        fi
    done
    if (( ${#present[@]} > 0 )); then log "Paquets requis déjà présents : ${present[*]}"; fi

    if (( ${#missing[@]} > 0 )); then
        warn "Paquets requis manquants : ${missing[*]}"
        info "Installation des paquets manquants..."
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

    if [[ "$AUTOREMOVE" == "yes" ]]; then
        if apt_run autoremove; then log "Paquets inutiles supprimés (apt autoremove)."
        else warn "apt autoremove : ÉCHEC."; fi
    fi

    if [[ -f /var/run/reboot-required ]]; then
        warn "Un redémarrage du serveur est requis (noyau ou bibliothèques mis à jour)."
    fi
}

# ==============================================================================
# ÉTAPE 3 : suppression de l'utilisateur existant (avant recréation)
# ==============================================================================
step_delete_user() {
    if ! id "$USERNAME" >/dev/null 2>&1; then
        log "L'utilisateur $USERNAME n'existe pas : aucune suppression nécessaire."
        return 0
    fi

    # Garde-fou : en mode automatique, la suppression exige un accord explicite
    case "$RECREATE_USER" in
        no)
            warn "RECREATE_USER=no : l'utilisateur existant est conservé (configuration mise à jour à l'étape 4)."
            return 0 ;;
        yes) ;;
        *)
            if [[ "$AUTO_YES" == "yes" ]]; then
                warn "Mode automatique (-y) : suppression refusée sans RECREATE_USER=yes explicite. Utilisateur conservé."
                return 0
            fi ;;
    esac

    local uid gid home groups
    uid="$(id -u "$USERNAME")"
    gid="$(id -g "$USERNAME")"
    home="$(getent passwd "$USERNAME" | cut -d: -f6)"
    groups="$(id -nG "$USERNAME" | tr ' ' ',')"
    log "Utilisateur existant repéré : uid=${uid}, gid=${gid}, home=${home}, groupes=${groups}."

    # --- Garde-fous de sécurité ---
    if [[ "$uid" == "0" ]]; then
        fail "L'utilisateur $USERNAME a l'UID 0 (root) : suppression refusée."; return 0
    fi
    if [[ "${SUDO_USER:-}" == "$USERNAME" || "$(logname 2>/dev/null || true)" == "$USERNAME" ]]; then
        fail "Ce script est lancé depuis le compte $USERNAME : suppression impossible. Utilisez un autre compte administrateur."; return 0
    fi

    # --- 1. Sauvegarde du répertoire personnel (la suppression est annulée si elle échoue) ---
    local backup=""
    if [[ "$BACKUP_HOME" != "yes" ]]; then
        warn "BACKUP_HOME=${BACKUP_HOME} : aucune sauvegarde du répertoire personnel avant suppression."
    elif [[ ! -d "$home" ]]; then
        log "Répertoire personnel $home absent : rien à sauvegarder."
    else
        if ! { mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR"; } 2>/dev/null; then
            fail "Dossier de sauvegarde $BACKUP_DIR inutilisable : suppression ANNULÉE pour ne pas perdre de données."
            return 0
        fi
        backup="$BACKUP_DIR/home-${USERNAME}-$(date -u +%Y%m%dT%H%M%SZ).tar.gz"
        if tar -czpf "$backup" -C "$(dirname "$home")" "$(basename "$home")" 2>/dev/null \
           && tar -tzf "$backup" >/dev/null 2>&1; then
            chmod 600 "$backup"
            log "Sauvegarde de $home : $backup ($(du -h "$backup" | cut -f1), archive vérifiée)."
        else
            rm -f "$backup"
            fail "Sauvegarde de $home impossible : suppression ANNULÉE pour ne pas perdre de données."
            return 0
        fi
    fi

    # --- 2. Arrêt des processus et sessions ---
    local nproc
    nproc="$(pgrep -c -u "$uid" 2>/dev/null || true)"
    if [[ "${nproc:-0}" -gt 0 ]]; then
        warn "${nproc} processus de $USERNAME en cours : arrêt (SIGTERM puis SIGKILL)."
        loginctl terminate-user "$uid" >/dev/null 2>&1 || true
        pkill -TERM -u "$uid" 2>/dev/null || true
        sleep 2
        pkill -KILL -u "$uid" 2>/dev/null || true
        sleep 1
        nproc="$(pgrep -c -u "$uid" 2>/dev/null || true)"
        if [[ "${nproc:-0}" -gt 0 ]]; then
            fail "${nproc} processus de $USERNAME toujours actifs : suppression annulée."; return 0
        fi
        log "Processus et sessions de $USERNAME arrêtés."
    else
        log "Aucun processus actif pour $USERNAME."
    fi

    # --- 3. Règle sudo associée ---
    if [[ -f "/etc/sudoers.d/90-${USERNAME}" ]]; then
        rm -f "/etc/sudoers.d/90-${USERNAME}"
        log "Règle sudo /etc/sudoers.d/90-${USERNAME} supprimée."
    fi

    # --- 4. Suppression du compte ---
    local -a ud=(userdel)
    if [[ "$home" == /home/?* ]]; then
        ud+=(-r)
    else
        warn "Home hors de /home ($home) : le compte est supprimé mais son répertoire est conservé par sécurité."
    fi
    local rc=0 err=""
    err="$("${ud[@]}" "$USERNAME" 2>&1)" || rc=$?
    case "$rc" in
        0)  log "Compte $USERNAME supprimé (${ud[*]})." ;;
        12) warn "userdel n'a pas pu supprimer entièrement $home (${err}) : suppression manuelle."
            if [[ "$home" == /home/?* ]]; then rm -rf --one-file-system -- "$home"; fi ;;
        *)  fail "userdel a échoué (code ${rc}) : ${err}"; return 0 ;;
    esac

    # Groupe résiduel éventuel
    if getent group "$USERNAME" >/dev/null 2>&1; then
        if [[ -z "$(getent group "$USERNAME" | cut -d: -f4)" ]]; then
            if groupdel "$USERNAME" 2>/dev/null; then log "Groupe résiduel $USERNAME supprimé."
            else warn "Impossible de supprimer le groupe résiduel $USERNAME."; fi
        else
            warn "Le groupe $USERNAME existe encore avec des membres : conservé."
        fi
    fi

    # --- 5. Vérifications ---
    if id "$USERNAME" >/dev/null 2>&1; then
        fail "L'utilisateur $USERNAME existe encore après suppression."; return 0
    fi
    log "Vérification : l'utilisateur $USERNAME n'existe plus."
    if [[ "$home" == /home/?* && -e "$home" ]]; then
        fail "Le répertoire $home existe encore après suppression."
    elif [[ "$home" == /home/?* ]]; then
        log "Vérification : le répertoire $home a été supprimé."
    fi

    DELETED_UID="$uid"; DELETED_GID="$gid"; DELETED_BACKUP="$backup"
    log "UID ${uid} / GID ${gid} mémorisés pour la recréation (KEEP_UID=${KEEP_UID})."
    if [[ -n "$backup" ]]; then log "Ancien contenu conservé dans l'archive : $backup (non restauré automatiquement)."; fi
}

# ==============================================================================
# ÉTAPE 4 : utilisateur
# ==============================================================================
step_user() {
    if id "$USERNAME" >/dev/null 2>&1; then
        warn "L'utilisateur $USERNAME existe déjà : sa configuration est simplement mise à jour."
    else
        # useradd (et non adduser) : adduser refuse les majuscules
        local -a ua=(useradd --create-home --shell /bin/bash --comment "IA Cluster user")
        if [[ "$KEEP_UID" == "yes" && -n "$DELETED_UID" ]]; then
            if getent passwd "$DELETED_UID" >/dev/null 2>&1; then
                warn "Ancien UID ${DELETED_UID} déjà attribué à un autre compte : nouvel UID automatique."
            else
                if [[ -n "$DELETED_GID" ]] && ! getent group "$DELETED_GID" >/dev/null 2>&1 \
                   && ! getent group "$USERNAME" >/dev/null 2>&1; then
                    groupadd -g "$DELETED_GID" "$USERNAME"
                    ua+=(-g "$USERNAME")
                    log "Groupe $USERNAME recréé avec son ancien GID ${DELETED_GID}."
                fi
                ua+=(-u "$DELETED_UID")
            fi
        fi
        "${ua[@]}" "$USERNAME"
        log "Utilisateur $USERNAME créé."
        if [[ -n "$DELETED_BACKUP" ]]; then
            log "Recréation propre : l'ancien contenu reste dans l'archive $DELETED_BACKUP."
        fi
    fi

    # Pas de mot de passe utilisable, mais compte NON verrouillé
    # ('*' et non '!' : un compte verrouillé peut être refusé par sshd)
    usermod -p '*' "$USERNAME"
    log "Mot de passe rendu inutilisable : connexion par clé SSH uniquement."

    local entry
    entry="$(getent passwd "$USERNAME" || true)"
    if [[ -n "$entry" ]]; then
        log "Vérification : compte présent (uid=$(id -u "$USERNAME"), home=$(cut -d: -f6 <<< "$entry"), shell=$(cut -d: -f7 <<< "$entry"))."
    else
        fail "L'utilisateur $USERNAME est introuvable après création."
    fi
    local home
    home="$(cut -d: -f6 <<< "$entry")"
    if [[ -d "$home" ]]; then log "Vérification : répertoire personnel $home présent."
    else fail "Le répertoire personnel $home n'existe pas."; fi
}

# ==============================================================================
# ÉTAPE 5 : sudo
# ==============================================================================
step_sudo() {
    require_user || return 0

    usermod -aG sudo "$USERNAME"
    if id -nG "$USERNAME" | grep -qw sudo; then
        log "Utilisateur ajouté au groupe sudo (vérifié)."
    else
        fail "L'utilisateur n'apparaît pas dans le groupe sudo après ajout."
    fi

    local f="/etc/sudoers.d/90-${USERNAME}"
    if [[ "$NOPASSWD" == "yes" ]]; then
        echo "${USERNAME} ALL=(ALL) NOPASSWD:ALL" > "$f"
    else
        echo "${USERNAME} ALL=(ALL) ALL" > "$f"
    fi
    chmod 0440 "$f"
    log "Règle sudo écrite dans $f (NOPASSWD=$NOPASSWD, permissions 0440)."

    if visudo -cf "$f" >/dev/null 2>&1; then
        log "Syntaxe sudoers validée (visudo -cf)."
    else
        rm -f "$f"
        die "Fichier sudoers invalide : $f supprimé."
    fi

    if sudo -l -U "$USERNAME" 2>/dev/null | grep -q 'ALL'; then
        log "Vérification : sudo -l confirme les droits complets pour $USERNAME."
    else
        fail "sudo -l ne confirme pas les droits de $USERNAME."
    fi
}

# ==============================================================================
# ÉTAPE 6 : clé SSH
# ==============================================================================
step_sshkey() {
    require_user || return 0
    local home ssh_dir auth_keys
    home="$(getent passwd "$USERNAME" | cut -d: -f6)"
    ssh_dir="$home/.ssh"
    auth_keys="$ssh_dir/authorized_keys"

    install -d -m 700 -o "$USERNAME" -g "$USERNAME" "$ssh_dir"
    log "Répertoire $ssh_dir créé/vérifié."
    touch "$auth_keys"

    if grep -qxF "$PUBLIC_KEY" "$auth_keys"; then
        warn "La clé était déjà présente dans authorized_keys : aucun doublon ajouté."
    else
        echo "$PUBLIC_KEY" >> "$auth_keys"
        log "Clé publique ajoutée à $auth_keys."
    fi

    # Permissions exigées par sshd (StrictModes)
    chmod go-w "$home"
    chmod 700 "$ssh_dir"
    chmod 600 "$auth_keys"
    chown -R "$USERNAME:$USERNAME" "$ssh_dir"

    local p_dir p_file owner
    p_dir="$(stat -c %a "$ssh_dir")"
    p_file="$(stat -c %a "$auth_keys")"
    owner="$(stat -c %U "$auth_keys")"
    if [[ "$p_dir" == "700" && "$p_file" == "600" && "$owner" == "$USERNAME" ]]; then
        log "Permissions vérifiées : ~/.ssh=$p_dir, authorized_keys=$p_file, propriétaire=$owner."
    else
        fail "Permissions inattendues : ~/.ssh=$p_dir, authorized_keys=$p_file, propriétaire=$owner."
    fi

    if command -v ssh-keygen >/dev/null 2>&1; then
        if ssh-keygen -l -f "$auth_keys" >/dev/null 2>&1; then
            local n
            n="$(grep -cE '^(ssh|ecdsa|sk-)' "$auth_keys" || true)"
            log "authorized_keys valide pour ssh-keygen (${n} clé(s))."
        else
            die "authorized_keys contient une entrée invalide."
        fi
    fi
}

# ==============================================================================
# ÉTAPE 7 : serveur SSH
# ==============================================================================
step_sshd() {
    command -v sshd >/dev/null 2>&1 || die "openssh-server n'est pas installé (étape 2 ignorée ?)."

    ssh-keygen -A >/dev/null 2>&1
    log "Clés d'hôte SSH présentes (ssh-keygen -A)."
    mkdir -p /run/sshd /etc/ssh/sshd_config.d

    local harden_file="/etc/ssh/sshd_config.d/00-ia-cluster.conf"
    if [[ "$HARDEN_SSH" == "yes" ]]; then
        # 00- : prioritaire (sshd garde la première valeur rencontrée)
        cat > "$harden_file" <<EOF
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF
        log "Durcissement appliqué : $harden_file (authentification par mot de passe désactivée)."
        if ! grep -Eqi '^\s*Include\s+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config; then
            warn "sshd_config n'a pas de directive Include : durcissement ajouté directement au fichier principal (sauvegarde créée)."
            cp -a /etc/ssh/sshd_config "/etc/ssh/sshd_config.bak.$(date +%s)"
            cat "$harden_file" >> /etc/ssh/sshd_config
        fi
    else
        log "Aucun durcissement demandé : configuration SSH existante conservée."
    fi

    if sshd -t 2>/dev/null; then
        log "Configuration sshd valide (sshd -t)."
    else
        local err
        err="$(sshd -t 2>&1 || true)"
        rm -f "$harden_file"
        die "Configuration sshd invalide (durcissement annulé) : $err"
    fi

    detect_ssh_service
    try "Service $SSH_SERVICE activé au démarrage." systemctl enable "$SSH_SERVICE" || true
    systemctl daemon-reload
    if systemctl is-enabled ssh.socket >/dev/null 2>&1; then
        try "ssh.socket (activation par socket) activé." systemctl enable --now ssh.socket || true
    fi

    if systemctl restart "$SSH_SERVICE" 2>/dev/null; then
        sleep 1
        log "Service $SSH_SERVICE redémarré."
    else
        fail "Le redémarrage du service $SSH_SERVICE a échoué."
    fi

    if systemctl is-active --quiet "$SSH_SERVICE"; then
        log "Vérification : le service $SSH_SERVICE est actif."
    else
        fail "Le service $SSH_SERVICE n'est pas actif. Dernières lignes du journal :"
        journalctl -u "$SSH_SERVICE" -n 10 --no-pager 2>/dev/null | sed 's/^/        /' || true
    fi
}

# ==============================================================================
# ÉTAPE 8 : pare-feu
# ==============================================================================
step_firewall() {
    detect_ssh_port
    log "Port SSH détecté dans la configuration : ${SSH_PORT}/tcp."

    local status=""
    if command -v ufw >/dev/null 2>&1; then status="$(ufw status 2>/dev/null || true)"; fi

    if [[ "$status" == *"Status: active"* ]]; then
        if ufw allow "${SSH_PORT}/tcp" >/dev/null 2>&1; then
            log "UFW actif : règle ajoutée pour ${SSH_PORT}/tcp."
            if ufw status 2>/dev/null | grep -Eq "^${SSH_PORT}(/tcp)?[[:space:]]+ALLOW"; then
                log "Vérification : la règle ALLOW ${SSH_PORT}/tcp est bien présente dans UFW."
            else
                warn "La règle ajoutée n'apparaît pas clairement dans « ufw status » : vérifiez manuellement."
            fi
        else
            fail "Impossible d'ajouter la règle UFW pour ${SSH_PORT}/tcp."
        fi
    elif command -v ufw >/dev/null 2>&1; then
        log "UFW installé mais inactif : aucune règle nécessaire."
    else
        log "UFW absent : aucune règle nécessaire."
    fi
}

# ==============================================================================
# ÉTAPE 9 : vérifications finales
# ==============================================================================
check() {  # check "description" commande...
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then log "$desc"; else fail "ÉCHEC : $desc"; fi
}

step_verify() {
    detect_ssh_service
    detect_ssh_port

    local home ssh_dir auth_keys
    home="$(getent passwd "$USERNAME" 2>/dev/null | cut -d: -f6 || true)"
    home="${home:-/home/$USERNAME}"
    ssh_dir="$home/.ssh"
    auth_keys="$ssh_dir/authorized_keys"

    check "Utilisateur $USERNAME existe"               id "$USERNAME"
    check "Utilisateur dans le groupe sudo"            bash -c "id -nG '$USERNAME' | grep -qw sudo"
    check "Droits sudo effectifs"                      bash -c "sudo -l -U '$USERNAME' | grep -q 'ALL'"
    check "Clé publique présente dans authorized_keys" grep -qxF "$PUBLIC_KEY" "$auth_keys"
    check "Permissions authorized_keys = 600"          bash -c "[[ \$(stat -c %a '$auth_keys') == 600 ]]"
    check "Permissions ~/.ssh = 700"                   bash -c "[[ \$(stat -c %a '$ssh_dir') == 700 ]]"
    check "Configuration sshd valide (sshd -t)"        sshd -t
    check "Service $SSH_SERVICE actif"                 systemctl is-active --quiet "$SSH_SERVICE"
    check "Service SSH activé au démarrage"            bash -c "systemctl is-enabled --quiet $SSH_SERVICE || systemctl is-enabled --quiet ssh.socket"

    local listening
    listening="$(ss -tln 2>/dev/null || true)"
    if grep -qE "[:.]${SSH_PORT}[[:space:]]" <<< "$listening"; then
        log "Port ${SSH_PORT}/tcp en écoute."
    else
        fail "ÉCHEC : le port ${SSH_PORT}/tcp n'est pas en écoute."
    fi

    # Configuration effective de sshd pour CET utilisateur
    local eff
    eff="$(sshd -T -C "user=${USERNAME},host=localhost,addr=127.0.0.1" 2>/dev/null || true)"

    if grep -qi '^pubkeyauthentication yes' <<< "$eff"; then
        log "PubkeyAuthentication activée (configuration effective)."
    else
        fail "ÉCHEC : PubkeyAuthentication désactivée dans la configuration effective."
    fi

    if grep -Eqi '^authorizedkeysfile .*\.ssh/authorized_keys' <<< "$eff"; then
        log "AuthorizedKeysFile inclut .ssh/authorized_keys."
    else
        warn "AuthorizedKeysFile ne semble pas inclure .ssh/authorized_keys : $(grep -i '^authorizedkeysfile' <<< "$eff" || echo 'valeur introuvable')"
    fi

    if [[ "$HARDEN_SSH" == "yes" ]]; then
        if grep -qi '^passwordauthentication no' <<< "$eff"; then
            log "Authentification par mot de passe désactivée (configuration effective)."
        else
            fail "ÉCHEC : PasswordAuthentication est toujours actif (un autre fichier de config prend le dessus ?)."
        fi
    fi

    local allowusers allowgroups denyusers
    allowusers="$(awk '$1=="allowusers"{$1="";print}' <<< "$eff")"
    denyusers="$(awk '$1=="denyusers"{$1="";print}' <<< "$eff")"
    allowgroups="$(awk '$1=="allowgroups"{$1="";print}' <<< "$eff")"

    local restricted=no
    if [[ -n "$allowusers" ]]; then
        restricted=yes
        if grep -qE "(^| )${USERNAME}( |$)" <<< "$allowusers"; then log "AllowUsers inclut $USERNAME."
        else fail "ÉCHEC : AllowUsers est défini et n'inclut pas $USERNAME :$allowusers"; fi
    fi
    if [[ -n "$denyusers" ]]; then
        restricted=yes
        if grep -qwF "$USERNAME" <<< "$denyusers"; then fail "ÉCHEC : $USERNAME figure dans DenyUsers."
        else log "DenyUsers ne bloque pas $USERNAME."; fi
    fi
    if [[ -n "$allowgroups" ]]; then
        restricted=yes
        local ug g match=no
        ug="$(id -nG "$USERNAME" 2>/dev/null || true)"
        for g in $allowgroups; do
            if [[ " $ug " == *" $g "* ]]; then match=yes; fi
        done
        if [[ "$match" == "yes" ]]; then log "AllowGroups : $USERNAME appartient à un groupe autorisé."
        else fail "ÉCHEC : AllowGroups défini et $USERNAME n'appartient à aucun groupe autorisé :$allowgroups"; fi
    fi
    if [[ "$restricted" == "no" ]]; then log "Aucune restriction AllowUsers/AllowGroups/DenyUsers sur $USERNAME."; fi

    if [[ -f /var/run/reboot-required ]]; then
        warn "Un redémarrage est requis (mise à jour noyau / bibliothèques)."
    fi
}

# ==============================================================================
# ÉTAPE 10 : envoi des données de connexion au premier nœud
# ==============================================================================
json_escape() {
    local s="$*"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    s="${s//$'\r'/}"
    s="${s//$'\n'/\\n}"
    printf '%s' "$s"
}

first_node_url() {
    local host="$FIRST_NODE_ADDR"
    if [[ "$host" == *:* && "$host" != \[* ]]; then host="[$host]"; fi   # adresse IPv6
    printf '%s://%s:%s%s' "$FIRST_NODE_PROTO" "$host" "$FIRST_NODE_PORT" "$FIRST_NODE_PATH"
}

step_notify() {
    require_user || return 0
    [[ -n "$PUBLIC_KEY" ]] || die "Clé publique introuvable (étape 1 non exécutée ?)."
    detect_ssh_port

    # --- Collecte des informations du nœud ------------------------------------
    local ts host fqdn primary_ip all_ips os_name ip ips_json=""
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    host="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo inconnu)"
    fqdn="$(hostname -f 2>/dev/null || echo "$host")"
    all_ips="$(hostname -I 2>/dev/null || true)"
    primary_ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)"
    primary_ip="${primary_ip:-${all_ips%% *}}"
    primary_ip="${primary_ip:-inconnue}"
    os_name="$( . /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-}" || true )"
    for ip in $all_ips; do ips_json+="${ips_json:+, }\"$(json_escape "$ip")\""; done
    log "Données du nœud collectées : ${host} (${primary_ip}), port SSH ${SSH_PORT}."

    # --- Clé publique de l'utilisateur ----------------------------------------
    local home auth_keys key_installed=false key_fp=""
    home="$(getent passwd "$USERNAME" | cut -d: -f6)"
    auth_keys="$home/.ssh/authorized_keys"
    if grep -qxF "$PUBLIC_KEY" "$auth_keys" 2>/dev/null; then
        key_installed=true
        log "Vérification : la clé publique est bien installée pour $USERNAME."
    else
        warn "La clé publique n'est pas dans $auth_keys : le message l'indiquera (installed=false)."
    fi
    key_fp="$(ssh-keygen -l -f - <<< "$PUBLIC_KEY" 2>/dev/null | awk '{print $2}' || true)"
    if [[ -n "$key_fp" ]]; then log "Empreinte de la clé publique de l'utilisateur : $key_fp"
    else warn "Empreinte de la clé publique non calculée (ssh-keygen indisponible ?)."; fi

    # --- Clés d'hôte du serveur (utiles pour known_hosts côté premier nœud) ----
    local hk_json="" hkf hk_type hk_line hk_fp hk_count=0
    for hkf in /etc/ssh/ssh_host_*_key.pub; do
        [[ -f "$hkf" ]] || continue
        hk_type="$(cut -d' ' -f1 "$hkf")"
        hk_line="$(cut -d' ' -f1,2 "$hkf")"
        hk_fp="$(ssh-keygen -l -f "$hkf" 2>/dev/null | awk '{print $2}' || true)"
        hk_json+="${hk_json:+, }{\"type\": \"$(json_escape "$hk_type")\", \"public_key\": \"$(json_escape "$hk_line")\", \"fingerprint\": \"$(json_escape "$hk_fp")\"}"
        hk_count=$((hk_count+1))
    done
    log "Clés d'hôte SSH incluses dans le message : ${hk_count}."

    # --- Composition du message -----------------------------------------------
    local conn_cmd sudo_mode setup_status status_txt msg_text
    conn_cmd="ssh -i <cle_privee> ${USERNAME}@${primary_ip} -p ${SSH_PORT}"
    if [[ "$NOPASSWD" == "yes" ]]; then sudo_mode="sans mot de passe (NOPASSWD)"; else sudo_mode="avec mot de passe"; fi
    if (( FAILS > 0 )); then setup_status="problems"; status_txt="${FAILS} problème(s) rencontré(s)"
    else setup_status="ok"; status_txt="aucun problème"; fi

    msg_text="$(cat <<EOF
Nœud ${host} (${primary_ip}) : utilisateur ${USERNAME} configuré le ${ts}
Utilisateur  : ${USERNAME} (sudo ${sudo_mode})
Connexion    : ${conn_cmd}
Clé publique SSH associée : ${PUBLIC_KEY}
Empreinte de la clé       : ${key_fp:-inconnue}
Installation du nœud      : ${status_txt}
EOF
)"

    # --- Copie locale du message (JSON) ---------------------------------------
    local dir="/var/log/ia-cluster-setup" file
    mkdir -p "$dir"; chmod 750 "$dir"
    file="$dir/connection-info-${host}-$(date -u +%Y%m%dT%H%M%SZ).json"
    (
        umask 027
        cat > "$file" <<EOF
{
  "event": "ia_cluster_user_configured",
  "timestamp": "${ts}",
  "message": "$(json_escape "$msg_text")",
  "node": {
    "hostname": "$(json_escape "$host")",
    "fqdn": "$(json_escape "$fqdn")",
    "primary_ip": "$(json_escape "$primary_ip")",
    "ip_addresses": [${ips_json}],
    "os": "$(json_escape "$os_name")"
  },
  "ssh": {
    "port": ${SSH_PORT},
    "user": "$(json_escape "$USERNAME")",
    "connection_command": "$(json_escape "$conn_cmd")",
    "host_keys": [${hk_json}]
  },
  "user": {
    "name": "$(json_escape "$USERNAME")",
    "sudo": "$(if [[ "$NOPASSWD" == "yes" ]]; then echo NOPASSWD; else echo password; fi)",
    "public_key": "$(json_escape "$PUBLIC_KEY")",
    "public_key_fingerprint": "$(json_escape "$key_fp")",
    "public_key_installed": ${key_installed}
  },
  "setup": {
    "script_version": "${SCRIPT_VERSION}",
    "status": "${setup_status}",
    "warnings": ${WARNS},
    "problems": ${FAILS}
  }
}
EOF
    )
    log "Copie locale du message enregistrée : $file (permissions 640)."

    if command -v python3 >/dev/null 2>&1; then
        if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$file" 2>/dev/null; then
            log "Vérification : le message JSON est syntaxiquement valide."
        else
            fail "Le message JSON généré est invalide : envoi annulé (voir $file)."
            return 0
        fi
    fi

    echo
    echo -e "\e[1mMessage de connexion :\e[0m"
    sed 's/^/   /' <<< "$msg_text"
    echo

    # --- Envoi au premier nœud -----------------------------------------------
    if [[ -z "$FIRST_NODE_ADDR" ]]; then
        warn "Adresse du premier nœud inconnue (FIRST_NODE_ADDR vide) : message non envoyé (copie locale : $file)."
        return 0
    fi

    if ! [[ "$FIRST_NODE_ADDR" =~ ^[][A-Za-z0-9._:-]+$ ]]; then
        fail "FIRST_NODE_ADDR contient des caractères non autorisés : message non envoyé."; return 0
    fi
    if ! [[ "$FIRST_NODE_PORT" =~ ^[0-9]{1,5}$ ]]; then
        fail "FIRST_NODE_PORT invalide ($FIRST_NODE_PORT) : message non envoyé."; return 0
    fi
    if ! [[ "$FIRST_NODE_PATH" =~ ^/[A-Za-z0-9._~/%-]*$ ]]; then
        fail "FIRST_NODE_PATH invalide ($FIRST_NODE_PATH) : message non envoyé."; return 0
    fi
    if [[ "$FIRST_NODE_PROTO" != "http" && "$FIRST_NODE_PROTO" != "https" ]]; then
        fail "FIRST_NODE_PROTO doit valoir http ou https : message non envoyé."; return 0
    fi

    if ! command -v curl >/dev/null 2>&1; then
        warn "curl absent : tentative d'installation."
        if apt_run install curl >/dev/null 2>&1; then log "curl installé."
        else fail "Impossible d'installer curl : message non envoyé (copie locale : $file)."; return 0; fi
    fi

    local url
    url="$(first_node_url)"

    local resp errf hdr="" code="000" err_txt body_txt
    resp="$(mktemp)"; errf="$(mktemp)"
    local -a curl_args=(-sS --connect-timeout 10 --max-time 30 --retry 2 --retry-delay 2 --retry-connrefused
                        -o "$resp" -w '%{http_code}' -X POST
                        -H 'Content-Type: application/json' --data-binary "@${file}")

    if [[ -n "$FIRST_NODE_TOKEN" ]]; then
        hdr="$(mktemp)"; chmod 600 "$hdr"          # le jeton ne transite pas dans la liste des processus
        printf 'Authorization: Bearer %s\n' "$FIRST_NODE_TOKEN" > "$hdr"
        curl_args+=(-H "@${hdr}")
        if [[ "$FIRST_NODE_PROTO" == "http" ]]; then
            warn "Le jeton d'authentification est envoyé en clair (HTTP) : utilisez https si possible."
        fi
    fi
    if [[ "$FIRST_NODE_INSECURE" == "yes" ]]; then
        curl_args+=(-k)
        warn "Vérification du certificat TLS désactivée (FIRST_NODE_INSECURE=yes)."
    fi

    info "Envoi du message à ${url} ..."
    code="$(curl "${curl_args[@]}" "$url" 2>"$errf" || true)"
    code="${code:-000}"
    err_txt="$(head -n1 "$errf" | head -c 200)"      # 1re ligne seulement (curl répète l'erreur à chaque tentative)
    body_txt="$(head -c 150 "$resp" | tr '\n\r' '  ')"
    rm -f "$resp" "$errf" ${hdr:+"$hdr"}

    if [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
        log "Message envoyé au premier nœud ${FIRST_NODE_ADDR} (HTTP ${code})."
        if [[ -n "${body_txt// /}" ]]; then log "Réponse du premier nœud : ${body_txt}"; fi
    else
        fail "Échec de l'envoi au premier nœud ${FIRST_NODE_ADDR} (HTTP ${code})${err_txt:+ : ${err_txt}}${body_txt:+ — réponse : ${body_txt}}"
        local auth_hint=""
        if [[ -n "$FIRST_NODE_TOKEN" ]]; then auth_hint=" -H 'Authorization: Bearer <jeton>'"; fi
        echo "        Pour renvoyer le message plus tard :"
        echo "        curl -X POST -H 'Content-Type: application/json'${auth_hint} --data-binary @${file} '${url}'"
    fi
}

# ==============================================================================
# DÉROULEMENT
# ==============================================================================
echo -e "\e[1mConfiguration de l'utilisateur $USERNAME\e[0m   (${SCRIPT_NAME} v${SCRIPT_VERSION}, ${SCRIPT_DATE})"
echo "Chaque étape demande une confirmation, puis affiche un résumé de ce qui a été fait."

run_step 1 "Vérifications préalables" "\
• Détecter le système (Ubuntu attendu) et la présence d'apt-get
• Lire et valider la clé publique SSH fournie (format + ssh-keygen -l)
  Source de la clé : ${KEY_SOURCE}
• Aucune modification du système n'est faite à cette étape" \
    step_prereq yes

pkg_desc="\
• Vérifier l'intégrité de dpkg/apt (dpkg --audit, apt-get check) et réparer si besoin
• Mettre à jour l'index des paquets (apt update)"
if [[ "$UPDATE_PACKAGES" == "yes" ]]; then
    if [[ "$FULL_UPGRADE" == "yes" ]]; then up="apt full-upgrade"; else up="apt upgrade"; fi
    pkg_desc+=$'\n'"• Mettre à jour tous les paquets installés ($up) — peut prendre plusieurs minutes"
else
    pkg_desc+=$'\n'"• (Mise à jour des paquets désactivée : UPDATE_PACKAGES=no)"
fi
pkg_desc+=$'\n'"• Vérifier/installer les paquets requis : ${REQUIRED_PKGS[*]}"
if [[ "$AUTOREMOVE" == "yes" ]]; then
    pkg_desc+=$'\n'"• Supprimer les paquets devenus inutiles (apt autoremove)"
fi
run_step 2 "Vérification et mise à jour des paquets" "$pkg_desc" step_packages

if id "$USERNAME" >/dev/null 2>&1; then
    del_desc="\
• ⚠ L'utilisateur $USERNAME EXISTE DÉJÀ (uid=$(id -u "$USERNAME"), home=$(getent passwd "$USERNAME" | cut -d: -f6))
• Sauvegarder son répertoire personnel dans ${BACKUP_DIR} (BACKUP_HOME=${BACKUP_HOME})
• Arrêter ses processus et sessions, retirer /etc/sudoers.d/90-${USERNAME}
• Supprimer le compte et son répertoire personnel (userdel -r)
• Il sera recréé à l'étape 4 (ne passez pas l'étape 4 !), avec ses anciens UID/GID si possible (KEEP_UID=${KEEP_UID})
  Répondez « n » pour CONSERVER l'utilisateur existant et seulement mettre à jour sa configuration."
    run_step 3 "Suppression de l'utilisateur existant $USERNAME" "$del_desc" step_delete_user
else
    echo
    echo -e "\e[1;34m━━━ Étape 3/${TOTAL_STEPS} : Suppression de l'utilisateur existant ━━━\e[0m"
    info "L'utilisateur $USERNAME n'existe pas : étape sans objet."
    STEP_RESULTS+=("Étape 3 – Suppression de l'utilisateur existant : SANS OBJET (utilisateur absent)")
fi

run_step 4 "Création de l'utilisateur $USERNAME" "\
• Créer l'utilisateur $USERNAME avec son répertoire /home et le shell /bin/bash (useradd)
• Rendre le mot de passe inutilisable : connexion par clé SSH uniquement (usermod -p '*')
• Si l'utilisateur existe déjà, seule sa configuration est mise à jour" \
    step_user

if [[ "$NOPASSWD" == "yes" ]]; then sudo_mode="SANS mot de passe (NOPASSWD)"; else sudo_mode="avec mot de passe"; fi
run_step 5 "Droits root via sudo" "\
• Ajouter $USERNAME au groupe 'sudo'
• Créer /etc/sudoers.d/90-${USERNAME} : sudo ${sudo_mode}
• Valider la syntaxe avec visudo -cf (le fichier est supprimé s'il est invalide)" \
    step_sudo

run_step 6 "Installation de la clé publique SSH" "\
• Créer ~${USERNAME}/.ssh (700) et authorized_keys (600)
• Ajouter la clé publique si elle n'y est pas déjà
• Appliquer les permissions/propriétaire exigés par sshd (StrictModes)" \
    step_sshkey

ssh_desc="\
• S'assurer que les clés d'hôte SSH existent (ssh-keygen -A)"
if [[ "$HARDEN_SSH" == "yes" ]]; then
    ssh_desc+=$'\n'"• DURCISSEMENT : désactiver l'authentification par mot de passe (00-ia-cluster.conf)"
    ssh_desc+=$'\n'"  ⚠ Risque de perte d'accès si votre clé ne fonctionne pas : gardez une session ouverte"
fi
ssh_desc+=$'\n'"• Valider la configuration (sshd -t), puis activer et redémarrer le service SSH"
run_step 7 "Configuration et démarrage du serveur SSH" "$ssh_desc" step_sshd

run_step 8 "Pare-feu" "\
• Si UFW est actif : autoriser le port SSH (ufw allow <port>/tcp)
• Sinon : aucune modification" \
    step_firewall

run_step 9 "Vérifications finales" "\
• Contrôler utilisateur, groupe sudo, droits sudo, clé et permissions
• Contrôler sshd : configuration, service actif, port en écoute
• Contrôler la configuration effective pour $USERNAME (PubkeyAuthentication, AllowUsers/Groups, DenyUsers…)
• Aucune modification du système n'est faite à cette étape" \
    step_verify

if [[ -n "$FIRST_NODE_ADDR" ]]; then
    notify_target="$(first_node_url)"
    notify_desc="\
• Collecter les données de connexion de ce nœud (nom, IP, port SSH, clés d'hôte)
• Composer un message JSON : utilisateur $USERNAME, sa clé publique SSH, commande de connexion
• Enregistrer une copie locale dans /var/log/ia-cluster-setup/
• Envoyer le message en POST vers le premier nœud : ${notify_target}"
    if [[ -n "$FIRST_NODE_TOKEN" ]]; then notify_desc+=$'\n'"  (avec jeton d'authentification Bearer)"; fi
else
    notify_desc="\
• Collecter les données de connexion de ce nœud (nom, IP, port SSH, clés d'hôte)
• Composer un message JSON : utilisateur $USERNAME, sa clé publique SSH, commande de connexion
• Enregistrer une copie locale dans /var/log/ia-cluster-setup/
• Adresse du premier nœud inconnue (FIRST_NODE_ADDR vide) : le message sera seulement
  affiché et enregistré localement, aucun envoi réseau"
fi
run_step 10 "Envoi des données de connexion au premier nœud" "$notify_desc" step_notify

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

echo
echo "  Utilisateur : $USERNAME"
echo "  Connexion   : ssh -i <cle_privee> ${USERNAME}@<IP_DU_SERVEUR> -p ${SSH_PORT}"
echo "  Total       : ${WARNS} avertissement(s), ${FAILS} problème(s)"

if (( FAILS > 0 )); then
    echo -e "\n\e[31mDes problèmes ont été rencontrés : corrigez-les avant de fermer votre session actuelle.\e[0m"
    exit 1
fi
echo -e "\n\e[32mTerminé.\e[0m Conseil : testez la connexion depuis un autre terminal avant de fermer cette session."
