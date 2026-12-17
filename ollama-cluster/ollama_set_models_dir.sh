#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Fichier : ollama_set_models_dir.sh
# Paquet  : ollama-cluster 2.2.0 (2026-12-16)
# Modifié : 2026-12-16   (dernière modification du contenu de ce fichier)
# Rôle    : Applique OLLAMA_MODELS au service systemd ollama (migration optionnelle)
# Où      : master (là où Ollama stocke les modèles)
# ---------------------------------------------------------------------------
# Applique OLLAMA_MODELS (config.env) au SERVICE systemd ollama : crée le dossier, migre
# éventuellement les modèles existants, écrit un override systemd, puis redémarre le service.
# Avec --migrate, propose ensuite de SUPPRIMER l'ancien dossier, après vérification de la copie
# et approbation explicite de l'utilisateur (jamais automatique, même avec --yes).
# À lancer sur la machine qui télécharge les modèles (typiquement le master).
set -euo pipefail
source "$(dirname "$0")/lib_common.sh"
extract_config_opt "$@"; set -- ${REST_ARGS[@]+"${REST_ARGS[@]}"}   # --config FICHIER (ou CONFIG_FILE=...)
load_config                                                         # défaut : config.env à côté des scripts

MIGRATE=0; YES=0; FROM=""
DROPIN_DIR="${SYSTEMD_DROPIN_DIR:-/etc/systemd/system/ollama.service.d}"
DROPIN_FILE="$DROPIN_DIR/zz-models-dir.conf"      # "zz-" : appliqué après les autres drop-ins

usage() {
    cat <<'USAGE'
Usage : ollama_set_models_dir.sh [options]

Lit OLLAMA_MODELS dans config.env (chemin absolu, doit être renseigné) et l'applique au
service systemd ollama.

  --from DIR   dossier SOURCE de la migration (implique --migrate), à indiquer quand les modèles ne
               sont pas dans le dossier du service, par exemple ceux d'un utilisateur :
               --from /home/ayman/.ollama/models   (doit contenir manifests/ et blobs/)
  --migrate    copie les modèles de l'ancien dossier (celui du service, ou --from) vers le nouveau. Une fois la copie vérifiée
               (mêmes fichiers, mêmes tailles), propose de supprimer l'ancien dossier : il faut
               alors taper SUPPRIMER. Sans réponse explicite, l'ancien dossier est conservé.
  -y, --yes    ne pas demander la confirmation de l'arrêt du service (ne valide JAMAIS la suppression)
  --config FICHIER  fichier de configuration (défaut : config.env à côté du script)
  -h, --help   cette aide

Le service est arrêté pendant l'opération (les modèles chargés en mémoire sont déchargés).
Si la copie échoue ou est interrompue, la configuration reste inchangée et le service est relancé.
USAGE
}
while [ $# -gt 0 ]; do
    case "$1" in
        --migrate) MIGRATE=1 ;;
        --from)
            [ $# -ge 2 ] || { usage >&2; exit 2; }
            FROM="$2"; MIGRATE=1; shift ;;
        -y|--yes) YES=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Option inconnue : $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

if [ -z "${OLLAMA_MODELS:-}" ]; then
    echo "❌ OLLAMA_MODELS n'est pas renseigné dans $SCRIPT_DIR/config.env." >&2
    echo "   Choisis un dossier (chemin absolu) sur un disque qui a assez de place, puis dans config.env :" >&2
    echo '       OLLAMA_MODELS="/data/ollama/models"' >&2
    echo "   (ou sans éditer le fichier : OLLAMA_MODELS=/data/ollama/models ./ollama_set_models_dir.sh --migrate)" >&2
    echo "   Espace libre / taille / point de montage :" >&2
    df -h -x tmpfs -x devtmpfs -x squashfs -x overlay --output=avail,size,target 2>/dev/null \
        | grep -v -e '/boot' -e '/snap' -e '/run' -e '/sys' | sed 's/^/     /' >&2 || true
    exit 1
fi
require_config OLLAMA_MODELS
case "$OLLAMA_MODELS" in
    /*) ;;
    *) echo "❌ OLLAMA_MODELS doit être un chemin absolu (reçu : $OLLAMA_MODELS)" >&2; exit 1 ;;
esac
NEW="${OLLAMA_MODELS%/}"

SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"

if ! command -v systemctl >/dev/null 2>&1 || ! systemctl list-unit-files ollama.service 2>/dev/null | grep -q '^ollama.service'; then
    echo "❌ Pas de service systemd 'ollama' sur cette machine." >&2
    echo "   Pour un serveur lancé à la main, OLLAMA_MODELS de config.env suffit : model_upload_ollama.sh" >&2
    echo "   l'exporte avant de lancer 'ollama serve'." >&2
    exit 1
fi
if pgrep -f '(^|/)ollama pull' >/dev/null 2>&1; then
    echo "❌ Un 'ollama pull' est en cours : attends sa fin avant de changer de dossier." >&2
    exit 1
fi

# Dossier actuellement utilisé par le service
OLD="$(systemctl show ollama.service -p Environment --value 2>/dev/null | tr ' ' '\n' | sed -n 's/^"\{0,1\}OLLAMA_MODELS=//p' | tr -d '"' | head -n 1)"
OLD="${OLD:-/usr/share/ollama/.ollama/models}"
OLD="${OLD%/}"
SERVICE_OLD="$OLD"

# --from : source explicite (modèles d'un utilisateur, autre disque...)
if [ -n "$FROM" ]; then
    case "$FROM" in /*) ;; *) echo "❌ --from attend un chemin absolu (reçu : $FROM)" >&2; exit 1 ;; esac
    OLD="${FROM%/}"
    if [ ! -d "$OLD/manifests" ] || [ ! -d "$OLD/blobs" ]; then
        echo "❌ $OLD n'est pas un dossier de modèles Ollama (manifests/ et blobs/ attendus)." >&2
        exit 1
    fi
fi

free_of() {
    local d="$1"
    while [ ! -d "$d" ] && [ "$d" != "/" ]; do d="$(dirname "$d")"; done
    df -Pk "$d" | awk 'NR==2 {printf "%d", $4/1024/1024}'
}
list_files() { $SUDO find "$1" -type f -printf '%P\t%s\n' | LC_ALL=C sort; }   # "chemin<TAB>taille"
as_ollama() { if [ -n "$SUDO" ]; then sudo -u ollama "$@"; else runuser -u ollama -- "$@"; fi; }

# Un dossier ne peut pas être copié dans lui-même (ni l'inverse)
if [ "$MIGRATE" = 1 ] && [ "$OLD" != "$NEW" ]; then
    case "$NEW/" in "$OLD/"*) echo "❌ Le nouveau dossier est dans l'ancien ($NEW dans $OLD) : migration impossible." >&2; exit 1 ;; esac
    case "$OLD/" in "$NEW/"*) echo "❌ L'ancien dossier est dans le nouveau ($OLD dans $NEW) : migration impossible." >&2; exit 1 ;; esac
fi

if [ -n "$FROM" ]; then
    echo "Service ollama : dossier actuel  $SERVICE_OLD"
    echo "Source copiée  :                 $OLD"
else
    echo "Service ollama : dossier actuel  $OLD"
fi
echo "                 nouveau dossier $NEW (libre : $(free_of "$NEW") Go)"
if [ "$OLD" = "$NEW" ]; then
    echo "Le service utilise déjà ce dossier ; je vérifie seulement la configuration."
    MIGRATE=0
fi
if [ "$MIGRATE" = 1 ]; then
    if [ -d "$OLD" ]; then
        echo "Migration : copie de $OLD vers $NEW ($($SUDO du -sh "$OLD" 2>/dev/null | cut -f1))."
        echo "            Ensuite, la suppression de l'ancien dossier te sera proposée (jamais automatique)."
    else
        echo "Migration demandée mais $OLD n'existe pas : rien à copier."
        MIGRATE=0
    fi
fi

# Place nécessaire : la copie occupe autant d'espace que la source (+5 % de marge)
if [ "$MIGRATE" = 1 ]; then
    need_gb=$(( ($($SUDO du -sk "$OLD" 2>/dev/null | cut -f1) + 1048575) / 1048576 ))
    free_gb="$(free_of "$NEW")"
    echo "                 espace nécessaire : ≈ ${need_gb} Go"
    if [ "$free_gb" -lt $(( need_gb + need_gb / 20 )) ]; then
        echo "❌ Espace insuffisant sur la destination : $free_gb Go libres pour ≈ $need_gb Go à copier." >&2
        exit 1
    fi
    # Un serveur lancé par un utilisateur peut écrire dans la source pendant la copie
    other="$(ps -eo user:32=,args= 2>/dev/null | awk '$2 ~ /(^|\/)ollama$/ && $3 == "serve" && $1 != "ollama" {print $1}' | sort -u | tr '\n' ' ')"
    [ -n "$other" ] && echo "⚠️  Un 'ollama serve' lancé par : $other tourne ; si c'est le propriétaire de la source, arrête-le avant (./llm_services.sh --stop)." >&2
fi

if [ "$YES" = 0 ]; then
    if [ ! -t 0 ]; then echo "Entrée non interactive : ajoute --yes pour confirmer." >&2; exit 1; fi
    read -r -p "Arrêter le service ollama et appliquer ce changement ? [o/N] " r || r=""
    [[ "$r" =~ ^(o|O|y|Y|oui|yes)$ ]] || { echo "Annulé."; exit 1; }
fi

# Si quoi que ce soit échoue ou est interrompu pendant que le service est arrêté, on le relance
SERVICE_STOPPED=0
restart_on_exit() {
    if [ "$SERVICE_STOPPED" = 1 ]; then
        echo "⚠️  Interruption : redémarrage du service ollama (configuration inchangée si le drop-in n'est pas écrit)." >&2
        $SUDO systemctl start ollama || true
    fi
}
trap restart_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "→ arrêt du service"
$SUDO systemctl stop ollama
SERVICE_STOPPED=1

echo "→ création du dossier $NEW"
$SUDO mkdir -p "$NEW"
if id ollama >/dev/null 2>&1; then $SUDO chown ollama:ollama "$NEW"; else echo "⚠️  utilisateur 'ollama' introuvable : propriétaire inchangé." >&2; fi
$SUDO chmod 755 "$NEW"

# Copie AVANT d'écrire l'override : en cas d'échec, la configuration reste celle d'origine
MIGRATED=0
if [ "$MIGRATE" = 1 ]; then
    echo "→ copie des modèles (peut durer longtemps ; Ctrl+C pour annuler sans rien changer)"
    if command -v rsync >/dev/null 2>&1; then
        copy_cmd=($SUDO rsync -a --info=progress2 "$OLD/" "$NEW/")
    else
        copy_cmd=($SUDO cp -a "$OLD/." "$NEW/")
    fi
    if ! "${copy_cmd[@]}"; then
        echo "❌ Échec de la copie : configuration inchangée, le service est relancé avec l'ancien dossier ($OLD)." >&2
        exit 1
    fi
    if id ollama >/dev/null 2>&1; then $SUDO chown -R ollama:ollama "$NEW"; fi
    MIGRATED=1
fi

echo "→ override systemd : $DROPIN_FILE"
$SUDO mkdir -p "$DROPIN_DIR"
printf '[Service]\nEnvironment="OLLAMA_MODELS=%s"\n' "$NEW" | $SUDO tee "$DROPIN_FILE" >/dev/null

echo "→ rechargement et démarrage du service"
$SUDO systemctl daemon-reload
$SUDO systemctl start ollama
SERVICE_STOPPED=0

# Vérifications
ok=0
for _ in $(seq 1 15); do
    if ollama list >/dev/null 2>&1; then ok=1; break; fi
    sleep 1
done
echo
if [ "$ok" = 1 ]; then
    n="$(ollama list | awk 'NR>1' | wc -l)"
    echo "✅ Service ollama démarré : $n modèle(s) visible(s) dans $NEW."
else
    echo "❌ Le service ne répond pas : voir  journalctl -u ollama -n 50" >&2
fi
echo "   Variable vue par le service : $(systemctl show ollama.service -p Environment --value 2>/dev/null | tr ' ' '\n' | grep OLLAMA_MODELS || echo 'aucune')"
if id ollama >/dev/null 2>&1 && command -v runuser >/dev/null 2>&1 && ! as_ollama test -w "$NEW"; then
    echo "⚠️  L'utilisateur 'ollama' ne peut pas écrire dans $NEW : vérifie les droits des dossiers parents" >&2
    echo "   (ils doivent être traversables, ex. : chmod o+x sur chaque niveau)." >&2
fi

# ---------------------------------------------------------------------------
# Suppression de l'ancien dossier : seulement après migration + vérification + approbation
# ---------------------------------------------------------------------------
offer_delete_old() {
    [ "$MIGRATED" = 1 ] && [ "$ok" = 1 ] && [ -d "$OLD" ] || return 0
    local real_old real_new missing n size before after r
    real_old="$($SUDO readlink -f "$OLD")"
    real_new="$($SUDO readlink -f "$NEW")"

    # Garde-fous : on ne supprime qu'un vrai dossier de modèles Ollama, distinct du nouveau
    case "$real_old" in
        ""|/|/usr|/usr/share|/home|/root|/mnt|/media|/opt|/var|/etc|/boot|"$HOME")
            echo "⛔ Suppression refusée : chemin protégé ($real_old)." >&2; return 0 ;;
    esac
    if [ "$real_old" = "$real_new" ]; then echo "⛔ Suppression refusée : l'ancien et le nouveau dossier sont identiques." >&2; return 0; fi
    case "$real_new/" in "$real_old/"*) echo "⛔ Suppression refusée : le nouveau dossier est dans l'ancien." >&2; return 0 ;; esac
    case "$real_old/" in "$real_new/"*) echo "⛔ Suppression refusée : l'ancien dossier est dans le nouveau." >&2; return 0 ;; esac
    if [ ! -d "$real_old/manifests" ] || [ ! -d "$real_old/blobs" ]; then
        echo "⛔ Suppression refusée : $real_old ne ressemble pas à un dossier de modèles Ollama (manifests/ et blobs/ attendus)." >&2
        return 0
    fi

    # Chaque fichier de l'ancien dossier doit exister dans le nouveau, à la même taille
    # (les fichiers *-partial, simples téléchargements interrompus, sont ignorés)
    missing="$(comm -23 <(list_files "$real_old") <(list_files "$real_new") | grep -v -- '-partial' || true)"
    if [ -n "$missing" ]; then
        echo "⛔ Suppression non proposée : $(printf '%s\n' "$missing" | wc -l) fichier(s) de l'ancien dossier absents du nouveau ou de taille différente :" >&2
        printf '%s\n' "$missing" | head -n 5 | cut -f1 | sed 's/^/     /' >&2
        return 0
    fi

    n="$(list_files "$real_old" | wc -l)"
    size="$($SUDO du -sh "$real_old" 2>/dev/null | cut -f1)"
    echo
    echo "✅ Migration vérifiée : les $n fichiers de l'ancien dossier sont présents dans le nouveau, aux mêmes tailles."
    echo "   Ancien dossier : $real_old ($size)"
    if [ ! -t 0 ]; then
        echo "   Entrée non interactive : suppression non proposée."
        return 0
    fi
    echo "⚠️  La suppression est DÉFINITIVE. Vérifie d'abord que tes modèles fonctionnent (ollama run …)."
    read -r -p "   Tape SUPPRIMER pour effacer l'ancien dossier (toute autre réponse le conserve) : " r || r=""
    if [ "$r" != "SUPPRIMER" ]; then
        echo "   Suppression non confirmée."
        return 0
    fi
    before="$(free_of "$real_old")"
    $SUDO rm -rf --one-file-system -- "$real_old"
    after="$(free_of "$real_old")"
    echo "🗑️  Ancien dossier supprimé : $real_old (≈ $((after - before)) Go libérés sur cette partition)."
}
offer_delete_old

if [ "$OLD" != "$NEW" ] && [ -d "$OLD" ]; then
    echo "   L'ancien dossier est conservé : $OLD"
    if [ "$MIGRATED" = 1 ]; then echo "   Pour le supprimer plus tard, une fois tout vérifié : sudo rm -rf '$OLD'"; fi
fi
[ "$ok" = 1 ]
