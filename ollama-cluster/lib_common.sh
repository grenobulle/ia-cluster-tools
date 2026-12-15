# lib_common.sh : fonctions communes (log, résolution des modèles Ollama, mise à jour d'Ollama) aux scripts
# 00, 01, 02, 03 et aux utilitaires (à sourcer, pas à exécuter).
# Nécessite bash >= 5 (EPOCHREALTIME, printf %(...)T).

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
