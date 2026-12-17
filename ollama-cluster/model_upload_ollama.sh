#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Fichier : model_upload_ollama.sh
# Paquet  : ollama-cluster 2.3.0 (2026-12-16)
# Modifié : 2026-12-16   (dernière modification du contenu de ce fichier)
# Rôle    : Télécharge les modèles Ollama absents ou incomplets listés dans models.conf
# Où      : master (là où Ollama stocke les modèles)
# ---------------------------------------------------------------------------
# model_upload_ollama.sh : télécharge uniquement les modèles Ollama absents ou incomplets.
# Pas de "set -e" volontairement : un échec de pull ne doit pas arrêter les autres.
set -uo pipefail

# config.env (s'il est à côté du script) fournit OLLAMA_MODELS ; l'environnement garde la priorité
UP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -r "$UP_DIR/lib_common.sh" ]; then
    source "$UP_DIR/lib_common.sh"
    extract_config_opt "$@"; set -- ${REST_ARGS[@]+"${REST_ARGS[@]}"}   # --config FICHIER (ou CONFIG_FILE=...)
    if [ -n "${CONFIG_FILE:-}" ] || [ -r "$UP_DIR/config.env" ]; then load_config; fi
elif [ -r "$UP_DIR/config.env" ]; then source "$UP_DIR/config.env"; fi
[ -n "${OLLAMA_MODELS:-}" ] && export OLLAMA_MODELS   # hérité par un "ollama serve" lancé par ce script

DRY_RUN=0
UPDATE=0
NOVERIFY=0
LIST_CATS=0
RETRIES="${RETRIES:-3}"
MIN_FREE_GB="${MIN_FREE_GB:-30}"
START_WAIT="${START_WAIT:-60}"          # secondes d'attente du serveur Ollama après démarrage
CATEGORIES=()
MODELS_FILE="${MODELS_FILE:-$(dirname "${BASH_SOURCE[0]}")/models.conf}"

usage() {
    cat <<'EOF'
Usage : model_upload_ollama.sh [options]

  -f, --file FICHIER     fichier de modèles (défaut : models.conf à côté du script)
  -c, --category NOM     ne traiter que cette catégorie (répétable)
  -n, --dry-run          afficher ce qui serait téléchargé, sans rien télécharger
  -u, --update           re-puller aussi les modèles complets (mise à jour depuis le registre)
      --no-verify        ne pas contrôler l'intégrité des modèles listés par 'ollama list'
  -l, --list-categories  lister les catégories et quitter
      --config FICHIER   fichier de configuration (défaut : config.env à côté du script)
  -h, --help             cette aide

Par défaut, seuls sont téléchargés :
  - les modèles ABSENTS (un téléchargement interrompu est repris là où il s'était arrêté) ;
  - les modèles INCOMPLETS : listés par Ollama mais dont un fichier (blob) manque ou a une
    taille différente de celle du manifeste. Les modèles complets sont ignorés.

Variables : MODELS_FILE, RETRIES (défaut 3), MIN_FREE_GB (défaut 30),
            START_WAIT (défaut 60 s), OLLAMA_MODELS
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run) DRY_RUN=1 ;;
        -u|--update) UPDATE=1 ;;
        --no-verify) NOVERIFY=1 ;;
        -l|--list-categories) LIST_CATS=1 ;;
        -f|--file)
            [ $# -ge 2 ] || { usage >&2; exit 2; }
            MODELS_FILE="$2"; shift ;;
        -c|--category)
            [ $# -ge 2 ] || { usage >&2; exit 2; }
            CATEGORIES+=("$2"); shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Option inconnue : $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

# ---------------------------------------------------------------------------
# Liste des modèles : lue depuis un fichier (voir models.conf)
# ---------------------------------------------------------------------------
[ -r "$MODELS_FILE" ] || { echo "Fichier de modèles introuvable : $MODELS_FILE" >&2; exit 1; }
MODELS_LIST="$(cat "$MODELS_FILE")"

# Nettoyage : retire commentaires et espaces -> "catégorie|modèle"
ENTRIES=()
while IFS= read -r line; do
    line="${line%%#*}"
    line="${line//[[:space:]]/}"
    [ -n "$line" ] && ENTRIES+=("$line")
done <<< "$MODELS_LIST"

ALL_CATS=$(printf '%s\n' "${ENTRIES[@]%%|*}" | sort -u)

if [ "$LIST_CATS" = 1 ]; then
    printf '%s\n' "${ENTRIES[@]%%|*}" | sort | uniq -c | awk '{printf "%-14s %s modèle(s)\n", $2, $1}'
    exit 0
fi

for c in "${CATEGORIES[@]+"${CATEGORIES[@]}"}"; do
    grep -Fxq "$c" <<< "$ALL_CATS" || { echo "Catégorie inconnue : $c (voir --list-categories)" >&2; exit 2; }
done

# ---------------------------------------------------------------------------
# Normalisation des noms (casse + alias hf.co / huggingface.co)
# ---------------------------------------------------------------------------
norm() {
    local n="${1,,}"
    n="${n#hf.co/}"
    n="${n#huggingface.co/}"
    printf '%s' "$n"
}
norm_stream() { tr 'A-Z' 'a-z' | sed -E 's#^(hf\.co|huggingface\.co)/##'; }

# ---------------------------------------------------------------------------
# Ollama : installation et serveur
# ---------------------------------------------------------------------------
if ! command -v ollama &>/dev/null; then
    if [ "$DRY_RUN" = 1 ]; then
        echo "Ollama absent (dry-run : aucune installation)."
    else
        echo "Ollama n'est pas installé. Installation en cours..."
        curl -fsSL https://ollama.com/install.sh | sh || {
            echo "Échec de l'installation d'Ollama." >&2
            exit 1
        }
    fi
fi

INSTALLED=""
if command -v ollama &>/dev/null; then
    # Sans serveur, 'ollama list' échoue et tout serait re-téléchargé
    if ! ollama list &>/dev/null; then
        if [ -n "${OLLAMA_HOST:-}" ]; then
            echo "Le serveur Ollama ($OLLAMA_HOST) ne répond pas." >&2
            exit 1
        fi
        echo "Le serveur Ollama ne répond pas. Tentative de démarrage..."
        STARTED_BY_SERVICE=0
        SERVE_LOG=""      # défini seulement si on lance 'ollama serve' à la main
        if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files ollama.service 2>/dev/null | grep -q '^ollama.service'; then
            echo "Service systemd détecté : sudo systemctl start ollama"
            sudo systemctl start ollama && STARTED_BY_SERVICE=1
        fi
        if [ "$STARTED_BY_SERVICE" = 0 ]; then
            # Serveur lancé par CET utilisateur : ses modèles sont dans ~/.ollama/models (et non dans
            # /usr/share/ollama/...), donc il ne voit pas ceux téléchargés par le service systemd.
            echo "⚠️  Pas de service systemd utilisable : 'ollama serve' lancé en tant que $USER (modèles dans \$OLLAMA_MODELS ou ~/.ollama/models)." >&2
            SERVE_LOG="$(mktemp /tmp/ollama-serve.XXXXXX.log)"
            nohup ollama serve > "$SERVE_LOG" 2>&1 &
        fi
        for _ in $(seq 1 "$START_WAIT"); do
            sleep 1
            ollama list &>/dev/null && break
        done
        if ! ollama list &>/dev/null; then
            echo "Impossible de joindre le serveur Ollama après ${START_WAIT} s." >&2
            if [ -n "$SERVE_LOG" ]; then
                echo "   Voir : $SERVE_LOG" >&2
            else
                echo "   État du service :" >&2
                systemctl status ollama --no-pager -n 0 2>/dev/null | sed 's/^/     /' >&2
                echo "   Dernières lignes du journal :" >&2
                journalctl -u ollama -n 15 --no-pager 2>/dev/null | sed 's/^/     /' >&2
                echo "   Pistes : dossier OLLAMA_MODELS inaccessible (NAS non monté, droits de l'utilisateur 'ollama')," >&2
                echo "   ou erreur GPU. Vérifier : systemctl show ollama -p Environment ; mount | grep nas" >&2
            fi
            exit 1
        fi
    fi
    # Noms normalisés (minuscules, sans préfixe hf.co/ ni huggingface.co/)
    INSTALLED=$(ollama list | awk 'NR>1 {print $1}' | norm_stream)
fi

# ---------------------------------------------------------------------------
# Espace disque
# ---------------------------------------------------------------------------
# Dossier réellement utilisé par le serveur, dans l'ordre :
#   1. OLLAMA_MODELS (environnement)   2. OLLAMA_MODELS défini dans l'unité systemd
#   3. propriétaire du processus "ollama serve" (ollama -> dossier du service, sinon son ~/.ollama/models)
#   4. à défaut : dossier du service s'il existe, sinon ~/.ollama/models
MODELS_DIR="${OLLAMA_MODELS:-}"
unit_dir="$(systemctl show ollama.service -p Environment --value 2>/dev/null | tr ' ' '\n' | sed -n 's/^"\{0,1\}OLLAMA_MODELS=//p' | tr -d '"' | head -n 1)"
SERVER_OWNER="$(ps -eo user:32=,args= 2>/dev/null | awk '$2 ~ /(^|\/)ollama$/ && $3 == "serve" {print $1; exit}')"
if [ -z "$MODELS_DIR" ]; then
    if [ -n "$unit_dir" ] && [ "$SERVER_OWNER" = "ollama" ]; then
        MODELS_DIR="$unit_dir"
    elif [ "$SERVER_OWNER" = "ollama" ]; then
        MODELS_DIR=/usr/share/ollama/.ollama/models
    elif [ -n "$SERVER_OWNER" ]; then
        MODELS_DIR="$(getent passwd "$SERVER_OWNER" | cut -d: -f6)/.ollama/models"
    elif [ -d /usr/share/ollama/.ollama/models ]; then
        MODELS_DIR=/usr/share/ollama/.ollama/models
    else
        MODELS_DIR="$HOME/.ollama/models"
    fi
elif [ "$SERVER_OWNER" = "ollama" ]; then
    # OLLAMA_MODELS demandé, mais le service systemd écrit ailleurs : les modèles n'iraient pas là
    service_dir="${unit_dir:-/usr/share/ollama/.ollama/models}"
    if [ "$service_dir" != "$MODELS_DIR" ]; then
        echo "⚠️  OLLAMA_MODELS=$MODELS_DIR mais le service ollama utilise $service_dir : les téléchargements iront dans ce dernier." >&2
        echo "   Applique le dossier au service : ./ollama_set_models_dir.sh [--migrate]" >&2
        MODELS_DIR="$service_dir"      # c'est là que sont réellement les modèles : contrôle et espace disque
    fi
fi
DF_DIR="$MODELS_DIR"
while [ ! -d "$DF_DIR" ] && [ "$DF_DIR" != "/" ]; do DF_DIR="$(dirname "$DF_DIR")"; done

free_gb() { df -Pk "$DF_DIR" | awk 'NR==2 {printf "%d", $4/1024/1024}'; }

echo "Dossier des modèles : $MODELS_DIR${SERVER_OWNER:+ (serveur lancé par $SERVER_OWNER)} (libre : $(free_gb) Go, seuil d'arrêt : ${MIN_FREE_GB} Go)"

# ---------------------------------------------------------------------------
# Intégrité : un modèle listé par 'ollama list' peut être incomplet (blob supprimé ou tronqué)
# On compare chaque couche du manifeste avec le fichier présent dans blobs/ (existence + taille).
# ---------------------------------------------------------------------------
declare -A MANIFEST_OF=()
MANIFEST_OK=0

build_manifest_index() {
    [ "$NOVERIFY" = 1 ] && { echo "Contrôle d'intégrité désactivé (--no-verify)."; return; }
    if [ ! -d "$MODELS_DIR/manifests" ] || [ ! -r "$MODELS_DIR/blobs" ] || [ ! -x "$MODELS_DIR/blobs" ]; then
        echo "⚠️  Dossier des modèles illisible ou introuvable : intégrité non vérifiée (voir OLLAMA_MODELS)." >&2
        return
    fi
    local f rel key
    while IFS= read -r -d '' f; do
        rel="${f#"$MODELS_DIR"/manifests/}"
        rel="${rel,,}"
        rel="${rel#registry.ollama.ai/}"; rel="${rel#library/}"
        rel="${rel#hf.co/}"; rel="${rel#huggingface.co/}"
        key="${rel%/*}:${rel##*/}"              # dernier "/" -> ":" (nom:tag)
        MANIFEST_OF["$key"]="$f"
    done < <(find "$MODELS_DIR/manifests" -type f -print0 2>/dev/null)
    [ "${#MANIFEST_OF[@]}" -gt 0 ] && MANIFEST_OK=1
}

# Affiche la raison si le modèle est incomplet, rien sinon (ou si impossible à vérifier)
integrity_problem() {
    local key="$1" mf pair hex size blob actual
    [ "$MANIFEST_OK" = 1 ] || return 0
    mf="${MANIFEST_OF[$key]:-}"
    [ -n "$mf" ] || return 0                    # manifeste introuvable : on se fie à 'ollama list'
    while IFS= read -r pair; do
        hex="${pair#*sha256:}"; hex="${hex%%\"*}"
        size="${pair##*:}"
        blob="$MODELS_DIR/blobs/sha256-$hex"
        if [ ! -f "$blob" ]; then
            echo "fichier manquant sha256-${hex:0:12}$([ -e "$blob-partial" ] && echo ' (partiel présent)')"
            return 0
        fi
        actual="$(stat -c %s "$blob" 2>/dev/null || echo -1)"
        if [ "$actual" != "$size" ]; then
            echo "taille incorrecte sha256-${hex:0:12} ($actual / $size octets)"
            return 0
        fi
    done < <(grep -oE '"digest":"sha256:[0-9a-f]{64}","size":[0-9]+' "$mf" 2>/dev/null)
    return 0
}

report_partials() {
    [ -d "$MODELS_DIR/blobs" ] || return
    local n total
    n="$(find "$MODELS_DIR/blobs" -maxdepth 1 -type f -name '*-partial*' 2>/dev/null | wc -l)"
    [ "$n" -gt 0 ] || return
    total="$(find "$MODELS_DIR/blobs" -maxdepth 1 -type f -name '*-partial*' -printf '%s\n' 2>/dev/null \
             | awk '{s+=$1} END {printf "%.1f", s/1073741824}')"
    echo "Téléchargements interrompus détectés : $n fichier(s) partiel(s), ${total} Go (repris au prochain pull du modèle concerné)."
}

build_manifest_index
report_partials

# ---------------------------------------------------------------------------
# Téléchargement
# ---------------------------------------------------------------------------
# Erreurs inutiles à retenter : le dépôt/tag n'existe pas ou n'est pas utilisable
PERMANENT_RE='requires ollama version|not GGUF|not compatible with llama\.cpp|sharded GGUF|file does not exist|invalid model name|pull model manifest: (400|401|403|404)|pull access denied'
LAST_ERROR=""

# Lance un pull en gardant la sortie dans un fichier log pour analyser l'erreur
run_pull() { ollama pull "$1" 2>&1 | tee "$2"; return "${PIPESTATUS[0]}"; }

last_error_line() {
    tr '\r' '\n' < "$1" | sed -E 's/\x1b\[[0-9;?]*[A-Za-z]//g' | grep -a '^Error' | tail -1 | cut -c1-200
}

pull_with_retry() {
    local m="$1" try log
    log="$(mktemp)"
    LAST_ERROR=""
    for try in $(seq 1 "$RETRIES"); do
        run_pull "$m" "$log" && { rm -f "$log"; return 0; }

        # Bug connu d'Ollama (ollama/ollama#15661) : realm huggingface.co != hf.co
        if [[ "$m" == hf.co/* ]] && grep -aq 'realm host' "$log"; then
            echo "Erreur de realm sur hf.co : essai avec le préfixe huggingface.co/" >&2
            run_pull "huggingface.co/${m#hf.co/}" "$log" && { rm -f "$log"; return 0; }
        fi

        LAST_ERROR="$(last_error_line "$log")"
        if grep -aEq "$PERMANENT_RE" "$log"; then
            echo "Erreur définitive, pas de nouvel essai : $m" >&2
            rm -f "$log"; return 1
        fi
        echo "Tentative $try/$RETRIES échouée : $m" >&2
        [ "$try" -lt "$RETRIES" ] && sleep $((try * 5))
    done
    rm -f "$log"
    return 1
}

FAILED=()
SKIPPED=0
DOWNLOADED=0
REPAIRED=0
UPDATED=0
WOULD=0
LOW_DISK=0

for entry in "${ENTRIES[@]}"; do
    cat="${entry%%|*}"
    model="${entry#*|}"

    if [ "${#CATEGORIES[@]}" -gt 0 ]; then
        match=0
        for c in "${CATEGORIES[@]}"; do [ "$c" = "$cat" ] && match=1; done
        [ "$match" = 1 ] || continue
    fi

    echo "--------------------------------------------------"
    # Ajoute ':latest' si aucun tag (format de 'ollama list')
    search_name="$model"
    [[ "$model" != *":"* ]] && search_name="${model}:latest"

    # Statut : absent | incomplet | ok
    status="absent"; reason=""
    key="$(norm "$search_name")"
    if grep -Fxq "$key" <<< "$INSTALLED"; then
        reason="$(integrity_problem "$key")"
        if [ -n "$reason" ]; then status="incomplet"; else status="ok"; fi
    fi

    if [ "$status" = "ok" ] && [ "$UPDATE" = 0 ]; then
        echo "Ignoré ($([ "$MANIFEST_OK" = 1 ] && echo complet || echo présent)) : $model"
        SKIPPED=$((SKIPPED + 1))
        continue
    fi

    case "$status" in
        absent)    action="téléchargement" ;;
        incomplet) action="réparation (incomplet : $reason)" ;;
        ok)        action="mise à jour" ;;
    esac

    if [ "$DRY_RUN" = 1 ]; then
        echo "[dry-run] [$cat] $action : $model"
        WOULD=$((WOULD + 1))
        continue
    fi

    if [ "$(free_gb)" -lt "$MIN_FREE_GB" ]; then
        echo "Espace disque insuffisant ($(free_gb) Go < ${MIN_FREE_GB} Go) : arrêt." >&2
        LOW_DISK=1
        break
    fi

    echo "[$cat] $action : $model"
    if pull_with_retry "$model"; then
        case "$status" in
            absent) DOWNLOADED=$((DOWNLOADED + 1)) ;;
            incomplet) REPAIRED=$((REPAIRED + 1)) ;;
            ok) UPDATED=$((UPDATED + 1)) ;;
        esac
    else
        echo "ÉCHEC : $model" >&2
        FAILED+=("$model  ->  ${LAST_ERROR:-erreur inconnue}")
    fi
done

# ---------------------------------------------------------------------------
# Résumé
# ---------------------------------------------------------------------------
echo "=================================================="
if [ "$DRY_RUN" = 1 ]; then
    echo "Dry-run : $WOULD à traiter (absents ou incomplets), $SKIPPED complet(s) ignoré(s)."
    exit 0
fi

echo "Résumé : $DOWNLOADED téléchargé(s), $REPAIRED réparé(s), $UPDATED mis à jour, $SKIPPED complet(s) ignoré(s), ${#FAILED[@]} échec(s)."
if [ "${#FAILED[@]}" -gt 0 ]; then
    echo "Modèles en échec :"
    printf '  - %s\n' "${FAILED[@]}"
fi
[ "$LOW_DISK" = 1 ] && echo "Interrompu : espace disque insuffisant."

if [ "${#FAILED[@]}" -gt 0 ]; then
    need="$(printf '%s\n' "${FAILED[@]}" | grep -o 'requires ollama version v[0-9][0-9.]*' | awk '{print $4}' | sort -V | tail -n 1)"
    if [ -n "$need" ]; then
        cur="$(printf '%s\n' "${FAILED[@]}" | grep -o 'current version is v[0-9][0-9.]*' | awk '{print $4}' | head -n 1)"
        echo
        echo "⚠️  Ollama est trop ancien pour certains modèles (version requise : $need, installée : ${cur:-?})."
        echo "   Mise à jour : ./00_install_deps.sh (ou ./01_build_llama_cpp.sh), ou : curl -fsSL https://ollama.com/install.sh | sh    puis relancer ce script."
    fi
fi

echo "--------------------------------------------------"
echo "Modèles disponibles :"
ollama list

[ "${#FAILED[@]}" -eq 0 ] && [ "$LOW_DISK" = 0 ]
