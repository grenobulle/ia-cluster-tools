#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Fichier : consolidate_models.sh
# Paquet  : ollama-cluster 2.2.0 (2026-12-16)
# Modifié : 2026-12-16   (dernière modification du contenu de ce fichier)
# Rôle    : Regroupe les modèles (Ollama, GGUF, Hugging Face, safetensors) sur 2 partitions
# Où      : machine qui stocke des modèles
# ---------------------------------------------------------------------------
# consolidate_models.sh : regroupe tous les modèles (Ollama, GGUF, caches Hugging Face, poids
# vLLM/safetensors) sur 2 partitions, de façon équilibrée, en les DÉPLAÇANT.
#
#   scan    inventaire de ce qui est trouvé (lecture seule)
#   plan    simulation : où va chaque élément, espace nécessaire (lecture seule, défaut)
#   apply   exécute le plan
#
# Déplacement :
#   - même partition  -> renommage instantané (aucune place supplémentaire)
#   - autre partition -> copie, vérification (mêmes fichiers, mêmes tailles), puis suppression de la
#                        source UNIQUEMENT après ton approbation explicite (tape SUPPRIMER)
#   - un lien symbolique reste à l'ancien emplacement : les chemins existants continuent de marcher
#
# Équilibre : l'espace libre restant est réparti au mieux entre les 2 partitions, en respectant les
# contraintes de chaque type (un magasin Ollama ne se coupe pas ; un partage réseau SMB/CIFS ne gère
# ni propriétaires ni liens symboliques, donc Ollama et le cache Hugging Face y sont exclus).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib_common.sh"
extract_config_opt "$@"; set -- ${REST_ARGS[@]+"${REST_ARGS[@]}"}   # --config FICHIER (ou CONFIG_FILE=...)
load_config
ORIG_ARGS=("$@")      # arguments d'origine (sans --config), pour le relancement sous sudo

MODELS_P1="${MODELS_P1:-/srv/ai-models}"
MODELS_P2="${MODELS_P2:-/mnt/nas_ia/models}"
MODELS_P1="${MODELS_P1%/}"; MODELS_P2="${MODELS_P2%/}"
CONSOLIDATE_CATEGORIES="${CONSOLIDATE_CATEGORIES:-ollama gguf hf weights}"
CONSOLIDATE_ROOTS="${CONSOLIDATE_ROOTS:-/home /root /srv /opt /usr/share/ollama}"
CONSOLIDATE_MIN_MB="${CONSOLIDATE_MIN_MB:-100}"
CONSOLIDATE_PIN="${CONSOLIDATE_PIN:-}"
MARGIN_PCT=5
LOG_FILE="$SCRIPT_DIR/consolidate_models.log"

usage() {
    cat <<'EOF'
Usage : consolidate_models.sh [scan|plan|apply] [options]

  scan                 inventaire des modèles trouvés (lecture seule)
  plan                 simulation du regroupement (lecture seule, c'est le défaut)
  apply                exécute le plan, après confirmation

Options :
  --only CAT           ne traiter que cette catégorie : ollama, gguf, hf, weights (répétable)
  -y, --yes            ne pas demander la confirmation du plan (ne valide JAMAIS les suppressions)
  --no-symlink         ne pas laisser de lien symbolique à l'ancien emplacement
  --include-docker     inclure aussi les éléments montés dans un conteneur Docker (déconseillé :
                       un lien symbolique vers l'extérieur du montage n'est pas suivi dans le conteneur)
  --force              continuer même si Ollama, vLLM, llama-server ou ggml-rpc-server tournent
  --config FICHIER     fichier de configuration (défaut : config.env à côté du script)
  -h, --help           cette aide

Configuration (config.env) : MODELS_P1, MODELS_P2, CONSOLIDATE_CATEGORIES, CONSOLIDATE_ROOTS,
CONSOLIDATE_MIN_MB, CONSOLIDATE_PIN. Journal des opérations : consolidate_models.log
EOF
}

ACTION="plan"; YES=0; NOSYMLINK=0; FORCE=0; INCLUDE_DOCKER=0; ONLY=()
while [ $# -gt 0 ]; do
    case "$1" in
        scan|plan|apply) ACTION="$1" ;;
        --only) [ $# -ge 2 ] || { usage >&2; exit 2; }; ONLY+=("$2"); shift ;;
        -y|--yes) YES=1 ;;
        --no-symlink) NOSYMLINK=1 ;;
        --include-docker) INCLUDE_DOCKER=1 ;;
        --force) FORCE=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Option inconnue : $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done
[ "${#ONLY[@]}" -gt 0 ] && CONSOLIDATE_CATEGORIES="${ONLY[*]}"
for c in $CONSOLIDATE_CATEGORIES; do
    case "$c" in ollama|gguf|hf|weights) ;; *) echo "Catégorie inconnue : $c (ollama, gguf, hf, weights)" >&2; exit 2 ;; esac
done

if [ "$(id -u)" -ne 0 ]; then
    echo "Ce script lit les dossiers de tous les utilisateurs : relance avec sudo."
    exec sudo bash "$0" --config "$CONFIG_FILE" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
fi

# ---------------------------------------------------------------------------
# Utilitaires
# ---------------------------------------------------------------------------
human() { numfmt --to=iec-i --suffix=B --format='%.1f' "$1" 2>/dev/null || echo "$1 o"; }
part_dir() { case "$1" in 1) echo "$MODELS_P1" ;; 2) echo "$MODELS_P2" ;; esac; }
nearest_existing() { local d="$1"; while [ ! -e "$d" ] && [ "$d" != "/" ]; do d="$(dirname "$d")"; done; echo "$d"; }
devof() { stat -L -c %d "$(nearest_existing "$1")" 2>/dev/null; }
fstype_of() { stat -f -c %T "$(nearest_existing "$1")" 2>/dev/null; }
free_bytes() { df -Pk "$(nearest_existing "$1")" 2>/dev/null | awk 'NR==2 {print $4*1024}'; }
nounix_fs() { case "$1" in cifs|smb|smb2|smb3|msdos|vfat|exfat|fuseblk|ntfs|ntfs3) return 0 ;; esac; return 1; }
rel_of() { local p="${1#/}"; case "$p" in home/*) p="${p#home/}" ;; esac; printf '%s' "$p"; }
logop() { printf '%s\t%s\t%s\t%s\n' "$(date '+%F %T')" "$1" "$2" "${3:-}" >> "$LOG_FILE" 2>/dev/null || true; }
is_protected() {
    local p; p="$(readlink -f "$1" 2>/dev/null || echo "$1")"
    case "$p" in ""|/|/usr|/usr/share|/home|/root|/mnt|/media|/opt|/var|/etc|/boot|/srv|"$HOME"|"$MODELS_P1"|"$MODELS_P2") return 0 ;; esac
    return 1
}
selected() { local c="$1" x; for x in $CONSOLIDATE_CATEGORIES; do [ "$x" = "$c" ] && return 0; done; return 1; }

# Liste "chemin<TAB>type<TAB>taille" des fichiers : sert à vérifier qu'une copie est identique
list_tree() { ( cd "$1" && find . \( -type f -o -type l \) -printf '%P\t%y\t%s\n' | LC_ALL=C sort ); }
verify_copy() {
    local s="$1" d="$2"
    if [ -d "$s" ]; then
        [ -d "$d" ] && diff -q <(list_tree "$s") <(list_tree "$d") >/dev/null 2>&1
    else
        [ -f "$d" ] && [ "$(stat -c %s "$s")" = "$(stat -c %s "$d")" ]
    fi
}

# ---------------------------------------------------------------------------
# Partitions de destination : contrôles
# ---------------------------------------------------------------------------
check_partition() {
    local n="$1" d fs mnt
    d="$(part_dir "$n")"
    if [ ! -e "$d" ] && [ ! -d "$(dirname "$d")" ]; then
        echo "❌ Partition $n : $d introuvable et son dossier parent n'existe pas ($(dirname "$d"))." >&2
        echo "   Le partage est-il monté ? (ex. : mount | grep nas)" >&2
        return 1
    fi
    if command -v findmnt >/dev/null 2>&1; then
        mnt="$(findmnt -T "$(nearest_existing "$d")" -no TARGET 2>/dev/null)"
        case "$d" in /mnt/*|/media/*)
            if [ "$mnt" = "/" ]; then
                echo "❌ Partition $n : $d est sur le disque système, pas sur un volume monté (partage non monté ?)." >&2
                echo "   Monte-le d'abord, sinon les modèles seraient copiés sur le disque local." >&2
                return 1
            fi ;;
        esac
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Conteneurs Docker : ce qu'ils montent depuis l'hôte
# ---------------------------------------------------------------------------
DOCKER_MOUNTS=()
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    while IFS= read -r m; do
        case "$m" in ""|/|/proc*|/sys*|/dev*|/var/lib/docker*|/var/run*|/run*) continue ;; esac
        DOCKER_MOUNTS+=("$m")
    done < <(docker ps -aq 2>/dev/null | xargs -r docker inspect --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' 2>/dev/null | sort -u)
fi
docker_conflict() {
    local p="$1" m
    for m in "${DOCKER_MOUNTS[@]+"${DOCKER_MOUNTS[@]}"}"; do
        case "$m/" in "$p/"*) echo "$m"; return 0 ;; esac
        case "$p/" in "$m/"*) echo "$m"; return 0 ;; esac
    done
    return 1
}

# ---------------------------------------------------------------------------
# Découverte
# ---------------------------------------------------------------------------
U_CAT=(); U_SRC=(); U_SIZE=(); U_NOTE=(); U_GROUP=(); U_SKIP=()
U_PART=(); U_DEST=(); U_METHOD=(); U_STATE=()
SKIPPED_INFO=()

add_unit() {   # cat src size note group
    U_CAT+=("$1"); U_SRC+=("$2"); U_SIZE+=("$3"); U_NOTE+=("${4:-}"); U_GROUP+=("${5:-$1|$2}")
    U_SKIP+=(""); U_PART+=(""); U_DEST+=(""); U_METHOD+=(""); U_STATE+=("")
}

discover() {
    local roots=() r f s b size nman d last line
    for r in $CONSOLIDATE_ROOTS; do [ -d "$r" ] && roots+=("$r"); done
    [ "${#roots[@]}" -gt 0 ] || { echo "❌ Aucun dossier à scanner dans CONSOLIDATE_ROOTS ($CONSOLIDATE_ROOTS)." >&2; return 1; }
    local PRUNE=( \( -path "$MODELS_P1" -o -path "$MODELS_P2" -o -name node_modules -o -name .git \) -prune -o )

    # --- Ollama : un magasin = dossier contenant manifests/ et blobs/
    local stores=()
    while IFS= read -r -d '' b; do
        s="${b%/blobs}"
        [ -d "$s/manifests" ] || continue
        nman="$(find "$s/manifests" -type f 2>/dev/null | wc -l)"
        size="$(du -sb "$s" 2>/dev/null | cut -f1)"
        if [ "$nman" -eq 0 ]; then
            SKIPPED_INFO+=("ollama|$s|${size:-0}|aucun modèle complet (téléchargements partiels seulement)")
            continue
        fi
        stores+=("${size:-0}|$s|$nman")
    done < <(find "${roots[@]}" "${PRUNE[@]}" -type d -name blobs -print0 2>/dev/null)
    local first=1
    while IFS='|' read -r size s nman; do
        [ -n "$s" ] || continue
        if [ "$first" = 1 ]; then add_unit ollama "$s" "$size" "$nman modèle(s)"; first=0
        else
            add_unit ollama "$s" "$size" "$nman modèle(s)"
            U_SKIP[$((${#U_SRC[@]} - 1))]="autre magasin Ollama : fusion non gérée (utilise ./ollama_set_models_dir.sh --from \"$s\")"
        fi
    done < <(printf '%s\n' "${stores[@]+"${stores[@]}"}" | sort -t'|' -k1,1nr)

    # --- Caches Hugging Face : dossiers .../huggingface/hub
    local hubs=()
    while IFS= read -r -d '' d; do
        size="$(du -sb "$d" 2>/dev/null | cut -f1)"
        add_unit hf "$d" "${size:-0}" "cache Hugging Face"
        hubs+=("$d")
    done < <(find "${roots[@]}" "${PRUNE[@]}" -type d -path '*/huggingface/hub' -print0 2>/dev/null)

    # --- GGUF autonomes (regroupés par dossier pour rester ensemble : modèle + mmproj + brouillon)
    while IFS= read -r -d '' f; do
        local skip=0 u
        for u in "${!U_SRC[@]}"; do
            case "${U_CAT[$u]}" in ollama|hf) case "$f" in "${U_SRC[$u]}"/*) skip=1; break ;; esac ;; esac
        done
        [ "$skip" = 1 ] && continue
        size="$(stat -c %s "$f" 2>/dev/null || echo 0)"
        add_unit gguf "$f" "$size" "" "gguf|$(dirname "$f")"
    done < <(find "${roots[@]}" "${PRUNE[@]}" -type f -iname '*.gguf' -size "+${CONSOLIDATE_MIN_MB}M" -print0 2>/dev/null)

    # --- Poids vLLM / safetensors : dossier qui contient directement les fichiers de poids
    local wdirs=()
    while IFS= read -r -d '' f; do wdirs+=("$(dirname "$f")"); done < <(
        find "${roots[@]}" "${PRUNE[@]}" -type f \( -iname '*.safetensors' -o -name 'pytorch_model*.bin' \) \
             -size "+${CONSOLIDATE_MIN_MB}M" -print0 2>/dev/null)
    last=""
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        [ -n "$last" ] && case "$d/" in "$last/"*) continue ;; esac     # sous-dossier d'un dossier déjà retenu
        local skip=0 u
        for u in "${!U_SRC[@]}"; do
            case "${U_CAT[$u]}" in ollama|hf) case "$d/" in "${U_SRC[$u]}/"*) skip=1; break ;; esac ;; esac
        done
        [ "$skip" = 1 ] && continue
        last="$d"
        size="$(du -sb "$d" 2>/dev/null | cut -f1)"
        add_unit weights "$d" "${size:-0}" "poids safetensors"
    done < <(printf '%s\n' "${wdirs[@]+"${wdirs[@]}"}" | LC_ALL=C sort -u)
}

# ---------------------------------------------------------------------------
# Plan : équilibrage de l'espace libre restant entre les 2 partitions
# ---------------------------------------------------------------------------
BLOCKERS=()
NEED_BYTES=(0 0 0)

allowed_for() {   # catégorie -> "1", "2" ou "12"
    local cat="$1" a="" p fs kv
    for kv in $CONSOLIDATE_PIN; do [ "${kv%%=*}" = "$cat" ] && { echo "${kv#*=}"; return; }; done
    for p in 1 2; do
        fs="$(fstype_of "$(part_dir "$p")")"
        if nounix_fs "$fs"; then case "$cat" in ollama|hf) continue ;; esac; fi
        a+="$p"
    done
    echo "$a"
}

build_plan() {
    local i p dev1 dev2 fs1 fs2 F1 F2 line size idx g best cand
    dev1="$(devof "$MODELS_P1")"; dev2="$(devof "$MODELS_P2")"
    fs1="$(fstype_of "$MODELS_P1")"; fs2="$(fstype_of "$MODELS_P2")"
    F1="$(free_bytes "$MODELS_P1")"; F2="$(free_bytes "$MODELS_P2")"
    [ "$dev1" = "$dev2" ] && echo "⚠️  Les 2 destinations sont sur la même partition : l'équilibrage n'a pas de sens." >&2

    # Exclusions (catégorie non retenue, Docker) puis capacité de départ :
    # espace libre + espace occupé par les éléments à déplacer qui sont déjà sur cette partition
    local dc
    for i in "${!U_SRC[@]}"; do
        selected "${U_CAT[$i]}" || { U_SKIP[$i]="catégorie non retenue"; continue; }
        if [ -z "${U_SKIP[$i]}" ] && [ "$INCLUDE_DOCKER" = 0 ] && dc="$(docker_conflict "${U_SRC[$i]}")"; then
            U_SKIP[$i]="monté dans un conteneur Docker ($dc) : ignoré (--include-docker pour forcer)"
        fi
        [ -n "${U_SKIP[$i]}" ] && continue
        if [ "$(devof "${U_SRC[$i]}")" = "$dev1" ]; then F1=$((F1 + U_SIZE[i]))
        elif [ "$(devof "${U_SRC[$i]}")" = "$dev2" ]; then F2=$((F2 + U_SIZE[i])); fi
    done

    # Groupes (les GGUF d'un même dossier restent ensemble), triés par taille décroissante
    declare -A GSIZE=() GCAT=()
    local keys=()
    for i in "${!U_SRC[@]}"; do
        [ -n "${U_SKIP[$i]}" ] && continue
        g="${U_GROUP[$i]}"
        [ -z "${GSIZE[$g]+x}" ] && keys+=("$g")
        GSIZE[$g]=$(( ${GSIZE[$g]:-0} + U_SIZE[i] )); GCAT[$g]="${U_CAT[$i]}"
    done
    declare -A GPART=()
    while IFS=$'\t' read -r size g; do
        [ -n "$g" ] || continue
        local allowed="$(allowed_for "${GCAT[$g]}")" best="" bestF=-1
        for cand in 1 2; do
            case "$allowed" in *"$cand"*) ;; *) continue ;; esac
            local Fc; if [ "$cand" = 1 ]; then Fc="$F1"; else Fc="$F2"; fi
            [ "$Fc" -ge "$size" ] || continue
            if [ "$Fc" -gt "$bestF" ]; then best="$cand"; bestF="$Fc"; fi
        done
        if [ -z "$best" ]; then GPART[$g]=""
        else
            GPART[$g]="$best"
            if [ "$best" = 1 ]; then F1=$((F1 - size)); else F2=$((F2 - size)); fi
        fi
    done < <(for g in "${keys[@]+"${keys[@]}"}"; do printf '%s\t%s\n' "${GSIZE[$g]}" "$g"; done | sort -t$'\t' -k1,1nr)

    # Destinations, méthode et état de chaque élément
    local rootp dest sdev ddev nounix
    for i in "${!U_SRC[@]}"; do
        [ -n "${U_SKIP[$i]}" ] && { U_STATE[$i]="ignoré"; continue; }
        p="${GPART[${U_GROUP[$i]}]:-}"
        if [ -z "$p" ]; then
            U_SKIP[$i]="ne tient sur aucune partition autorisée (${U_CAT[$i]} : $(human "${U_SIZE[$i]}"))"
            U_STATE[$i]="ignoré"; BLOCKERS+=("${U_SRC[$i]} : ${U_SKIP[$i]}"); continue
        fi
        rootp="$(part_dir "$p")"
        case "${U_CAT[$i]}" in
            ollama)  dest="$rootp/ollama" ;;
            gguf)    dest="$rootp/gguf/$(rel_of "${U_SRC[$i]}")" ;;
            hf)      dest="$rootp/hf/$(rel_of "${U_SRC[$i]}")" ;;
            weights) dest="$rootp/weights/$(rel_of "${U_SRC[$i]}")" ;;
        esac
        U_PART[$i]="$p"; U_DEST[$i]="$dest"
        sdev="$(devof "$(dirname "${U_SRC[$i]}")")"; ddev="$(devof "$rootp")"
        if [ "$sdev" = "$ddev" ]; then U_METHOD[$i]="mv"; else U_METHOD[$i]="copy"; fi

        if [ -e "$dest" ] || [ -L "$dest" ]; then
            if [ "${U_METHOD[$i]}" = "copy" ]; then
                if verify_copy "${U_SRC[$i]}" "$dest"; then U_STATE[$i]="copie_verifiee"; else U_STATE[$i]="copie_a_reprendre"; fi
            else
                U_STATE[$i]="conflit"; U_SKIP[$i]="la destination existe déjà : $dest"
                BLOCKERS+=("${U_SRC[$i]} : ${U_SKIP[$i]}")
            fi
        else
            if [ "${U_METHOD[$i]}" = "mv" ]; then U_STATE[$i]="a_deplacer"; else U_STATE[$i]="a_copier"; fi
        fi
        case "${U_STATE[$i]}" in a_copier|copie_a_reprendre) NEED_BYTES[$p]=$(( NEED_BYTES[p] + U_SIZE[i] )) ;; esac
    done

    # Place réellement nécessaire pour les copies (les sources existent encore pendant la copie)
    local pn need free
    for pn in 1 2; do
        need="${NEED_BYTES[$pn]}"; [ "$need" -gt 0 ] || continue
        free="$(free_bytes "$(part_dir "$pn")")"
        if [ $(( need + need * MARGIN_PCT / 100 )) -gt "$free" ]; then
            BLOCKERS+=("Partition $pn ($(part_dir "$pn")) : $(human "$need") à copier (+${MARGIN_PCT} %) pour $(human "$free") libres")
        fi
    done
    PLAN_F1="$F1"; PLAN_F2="$F2"; PLAN_FS1="$fs1"; PLAN_FS2="$fs2"
}

state_label() {
    case "$1" in
        a_deplacer)         echo "déplacer (même partition : renommage instantané)" ;;
        a_copier)           echo "copier puis supprimer la source (après ton accord)" ;;
        copie_a_reprendre)  echo "reprendre la copie, puis supprimer la source (après ton accord)" ;;
        copie_verifiee)     echo "déjà copié et vérifié : suppression de la source à confirmer" ;;
        conflit)            echo "CONFLIT" ;;
        *)                  echo "ignoré" ;;
    esac
}

print_inventory() {
    local i total=0 cat
    echo "== Inventaire (lecture seule ; voir 'plan' pour la répartition) =="
    for cat in ollama gguf hf weights; do
        local n=0 sum=0
        for i in "${!U_SRC[@]}"; do [ "${U_CAT[$i]}" = "$cat" ] || continue; n=$((n + 1)); sum=$((sum + U_SIZE[i])); done
        [ "$n" -gt 0 ] || continue
        printf '\n[%s] %d élément(s), %s\n' "$cat" "$n" "$(human "$sum")"
        for i in "${!U_SRC[@]}"; do
            [ "${U_CAT[$i]}" = "$cat" ] || continue
            printf '  %10s  %s%s\n' "$(human "${U_SIZE[$i]}")" "${U_SRC[$i]}" "${U_NOTE[$i]:+  ($U_NOTE)}"
        done
        total=$((total + sum))
    done
    local s
    for s in "${SKIPPED_INFO[@]+"${SKIPPED_INFO[@]}"}"; do
        IFS='|' read -r c p z note <<< "$s"
        printf '\n[%s] ignoré : %s (%s) : %s\n' "$c" "$p" "$(human "$z")" "$note"
    done
    printf '\nTotal trouvé : %s\n' "$(human "$total")"
}

print_plan() {
    local i p moved
    echo "== Partitions =="
    echo "  P1 : $MODELS_P1  [$PLAN_FS1]  libre $(human "$(free_bytes "$MODELS_P1")")"
    echo "  P2 : $MODELS_P2  [$PLAN_FS2]  libre $(human "$(free_bytes "$MODELS_P2")")"
    if nounix_fs "$PLAN_FS2" || nounix_fs "$PLAN_FS1"; then
        echo "  ⚠️  Partage réseau (SMB/CIFS) : ni propriétaires ni liens symboliques. Ollama et le cache Hugging Face y"
        echo "     sont exclus ; les chargements depuis cette partition passent par le réseau (plus lents)."
    fi
    echo
    echo "== Plan (équilibrage de l'espace libre) =="
    local shown=0
    for p in 1 2; do
        local sum=0 n=0
        for i in "${!U_SRC[@]}"; do
            [ "${U_PART[$i]}" = "$p" ] || continue
            [ "${U_STATE[$i]}" = "conflit" ] && continue
            n=$((n + 1)); sum=$((sum + U_SIZE[i]))
        done
        printf '  -> P%s : %d élément(s), %s ; libre estimé après regroupement : %s\n' "$p" "$n" "$(human "$sum")" "$(human "$([ "$p" = 1 ] && echo "$PLAN_F1" || echo "$PLAN_F2")")"
    done
    echo
    for i in "${!U_SRC[@]}"; do
        if [ -n "${U_SKIP[$i]}" ]; then
            [ "${U_SKIP[$i]}" = "catégorie non retenue" ] && continue
            printf '⏭  [%s] %s (%s)\n     %s\n' "${U_CAT[$i]}" "${U_SRC[$i]}" "$(human "${U_SIZE[$i]}")" "${U_SKIP[$i]}"
            continue
        fi
        shown=1
        printf '▶  [%s] %s  P%s  %s\n     %s\n     -> %s\n' "${U_CAT[$i]}" "$(human "${U_SIZE[$i]}")" "${U_PART[$i]}" "$(state_label "${U_STATE[$i]}")" "${U_SRC[$i]}" "${U_DEST[$i]}"
    done
    [ "$shown" = 1 ] || echo "(rien à faire)"
    local s
    for s in "${SKIPPED_INFO[@]+"${SKIPPED_INFO[@]}"}"; do
        IFS='|' read -r c p z note <<< "$s"
        printf '⏭  [%s] %s (%s) : %s\n' "$c" "$p" "$(human "$z")" "$note"
    done
    if [ "${#BLOCKERS[@]}" -gt 0 ]; then
        echo; echo "❌ Blocages :"
        printf '   - %s\n' "${BLOCKERS[@]}"
    fi
}

# Services LLM actifs : même détection que ./llm_services.sh (Ollama, vLLM, llama-server, ggml-rpc-server ;
# systemd, Docker, processus). Code 0 = rien d'actif ; le résumé est affiché si quelque chose tourne.
running_services() {
    local out rc=0
    [ -r "$SCRIPT_DIR/llm_services.sh" ] || { echo "⚠️  llm_services.sh introuvable : détection des services LLM ignorée." >&2; return 1; }
    out="$(bash "$SCRIPT_DIR/llm_services.sh" 2>&1)" || rc=$?
    case "$rc" in
        0) return 1 ;;
        1) out="$(grep -E '^Résumé :' <<< "$out")"; printf '%s' "${out#Résumé : }"; return 0 ;;
        *) echo "⚠️  llm_services.sh a échoué (code $rc) : détection des services LLM non fiable." >&2; return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# Exécution
# ---------------------------------------------------------------------------
copy_unit() {   # src dest nounix
    local src="$1" dest="$2" nounix="$3"
    mkdir -p "$(dirname "$dest")" || return 1
    if command -v rsync >/dev/null 2>&1; then
        local fl=(-a)
        [ "$nounix" = 1 ] && fl=(-rt --no-perms --no-owner --no-group --modify-window=2)
        fl+=(--partial --inplace)
        [ -t 1 ] && fl+=(--info=progress2)
        if [ -d "$src" ]; then mkdir -p "$dest" && rsync "${fl[@]}" "$src/" "$dest/"; else rsync "${fl[@]}" "$src" "$dest"; fi
    else
        if [ -d "$src" ]; then
            mkdir -p "$dest" || return 1
            if [ "$nounix" = 1 ]; then cp -r --no-preserve=mode,ownership --preserve=timestamps "$src/." "$dest/"; else cp -a "$src/." "$dest/"; fi
        else
            if [ "$nounix" = 1 ]; then cp --no-preserve=mode,ownership --preserve=timestamps "$src" "$dest"; else cp -a "$src" "$dest"; fi
        fi
    fi
}

fix_ollama_owner() {   # dest
    local d="$1" fs; fs="$(fstype_of "$d")"
    nounix_fs "$fs" && return 0
    id ollama >/dev/null 2>&1 && chown -R ollama:ollama "$d" 2>/dev/null
    return 0
}

make_link() {   # dest src
    [ "$NOSYMLINK" = 1 ] && return 0
    ln -sT -- "$1" "$2" && logop LINK "$2" "$1"
}

confirm_plan() {
    [ "$YES" = 1 ] && return 0
    if [ ! -t 0 ]; then echo "Entrée non interactive : ajoute --yes pour confirmer." >&2; return 1; fi
    local r; read -r -p "Appliquer ce plan ? Les services LLM doivent être arrêtés. [o/N] " r || r=""
    [[ "$r" =~ ^(o|O|y|Y|oui|yes)$ ]]
}

FAILED=(); PENDING=(); DONE_MV=0; DONE_COPY=0; OLLAMA_DEST=""
run_apply() {
    local i src dest p nounix fs
    for p in 1 2; do
        case " ${U_PART[*]} " in *" $p "*) mkdir -p "$(part_dir "$p")" || { echo "❌ Impossible de créer $(part_dir "$p")" >&2; return 1; } ;; esac
    done
    for i in "${!U_SRC[@]}"; do
        [ -n "${U_SKIP[$i]}" ] && continue
        src="${U_SRC[$i]}"; dest="${U_DEST[$i]}"; p="${U_PART[$i]}"
        fs="$(fstype_of "$(part_dir "$p")")"; nounix=0; nounix_fs "$fs" && nounix=1
        case "${U_STATE[$i]}" in
            a_deplacer)
                echo "→ déplacement [${U_CAT[$i]}] $src"
                mkdir -p "$(dirname "$dest")"
                if mv -T -- "$src" "$dest"; then
                    logop MOVE "$src" "$dest"; make_link "$dest" "$src"; DONE_MV=$((DONE_MV + 1))
                    [ "${U_CAT[$i]}" = "ollama" ] && { fix_ollama_owner "$dest"; OLLAMA_DEST="$dest"; }
                else FAILED+=("$src : échec du déplacement"); fi ;;
            a_copier|copie_a_reprendre)
                echo "→ copie [${U_CAT[$i]}] $src ($(human "${U_SIZE[$i]}")) vers $dest"
                if copy_unit "$src" "$dest" "$nounix" && verify_copy "$src" "$dest"; then
                    logop COPY "$src" "$dest"; PENDING+=("$i")
                    [ "${U_CAT[$i]}" = "ollama" ] && { fix_ollama_owner "$dest"; OLLAMA_DEST="$dest"; }
                else FAILED+=("$src : copie ou vérification échouée (relance 'apply' pour reprendre)"); fi ;;
            copie_verifiee) echo "→ [${U_CAT[$i]}] $src : déjà copié et vérifié"; PENDING+=("$i") ;;
        esac
    done
}

delete_sources() {
    [ "${#PENDING[@]}" -gt 0 ] || return 0
    local i total=0
    echo
    echo "✅ Copie vérifiée pour ${#PENDING[@]} élément(s) (mêmes fichiers, mêmes tailles). Sources à supprimer :"
    for i in "${PENDING[@]}"; do
        total=$((total + U_SIZE[i])); printf '   %10s  %s\n' "$(human "${U_SIZE[$i]}")" "${U_SRC[$i]}"
    done
    echo "   Total libéré : $(human "$total")"
    if [ ! -t 0 ]; then
        echo "   Entrée non interactive : suppression non proposée. Les sources sont conservées ; relance 'apply' dans un terminal."
        return 0
    fi
    echo "⚠️  La suppression est DÉFINITIVE. Vérifie d'abord que tes modèles fonctionnent depuis les nouveaux emplacements."
    local r; read -r -p "   Tape SUPPRIMER pour effacer ces sources (toute autre réponse les conserve) : " r || r=""
    if [ "$r" != "SUPPRIMER" ]; then echo "   Suppression non confirmée : sources conservées."; return 0; fi
    local src dest cat
    for i in "${PENDING[@]}"; do
        src="${U_SRC[$i]}"; dest="${U_DEST[$i]}"; cat="${U_CAT[$i]}"
        if is_protected "$src"; then echo "⛔ $src : chemin protégé, non supprimé." >&2; continue; fi
        if [ "$cat" = ollama ] && { [ ! -d "$src/manifests" ] || [ ! -d "$src/blobs" ]; }; then
            echo "⛔ $src : ne ressemble pas à un magasin Ollama, non supprimé." >&2; continue; fi
        if [ -L "$src" ] || ! verify_copy "$src" "$dest"; then
            echo "⛔ $src : la copie n'est plus identique à la source, non supprimé." >&2; continue; fi
        if [ -d "$src" ]; then rm -rf --one-file-system -- "$src"; else rm -f -- "$src"; fi
        if [ ! -e "$src" ]; then logop DELETE "$src" ""; make_link "$dest" "$src"; DONE_COPY=$((DONE_COPY + 1)); echo "🗑️  supprimé : $src"; fi
    done
}

# ---------------------------------------------------------------------------
# Programme principal
# ---------------------------------------------------------------------------
trap 'echo; echo "Interrompu. Rien n est perdu : relance la commande pour reprendre (copies reprises, sources intactes)."; exit 130' INT TERM

echo "Machine : $(hostname)  |  $(date '+%F %T')  |  action : $ACTION"
discover || exit 1

if [ "$ACTION" = scan ]; then print_inventory; exit 0; fi

ok=1
for pn in 1 2; do check_partition "$pn" || ok=0; done
[ "$ok" = 1 ] || exit 1

build_plan
print_plan

todo=0
for i in "${!U_SRC[@]}"; do [ -z "${U_SKIP[$i]}" ] && todo=$((todo + 1)); done

if [ "$ACTION" = plan ]; then
    echo
    if [ "$todo" -gt 0 ] && [ "${#BLOCKERS[@]}" -eq 0 ]; then echo "Pour appliquer : sudo ./consolidate_models.sh apply"; fi
    exit 0
fi

# --- apply
[ "$todo" -gt 0 ] || { echo "Rien à faire."; exit 0; }
if [ "${#BLOCKERS[@]}" -gt 0 ]; then echo; echo "Corrige les blocages ci-dessus (ou limite avec --only), puis relance." >&2; exit 1; fi
run=""
if [ "$FORCE" = 0 ] && run="$(running_services)"; then
    echo
    echo "❌ Des services LLM tournent ($run)." >&2
    echo "   Détail : ./llm_services.sh" >&2
    echo "   Arrête-les d'abord : ./llm_services.sh --stop   (ou --force pour continuer malgré tout)" >&2
    exit 1
fi
echo
confirm_plan || { echo "Annulé."; exit 1; }
logop START "$ACTION" "P1=$MODELS_P1 P2=$MODELS_P2"
run_apply || exit 1
delete_sources

echo
echo "==================== Résumé ===================="
echo "Déplacés (renommage) : $DONE_MV | copiés puis sources supprimées : $DONE_COPY | copies en attente de suppression : $((${#PENDING[@]} - DONE_COPY))"
if [ "${#FAILED[@]}" -gt 0 ]; then echo "Échecs :"; printf '  - %s\n' "${FAILED[@]}"; fi
echo "Journal : $LOG_FILE"
if [ -n "$OLLAMA_DEST" ]; then
    echo
    echo "Étape suivante pour Ollama : le magasin est maintenant dans $OLLAMA_DEST."
    echo "  1. config.env :  OLLAMA_MODELS=\"$OLLAMA_DEST\""
    echo "  2. ./ollama_set_models_dir.sh        (applique ce dossier au service systemd, sans copie)"
fi
echo "Les liens symboliques laissés aux anciens emplacements gardent les chemins existants valides."
[ "${#FAILED[@]}" -eq 0 ]
