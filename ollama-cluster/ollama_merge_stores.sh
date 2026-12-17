#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Fichier : ollama_merge_stores.sh
# Paquet  : ollama-cluster 2.2.0 (2026-12-16)
# Modifié : 2026-12-16   (dernière modification du contenu de ce fichier)
# Rôle    : Fusionne plusieurs magasins de modèles Ollama dans un seul dossier
# Où      : machine qui stocke des modèles
# ---------------------------------------------------------------------------
# ollama_merge_stores.sh : regroupe plusieurs magasins de modèles Ollama dans UN seul dossier
# (par défaut OLLAMA_MODELS de config.env, ex. /home/IA-Cluster_user/.ollama/models).
#
# Un magasin Ollama = un dossier avec manifests/ (les noms de modèles) et blobs/ (les fichiers).
# Les blobs portent le hash de leur contenu : deux magasins se fusionnent fichier par fichier.
#
#   plan    simulation : ce qui sera déplacé, les doublons, les conflits (lecture seule, défaut)
#   apply   exécute la fusion
#
# Déplacement :
#   - même partition  -> renommage instantané, AUCUNE place supplémentaire (mv fichier par fichier)
#   - autre partition -> copie + vérification des tailles, puis suppression de la source
#                        seulement après ton approbation (tape SUPPRIMER)
#   - doublons (même fichier déjà présent dans la destination) : suppression aussi après approbation
#   - téléchargements partiels (*-partial) : on garde le plus avancé des deux
#   - conflit (même chemin, contenu différent) : rien n'est écrasé, le fichier reste à sa place
#   - une fois la source vidée, un lien symbolique la remplace (sauf --no-symlink)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib_common.sh"
extract_config_opt "$@"; set -- ${REST_ARGS[@]+"${REST_ARGS[@]}"}   # --config FICHIER (ou CONFIG_FILE=...)
load_config
ORIG_ARGS=("$@")      # arguments d'origine (sans --config), pour le relancement sous sudo

usage() {
    cat <<'EOF'
Usage : ollama_merge_stores.sh [plan|apply] [options]

  plan                 simulation (lecture seule, c'est le défaut)
  apply                exécute la fusion, après confirmation

Options :
  --into DIR           dossier de destination (défaut : OLLAMA_MODELS de config.env)
  --from DIR           magasin source ; répétable. Sans cette option, tous les magasins Ollama
                       trouvés dans CONSOLIDATE_ROOTS (config.env) sont fusionnés
  --owner USER[:GRP]   propriétaire des fichiers fusionnés (défaut : propriétaire du dossier parent
                       de la destination). Mettre "ollama:ollama" si c'est le service systemd
                       ollama qui utilisera ce dossier
  --no-symlink         ne pas laisser de lien symbolique à l'emplacement des sources vidées
  -y, --yes            ne pas demander la confirmation du plan (ne valide JAMAIS les suppressions)
  --force              continuer même si Ollama, vLLM ou llama.cpp tournent
  --config FICHIER     fichier de configuration (défaut : config.env à côté du script)
  -h, --help           cette aide
EOF
}

ACTION="plan"; TARGET=""; FROMS=(); OWNER=""; NOSYMLINK=0; YES=0; FORCE=0
while [ $# -gt 0 ]; do
    case "$1" in
        plan|apply) ACTION="$1" ;;
        --into) [ $# -ge 2 ] || { usage >&2; exit 2; }; TARGET="$2"; shift ;;
        --from) [ $# -ge 2 ] || { usage >&2; exit 2; }; FROMS+=("$2"); shift ;;
        --owner) [ $# -ge 2 ] || { usage >&2; exit 2; }; OWNER="$2"; shift ;;
        --no-symlink) NOSYMLINK=1 ;;
        -y|--yes) YES=1 ;;
        --force) FORCE=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Option inconnue : $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

if [ "$(id -u)" -ne 0 ]; then
    echo "Ce script lit et modifie les dossiers de plusieurs utilisateurs : relance avec sudo."
    exec sudo bash "$0" --config "$CONFIG_FILE" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
fi

TARGET="${TARGET:-${OLLAMA_MODELS:-}}"
if [ -z "$TARGET" ]; then
    echo "❌ Destination inconnue : renseigne OLLAMA_MODELS dans config.env ou utilise --into DIR." >&2
    exit 1
fi
case "$TARGET" in /*) ;; *) echo "❌ La destination doit être un chemin absolu (reçu : $TARGET)." >&2; exit 1 ;; esac
TARGET="${TARGET%/}"

# ---------------------------------------------------------------------------
# Utilitaires
# ---------------------------------------------------------------------------
human() { numfmt --to=iec-i --suffix=B --format='%.1f' "$1" 2>/dev/null || echo "$1 o"; }
nearest_existing() { local d="$1"; while [ ! -e "$d" ] && [ "$d" != "/" ]; do d="$(dirname "$d")"; done; echo "$d"; }
devof() { stat -L -c %d "$(nearest_existing "$1")" 2>/dev/null; }
free_bytes() { df -Pk "$(nearest_existing "$1")" 2>/dev/null | awk 'NR==2 {print $4*1024}'; }
realp() { readlink -f -- "$1" 2>/dev/null || echo "$1"; }

# Services LLM actifs : même détection que ./llm_services.sh (code 1 = quelque chose tourne)
llm_active() {
    local out rc=0
    [ -r "$SCRIPT_DIR/llm_services.sh" ] || return 1
    out="$(bash "$SCRIPT_DIR/llm_services.sh" 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || return 1
    out="$(grep -E '^Résumé :' <<< "$out")"; printf '%s' "${out#Résumé : }"
}

# ---------------------------------------------------------------------------
# Sources
# ---------------------------------------------------------------------------
REAL_T="$(realp "$TARGET")"
SOURCES=()
add_source() {
    local s="${1%/}" rs
    [ -d "$s/manifests" ] && [ -d "$s/blobs" ] || { echo "⏭  $s : pas un magasin Ollama (manifests/ et blobs/ attendus), ignoré." >&2; return; }
    rs="$(realp "$s")"
    [ "$rs" = "$REAL_T" ] && return                       # c'est la destination elle-même (ou un lien vers elle)
    case "$REAL_T/" in "$rs/"*) echo "❌ La destination est dans la source $s : impossible." >&2; exit 1 ;; esac
    case "$rs/" in "$REAL_T/"*) echo "❌ La source $s est dans la destination : impossible." >&2; exit 1 ;; esac
    local x; for x in "${SOURCES[@]+"${SOURCES[@]}"}"; do [ "$(realp "$x")" = "$rs" ] && return; done
    SOURCES+=("$s")
}

if [ "${#FROMS[@]}" -gt 0 ]; then
    for s in "${FROMS[@]}"; do add_source "$s"; done
else
    roots=()
    for r in $CONSOLIDATE_ROOTS; do [ -d "$r" ] && roots+=("$r"); done
    [ "${#roots[@]}" -gt 0 ] || { echo "❌ Aucun dossier à scanner (CONSOLIDATE_ROOTS=$CONSOLIDATE_ROOTS) : utilise --from DIR." >&2; exit 1; }
    while IFS= read -r -d '' b; do add_source "${b%/blobs}"; done < <(
        find "${roots[@]}" \( -name node_modules -o -name .git \) -prune -o -type d -name blobs -print0 2>/dev/null)
fi
if [ "${#SOURCES[@]}" -eq 0 ]; then
    echo "Aucun autre magasin Ollama à fusionner dans $TARGET."
    exit 0
fi

# ---------------------------------------------------------------------------
# Analyse : une action par fichier
#   MOVE      absent de la destination : à déplacer
#   REPLACE   partiel plus avancé que celui de la destination : le remplace
#   DUP       identique à un fichier de la destination : source à supprimer (approbation)
#   DROP      partiel moins avancé que celui de la destination : source à supprimer (approbation)
#   CONFLICT  même chemin, contenu différent : rien n'est touché
# ---------------------------------------------------------------------------
A_SRC=(); A_ACT=(); A_REL=(); A_SIZE=()
S_SIZE=(); S_MODELS=(); S_SAMEDEV=(); S_N_MOVE=(); S_B_MOVE=(); S_N_DUP=(); S_N_CONF=()
DEV_T="$(devof "$TARGET")"
NEED_COPY=0

analyze() {
    local si="$1" s="${SOURCES[$1]}" rel size dest dsize act total=0 nm=0 bm=0 nd=0 nc=0
    while IFS=$'\t' read -r rel size; do
        [ -n "$rel" ] || continue
        dest="$TARGET/$rel"; total=$((total + size))
        if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then act=MOVE
        elif [ -L "$dest" ] || [ ! -f "$dest" ]; then act=CONFLICT
        else
            dsize="$(stat -c %s "$dest")"
            if [ "$dsize" = "$size" ]; then
                case "$rel" in
                    blobs/*-partial*) act=DUP ;;
                    blobs/*) act=DUP ;;                          # nom = hash du contenu, même taille
                    *) if cmp -s "$s/$rel" "$dest"; then act=DUP; else act=CONFLICT; fi ;;
                esac
            else
                case "$rel" in
                    blobs/*-partial*) if [ "$size" -gt "$dsize" ]; then act=REPLACE; else act=DROP; fi ;;
                    *) act=CONFLICT ;;
                esac
            fi
        fi
        A_SRC+=("$si"); A_ACT+=("$act"); A_REL+=("$rel"); A_SIZE+=("$size")
        case "$act" in
            MOVE|REPLACE) nm=$((nm + 1)); bm=$((bm + size)) ;;
            DUP|DROP) nd=$((nd + 1)) ;;
            CONFLICT) nc=$((nc + 1)) ;;
        esac
    done < <(find "$s" -type f -printf '%P\t%s\n' 2>/dev/null | LC_ALL=C sort)
    S_SIZE[$si]="$total"; S_MODELS[$si]="$(find "$s/manifests" -type f 2>/dev/null | wc -l)"
    S_N_MOVE[$si]="$nm"; S_B_MOVE[$si]="$bm"; S_N_DUP[$si]="$nd"; S_N_CONF[$si]="$nc"
    if [ "$(devof "$s")" = "$DEV_T" ]; then S_SAMEDEV[$si]=1; else S_SAMEDEV[$si]=0; NEED_COPY=$((NEED_COPY + bm)); fi
}

for i in "${!SOURCES[@]}"; do analyze "$i"; done

BLOCKERS=()
if [ "$NEED_COPY" -gt 0 ]; then
    free="$(free_bytes "$TARGET")"
    [ $((NEED_COPY + NEED_COPY / 20)) -gt "$free" ] && BLOCKERS+=("Destination : $(human "$NEED_COPY") à copier (+5 %) pour $(human "$free") libres (sources sur une autre partition)")
fi

# Propriétaire des fichiers fusionnés
if [ -z "$OWNER" ]; then
    if [ -d "$TARGET" ]; then OWNER="$(stat -c '%U:%G' "$TARGET")"
    else OWNER="$(stat -c '%U:%G' "$(nearest_existing "$(dirname "$TARGET")")")"; fi
fi

print_plan() {
    local i total_move=0 total_models=0
    echo "Destination : $TARGET  (libre : $(human "$(free_bytes "$TARGET")"))"
    [ -d "$TARGET/manifests" ] && echo "              contient déjà $(find "$TARGET/manifests" -type f | wc -l) modèle(s)"
    echo "Propriétaire des fichiers fusionnés : $OWNER"
    echo
    for i in "${!SOURCES[@]}"; do
        printf '▶  %s  (%s, %s modèle(s))\n' "${SOURCES[$i]}" "$(human "${S_SIZE[$i]}")" "${S_MODELS[$i]}"
        printf '     %s : %s fichier(s) à déplacer (%s), %s doublon(s)/partiel(s) à supprimer après accord, %s conflit(s)\n' \
            "$([ "${S_SAMEDEV[$i]}" = 1 ] && echo 'même partition, renommage instantané' || echo 'AUTRE partition, copie puis suppression')" \
            "${S_N_MOVE[$i]}" "$(human "${S_B_MOVE[$i]}")" "${S_N_DUP[$i]}" "${S_N_CONF[$i]}"
        total_move=$((total_move + S_B_MOVE[i])); total_models=$((total_models + S_MODELS[i]))
    done
    local k
    for k in "${!A_ACT[@]}"; do
        case "${A_ACT[$k]}" in
            CONFLICT) printf '   ⚠️  conflit (non touché) : %s/%s\n' "${SOURCES[${A_SRC[$k]}]}" "${A_REL[$k]}" ;;
            REPLACE)  printf '   ↻  partiel plus avancé que celui de la destination : %s\n' "${A_REL[$k]}" ;;
        esac
    done
    echo
    echo "Total : $(human "$total_move") à déplacer, $total_models modèle(s) dans les sources."
    if [ "${#BLOCKERS[@]}" -gt 0 ]; then echo; echo "❌ Blocages :"; printf '   - %s\n' "${BLOCKERS[@]}"; fi
}

echo "Machine : $(hostname)  |  $(date '+%F %T')  |  action : $ACTION"
print_plan
if [ "$ACTION" = plan ]; then
    echo
    [ "${#BLOCKERS[@]}" -eq 0 ] && echo "Pour appliquer : sudo ./ollama_merge_stores.sh apply"
    exit 0
fi

[ "${#BLOCKERS[@]}" -eq 0 ] || { echo; echo "Corrige les blocages ci-dessus, puis relance." >&2; exit 1; }
if [ "$FORCE" = 0 ] && run="$(llm_active)"; then
    echo
    echo "❌ Des services LLM tournent ($run)." >&2
    echo "   Arrête-les d'abord : ./llm_services.sh --stop   (ou --force pour continuer malgré tout)" >&2
    exit 1
fi
if [ "$YES" = 0 ]; then
    [ -t 0 ] || { echo "Entrée non interactive : ajoute --yes pour confirmer." >&2; exit 1; }
    read -r -p "Appliquer la fusion ? [o/N] " r || r=""
    [[ "$r" =~ ^(o|O|y|Y|oui|yes)$ ]] || { echo "Annulé."; exit 1; }
fi

# ---------------------------------------------------------------------------
# Exécution
# ---------------------------------------------------------------------------
trap 'echo; echo "Interrompu. Rien n est perdu : relance la commande pour reprendre (les fichiers déjà déplacés sont dans la destination)."; exit 130' INT TERM

PENDING_SRC=(); PENDING_DST=(); PENDING_SIZE=()     # fichiers sources à supprimer après accord
FAILED=(); MOVED=0
mkdir -p "$TARGET" || { echo "❌ Impossible de créer $TARGET" >&2; exit 1; }

for k in "${!A_ACT[@]}"; do
    si="${A_SRC[$k]}"; s="${SOURCES[$si]}"; rel="${A_REL[$k]}"; src="$s/$rel"; dst="$TARGET/$rel"; size="${A_SIZE[$k]}"
    case "${A_ACT[$k]}" in
        MOVE|REPLACE)
            mkdir -p "$(dirname "$dst")"
            if [ "${S_SAMEDEV[$si]}" = 1 ]; then
                if [ "${A_ACT[$k]}" = REPLACE ]; then mv -f -- "$src" "$dst"; else mv -n -- "$src" "$dst"; fi
                if [ -e "$dst" ] && [ ! -e "$src" ]; then MOVED=$((MOVED + 1)); else FAILED+=("$rel : échec du déplacement"); fi
            else
                echo "→ copie $rel ($(human "$size"))"
                if cp --no-preserve=ownership --preserve=timestamps -- "$src" "$dst" && [ "$(stat -c %s "$dst")" = "$size" ]; then
                    MOVED=$((MOVED + 1)); PENDING_SRC+=("$src"); PENDING_DST+=("$dst"); PENDING_SIZE+=("$size")
                else FAILED+=("$rel : copie ou vérification échouée"); fi
            fi ;;
        DUP|DROP)
            PENDING_SRC+=("$src"); PENDING_DST+=("$dst"); PENDING_SIZE+=("$size") ;;
    esac
done
echo "✅ $MOVED fichier(s) déplacé(s)."

# Propriétaire : la destination appartient à celui qui va utiliser le dossier
if ! chown -R "$OWNER" "$TARGET" 2>/dev/null; then echo "⚠️  chown -R $OWNER $TARGET impossible : vérifie les droits." >&2; fi

# Une source ne se supprime que si la destination a le même fichier (même taille), ou s'il s'agit
# d'un téléchargement partiel dont la destination a une version au moins aussi avancée
safe_to_delete() {
    local src="$1" dst="$2"
    [ -f "$src" ] && [ ! -L "$src" ] && [ -f "$dst" ] || return 1
    [ "$(stat -c %s "$dst")" = "$(stat -c %s "$src")" ] && return 0
    case "$src" in *-partial*) [ "$(stat -c %s "$dst")" -ge "$(stat -c %s "$src")" ] && return 0 ;; esac
    return 1
}

# --- Suppression des sources devenues inutiles (copies vérifiées, doublons), après approbation
DELETED=0
if [ "${#PENDING_SRC[@]}" -gt 0 ]; then
    total=0; for z in "${PENDING_SIZE[@]}"; do total=$((total + z)); done
    echo
    echo "Fichiers sources devenus inutiles (déjà présents à l'identique dans la destination) :"
    echo "   ${#PENDING_SRC[@]} fichier(s), $(human "$total") à libérer"
    if [ ! -t 0 ]; then
        echo "   Entrée non interactive : suppression non proposée. Les sources sont conservées ; relance 'apply' dans un terminal."
    else
        echo "⚠️  La suppression est DÉFINITIVE. Vérifie d'abord tes modèles (ollama list, ollama run …)."
        read -r -p "   Tape SUPPRIMER pour effacer ces fichiers sources (toute autre réponse les conserve) : " r || r=""
        if [ "$r" = "SUPPRIMER" ]; then
            for n in "${!PENDING_SRC[@]}"; do
                src="${PENDING_SRC[$n]}"; dst="${PENDING_DST[$n]}"
                if safe_to_delete "$src" "$dst"; then
                    rm -f -- "$src" && DELETED=$((DELETED + 1))
                else
                    echo "⛔ $src : la copie n'est plus identique ou le fichier a changé, non supprimé." >&2
                fi
            done
            echo "🗑️  $DELETED fichier(s) supprimé(s)."
        else
            echo "   Suppression non confirmée : sources conservées."
        fi
    fi
fi

# --- Sources vidées : suppression des dossiers vides puis lien symbolique vers la destination
for si in "${!SOURCES[@]}"; do
    s="${SOURCES[$si]}"
    find "$s" -mindepth 1 -depth -type d -empty -delete 2>/dev/null
    if rmdir "$s" 2>/dev/null; then
        if [ "$NOSYMLINK" = 0 ]; then
            ln -sT -- "$TARGET" "$s" && echo "🔗 $s -> $TARGET"
        else
            echo "ℹ️  $s est vidé et supprimé (--no-symlink)."
        fi
    else
        left="$(find "$s" -type f 2>/dev/null | wc -l)"
        echo "ℹ️  $s conservé ($left fichier(s) restant(s) : conflits, doublons non supprimés ou fichiers non gérés)."
    fi
done

echo
echo "==================== Résumé ===================="
echo "Destination : $TARGET ($(find "$TARGET/manifests" -type f 2>/dev/null | wc -l) modèle(s), $(du -sh "$TARGET" 2>/dev/null | cut -f1))"
if [ "${#FAILED[@]}" -gt 0 ]; then echo "Échecs :"; printf '  - %s\n' "${FAILED[@]}"; fi

# Droits de traversée : le dossier parent doit être traversable par l'utilisateur qui lance Ollama
owner_user="${OWNER%%:*}"
p="$TARGET"; blocked=""
while [ "$p" != "/" ] && [ -n "$p" ]; do
    p="$(dirname "$p")"
    mode="$(stat -c %a "$p" 2>/dev/null)"
    [ -n "$mode" ] && [ "$(stat -c %U "$p")" != "$owner_user" ] && [ $((mode % 10 % 2)) -eq 0 ] && blocked+=" $p"
done
[ -n "$blocked" ] && echo "⚠️  Ces dossiers ne sont pas traversables par $owner_user :$blocked  (chmod o+x sur chacun)"
if id ollama >/dev/null 2>&1 && systemctl list-unit-files ollama.service 2>/dev/null | grep -q '^ollama.service'; then
    echo
    echo "ℹ️  Le service systemd ollama existe. Il tourne sous l'utilisateur 'ollama' : pour qu'il utilise ce dossier,"
    echo "   relance avec --owner ollama:ollama, rends les dossiers parents traversables (chmod o+x), puis ./ollama_set_models_dir.sh."
    echo "   Un 'ollama serve' lancé par $owner_user utilise ce dossier sans autre réglage s'il est ~/.ollama/models,"
    echo "   ou avec OLLAMA_MODELS=$TARGET (déjà lu depuis config.env par model_upload_ollama.sh)."
fi
[ "${#FAILED[@]}" -eq 0 ]
