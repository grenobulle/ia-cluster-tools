# ---------------------------------------------------------------------------
# Fichier : lib_common.sh
# Paquet  : ollama-cluster 2.2.0 (2026-12-16)
# Modifié : 2026-12-16   (dernière modification du contenu de ce fichier)
# Rôle    : Fonctions communes (log, IP locale, modèles Ollama, mise à jour d'Ollama) : à sourcer
# Où      : bibliothèque (ne pas lancer)
# ---------------------------------------------------------------------------
# lib_common.sh : fonctions communes (log, résolution des modèles Ollama, mise à jour d'Ollama) aux scripts
# 00, 01, 02, 03 et aux utilitaires (à sourcer, pas à exécuter).
# Nécessite bash >= 5 (EPOCHREALTIME, printf %(...)T).

# Version du paquet (identique sur toutes les machines : affichée au démarrage de 02 et 03)
PKG_VERSION="2.2.0"
PKG_DATE="2026-12-16"

# ---------------------------------------------------------------------------
# Choix du fichier de configuration. Priorité :
#   1. l'option  --config FICHIER  (ou --config=FICHIER) sur la ligne de commande
#   2. la variable d'environnement CONFIG_FILE
#   3. config.env à côté des scripts (défaut)
# Usage dans un script :   source lib_common.sh ; extract_config_opt "$@" ; set -- "${REST_ARGS[@]}" ; load_config
# ---------------------------------------------------------------------------
PKG_DIR="${PKG_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"

# Retire --config de la liste d'arguments : choix dans CONFIG_FILE, arguments restants dans REST_ARGS
extract_config_opt() {
    REST_ARGS=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --config)
                [ $# -ge 2 ] || { echo "❌ --config attend un fichier." >&2; exit 2; }
                CONFIG_FILE="$2"; shift 2 ;;
            --config=*) CONFIG_FILE="${1#--config=}"; shift ;;
            *) REST_ARGS+=("$1"); shift ;;
        esac
    done
}

# Charge le fichier choisi (chemin rendu absolu : nécessaire pour un relancement sous sudo)
load_config() {
    local f="${CONFIG_FILE:-$PKG_DIR/config.env}" mode
    case "$f" in /*) ;; *) f="$PWD/$f" ;; esac
    if [ ! -f "$f" ] || [ ! -r "$f" ]; then
        echo "❌ Fichier de configuration introuvable ou illisible : $f" >&2
        if [ -z "${CONFIG_FILE:-}" ] && [ -f "$PKG_DIR/config.env.template" ]; then
            echo "   Crée-le à partir du modèle : cp $PKG_DIR/config.env.template $PKG_DIR/config.env" >&2
        fi
        exit 1
    fi
    CONFIG_FILE="$f"; export CONFIG_FILE      # hérité par les scripts lancés depuis celui-ci
    mode="$(stat -c %a "$f" 2>/dev/null || true)"
    case "$mode" in ""|*00) ;; *) echo "⚠️  $f est lisible par d'autres utilisateurs (droits $mode) : il contient la clé d'API, fais chmod 600." >&2 ;; esac
    SCRIPT_DIR="$PKG_DIR"
    # shellcheck disable=SC1090
    source "$f"
    SCRIPT_DIR="$PKG_DIR"                     # dossier des scripts, même si le fichier est ailleurs
}

# Arrête le script avec un message clair si une variable est vide ou vaut CHANGE_ME.
require_config() {
    local v bad=0
    for v in "$@"; do
        case "${!v:-}" in
            ""|*CHANGE_ME*) echo "❌ $v n'est pas configuré dans ${CONFIG_FILE:-$PKG_DIR/config.env}" >&2; bad=1 ;;
        esac
    done
    [ "$bad" = 0 ] || exit 1
}

# Affiche une ligne horodatée : "14:32:07 message"
log() { printf '%(%H:%M:%S)T %s\n' -1 "$*"; }

# Heure courante en microsecondes / en secondes
now_us() { printf '%s' "${EPOCHREALTIME/[.,]/}"; }
now_s() { printf '%(%s)T' -1; }

# Extrait l'IP d'une adresse "ip:port" renvoyée par ss (gère [::ffff:ip]:port)
peer_ip() {
    local a="${1%:*}"
    a="${a#\[}"; a="${a%\]}"; a="${a#::ffff:}"
    printf '%s' "$a"
}

# Vrai si $1 est l'une des adresses IPv4 de cette machine
has_local_ip() {
    local ip
    for ip in $(hostname -I 2>/dev/null); do [ "$ip" = "$1" ] && return 0; done
    return 1
}

# Résout BIND_IP : "auto" = IP de cette machine utilisée pour joindre MASTER_IP (config.env commun
# à toutes les machines). Sinon la valeur est renvoyée telle quelle (0.0.0.0 si vide).
resolve_bind_ip() {
    local b="${BIND_IP:-auto}" src=""
    if [ "$b" = auto ]; then
        src="$(ip -4 route get "$MASTER_IP" 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1 || true)"
        if [ -n "$src" ]; then b="$src"
        else echo "⚠️  BIND_IP=auto : IP locale vers $MASTER_IP introuvable (commande 'ip' ?), écoute sur 0.0.0.0." >&2; b="0.0.0.0"; fi
    fi
    printf '%s' "$b"
}

# Dossiers où Ollama peut stocker ses modèles (OLLAMA_MODELS, service systemd, utilisateur courant)
ollama_model_dirs() {
    local d
    for d in "${OLLAMA_MODELS:-}" /usr/share/ollama/.ollama/models "$HOME/.ollama/models"; do
        [ -n "$d" ] && [ -d "$d/manifests" ] && printf '%s\n' "$d"
    done | awk '!seen[$0]++'
}

# Résout "ollama:nom[:tag]" en chemin du fichier GGUF (blob) dans le dossier d'Ollama.
# Lit le manifeste directement : le serveur Ollama n'a pas besoin de tourner.
# Chemin sur stdout, messages d'erreur sur stderr, code 1 en cas d'échec.
# 2e argument optionnel : "projector" = couche du projecteur vision (mmproj) ; code 2 s'il n'y en a pas.
resolve_ollama_model() {
    local ref="${1#ollama:}" layer="${2:-model}" name tag dir path mf line hex size blob actual
    local candidates=()
    if [[ "$ref" == *:* ]]; then name="${ref%:*}"; tag="${ref##*:}"; else name="$ref"; tag="latest"; fi

    if [[ "$name" == hf.co/* ]]; then candidates=("$name" "huggingface.co/${name#hf.co/}")
    elif [[ "$name" == huggingface.co/* ]]; then candidates=("$name" "hf.co/${name#huggingface.co/}")
    elif [[ "$name" == */* ]]; then candidates=("$name")
    else candidates=("library/$name"); fi

    local dirs d checked=""
    dirs="$(ollama_model_dirs)"
    if [ -z "$dirs" ]; then
        echo "❌ Aucun dossier de modèles Ollama trouvé (OLLAMA_MODELS, /usr/share/ollama/.ollama/models, ~/.ollama/models)." >&2
        return 1
    fi
    mf=""
    while IFS= read -r d; do
        checked+=" $d"
        for path in "${candidates[@]}"; do
            mf="$(find "$d/manifests" -type f -ipath "*/$path/$tag" 2>/dev/null | head -n 1 || true)"
            [ -n "$mf" ] && break
        done
        if [ -n "$mf" ]; then dir="$d"; break; fi
    done <<< "$dirs"
    if [ -z "$mf" ]; then
        echo "❌ Modèle Ollama introuvable : $name:$tag (dossiers cherchés :$checked)" >&2
        echo "   Télécharge-le avec ./model_upload_ollama.sh ou : ollama pull $name:$tag" >&2
        return 1
    fi

    line="$(grep -oE "\"mediaType\":\"application/vnd\\.ollama\\.image\\.${layer}\",\"digest\":\"sha256:[0-9a-f]{64}\",\"size\":[0-9]+" "$mf" 2>/dev/null | head -n 1 || true)"
    if [ -z "$line" ] && [ "$layer" = projector ]; then
        return 2
    fi
    if [ -z "$line" ]; then
        echo "❌ Aucune couche GGUF trouvée dans le manifeste : $mf" >&2
        return 1
    fi
    hex="${line#*sha256:}"; hex="${hex%%\"*}"; size="${line##*:}"
    blob="$dir/blobs/sha256-$hex"
    if [ ! -f "$blob" ]; then
        echo "❌ Fichier du modèle manquant : $blob (relance ./model_upload_ollama.sh)" >&2
        return 1
    fi
    actual="$(stat -c %s "$blob" 2>/dev/null || echo -1)"
    if [ "$actual" != "$size" ]; then
        echo "❌ Modèle incomplet ($actual / $size octets) : relance ./model_upload_ollama.sh" >&2
        return 1
    fi
    printf '%s' "$blob"
}

# ---------------------------------------------------------------------------
# Mode routeur de llama-server : plusieurs modèles, chacun avec sa configuration (MODELS_PRESET)
# render_models_preset ENTREE SORTIE : prépare le fichier de profils (INI) pour llama-server
#   - "model = ollama:nom" et "mmproj = ollama:nom" -> fichiers du magasin Ollama (blobs)
#   - un modèle Ollama sans clé mmproj reçoit son projecteur vision s'il en a un ("mmproj = none" pour l'éviter)
#   - les commentaires (# ou ;, en début de ligne) sont retirés ; pas de commentaire en fin de ligne
#   - "~/" et "$HOME/" sont développés dans model et mmproj ; les fichiers sont vérifiés
#   - la section [*] reçoit CTX_SIZE, N_GPU_LAYERS et TENSOR_SPLIT de config.env comme valeurs par défaut
#     (sauf si le fichier les définit) ; une section de modèle les remplace
# Code 1 et message sur stderr en cas d'erreur.
# ---------------------------------------------------------------------------
render_models_preset() {
    local in="$1" outf="$2" line t key val cur=0 i orig rc pj defaults=""
    local -a names=("") bodies=("") oref=("") has_mm=(0) has_model=(0)
    local -A gk=()
    local has_version=0 gidx=-1 n_models=0
    [ -r "$in" ] || { echo "❌ Fichier de profils introuvable : $in (MODELS_PRESET dans config.env)" >&2; return 1; }
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        t="${line#"${line%%[![:space:]]*}"}"; t="${t%"${t##*[![:space:]]}"}"
        case "$t" in
            "["*"]")
                names+=("${t:1:${#t}-2}"); bodies+=(""); oref+=(""); has_mm+=(0); has_model+=(0)
                cur=$(( ${#names[@]} - 1 ))
                [ "${names[$cur]}" = "*" ] && gidx=$cur
                continue ;;
            ""|"#"*|";"*) continue ;;                      # commentaires et lignes vides : non transmis à llama-server
        esac
        if [[ "$t" != *=* ]]; then bodies[$cur]+="$line"$'\n'; continue; fi
        key="${t%%=*}"; key="${key%"${key##*[![:space:]]}"}"
        val="${t#*=}"; val="${val#"${val%%[![:space:]]*}"}"
        [ "$key" = version ] && has_version=1
        [ "$cur" = "$gidx" ] && gk["$key"]=1
        case "$key" in
            model|m)
                has_model[$cur]=1
                val="${val/#\~\//$HOME/}"; val="${val//\$HOME/$HOME}"
                if [[ "$val" == ollama:* ]]; then
                    orig="$val"; oref[$cur]="$orig"
                    val="$(resolve_ollama_model "$orig")" || { echo "   (profil [${names[$cur]}])" >&2; return 1; }
                elif [ ! -f "$val" ]; then
                    echo "❌ Profil [${names[$cur]}] : modèle introuvable : $val" >&2; return 1
                fi
                bodies[$cur]+="$key = $val"$'\n' ;;
            mmproj|mm)
                has_mm[$cur]=1
                val="${val/#\~\//$HOME/}"; val="${val//\$HOME/$HOME}"
                case "$val" in
                    none|off|no) ;;                                   # ligne retirée : pas de vision
                    ollama:*)
                        rc=0; pj="$(resolve_ollama_model "$val" projector)" || rc=$?
                        if [ "$rc" = 2 ]; then echo "❌ Profil [${names[$cur]}] : $val n'a pas de projecteur vision (mmproj)." >&2; return 1; fi
                        [ "$rc" = 0 ] || { echo "   (profil [${names[$cur]}])" >&2; return 1; }
                        bodies[$cur]+="$key = $pj"$'\n' ;;
                    *)
                        [ -f "$val" ] || { echo "❌ Profil [${names[$cur]}] : mmproj introuvable : $val" >&2; return 1; }
                        bodies[$cur]+="$key = $val"$'\n' ;;
                esac ;;
            *) bodies[$cur]+="$line"$'\n' ;;
        esac
    done < "$in"

    for i in "${!names[@]}"; do
        [ "$i" = 0 ] && continue
        [ "$i" = "$gidx" ] && continue
        n_models=$((n_models + 1))
        if [ -n "${oref[$i]}" ] && [ "${has_mm[$i]}" = 0 ]; then
            rc=0; pj="$(resolve_ollama_model "${oref[$i]}" projector)" || rc=$?
            [ "$rc" = 1 ] && return 1
            if [ "$rc" = 0 ]; then bodies[$i]+="mmproj = $pj"$'\n'; log "🖼️  profil [${names[$i]}] : projecteur vision de ${oref[$i]}"; fi
        fi
    done
    [ "$n_models" -gt 0 ] || { echo "❌ Aucun profil de modèle (section [nom]) dans $in" >&2; return 1; }

    if [ -z "${gk[ctx-size]:-}${gk[c]:-}" ]; then defaults+="ctx-size = ${CTX_SIZE:-8192}"$'\n'; fi
    if [ -z "${gk[n-gpu-layers]:-}${gk[ngl]:-}${gk[gpu-layers]:-}" ]; then defaults+="n-gpu-layers = ${N_GPU_LAYERS:-99}"$'\n'; fi
    if [ -n "${TENSOR_SPLIT:-}" ] && [ -z "${gk[tensor-split]:-}${gk[ts]:-}" ]; then defaults+="tensor-split = $TENSOR_SPLIT"$'\n'; fi

    {
        [ "$has_version" = 1 ] || echo "version = 1"
        printf '%s' "${bodies[0]}"
        echo "[*]"
        if [ "$gidx" -ge 0 ]; then printf '%s' "${bodies[$gidx]}"; fi
        printf '%s\n' "$defaults"
        for i in "${!names[@]}"; do
            [ "$i" = 0 ] && continue
            [ "$i" = "$gidx" ] && continue
            echo "[${names[$i]}]"; printf '%s\n' "${bodies[$i]}"
        done
    } > "$outf"
}

# ---------------------------------------------------------------------------
# Ollama : installation / mise à jour (utilisé par 00_install_deps.sh et 01_build_llama_cpp.sh)
# Politique : OLLAMA_UPDATE dans config.env = auto | yes | no
#   auto  met à jour Ollama s'il est installé et plus ancien que la dernière version
#   yes   idem, et l'installe s'il est absent
#   no    ne touche à rien
# ---------------------------------------------------------------------------

# Version installée (ex. 0.40.14), vide si Ollama est absent
ollama_installed_version() {
    command -v ollama >/dev/null 2>&1 || return 0
    ollama --version 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true
}

# Dernière version publiée (GitHub), vide si injoignable
ollama_latest_version() {
    command -v curl >/dev/null 2>&1 || return 0
    curl -fsSL --max-time 10 https://api.github.com/repos/ollama/ollama/releases/latest 2>/dev/null \
        | grep -m1 '"tag_name"' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true
}

run_ollama_installer() {
    echo "→ curl -fsSL https://ollama.com/install.sh | sh   (le service ollama est redémarré, les modèles chargés en mémoire sont déchargés)"
    if curl -fsSL https://ollama.com/install.sh | sh; then
        echo "✅ Ollama : v$(ollama_installed_version)"
    else
        echo "❌ Échec de l'installation/mise à jour d'Ollama." >&2
        return 1
    fi
}

# Ne fait jamais échouer le script appelant : un problème Ollama est signalé, pas bloquant.
update_ollama() {
    local mode="${OLLAMA_UPDATE:-auto}" cur latest
    case "$mode" in auto|yes|no) ;; *) echo "⚠️  OLLAMA_UPDATE=$mode invalide (auto, yes ou no) : 'auto' utilisé." >&2; mode=auto ;; esac

    echo "── Ollama (OLLAMA_UPDATE=$mode) ──"
    if [ "$mode" = no ]; then echo "Mise à jour désactivée."; return 0; fi

    cur="$(ollama_installed_version)"
    if [ -z "$cur" ]; then
        if [ "$mode" = yes ]; then
            echo "Ollama n'est pas installé : installation."
            run_ollama_installer || true
        else
            echo "Ollama n'est pas installé (OLLAMA_UPDATE=yes pour l'installer)."
        fi
        return 0
    fi

    latest="$(ollama_latest_version)"
    if [ -z "$latest" ]; then
        echo "⚠️  Dernière version d'Ollama introuvable (réseau ou limite GitHub) : mise à jour ignorée (installée : v$cur)." >&2
        return 0
    fi
    # cur >= latest : rien à faire
    if [ "$(printf '%s\n%s\n' "$cur" "$latest" | sort -V | tail -n 1)" = "$cur" ]; then
        echo "✅ Ollama à jour (v$cur)."
        return 0
    fi

    # Ne pas couper un téléchargement de modèle en cours
    if pgrep -f '(^|/)ollama pull' >/dev/null 2>&1; then
        echo "⚠️  Un 'ollama pull' est en cours : mise à jour reportée (v$cur -> v$latest). Relance ce script après le téléchargement." >&2
        return 0
    fi

    echo "Ollama v$cur -> v$latest"
    run_ollama_installer || true
    return 0
}
