#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Fichier : llm_services.sh
# Paquet  : ollama-cluster 2.2.0 (2026-12-16)
# Modifié : 2026-12-10   (dernière modification du contenu de ce fichier)
# Rôle    : Vérifie / arrête Ollama, vLLM et llama.cpp (systemd, Docker, processus)
# Où      : toutes les machines
# ---------------------------------------------------------------------------
# llm_services.sh : vérifie (et arrête éventuellement) Ollama, vLLM et llama.cpp (llama-server,
# ggml-rpc-server) sur cette machine.
# Couvre : services systemd, conteneurs Docker et processus lancés à la main.
# Sans option, le script ne fait que lire : rien n'est modifié.
set -uo pipefail

STOP=0; DISABLE=0; FORCE=0; YES=0
WANT_OLLAMA=1; WANT_VLLM=1; WANT_LLAMA=1
PORTS="${PORTS:-11434 8000 8080 50052}"                # Ollama, vLLM, llama-server (API), serveur RPC
GRACE="${GRACE:-15}"                                  # secondes d'attente après SIGTERM
DOCKER_STOP_TIMEOUT="${DOCKER_STOP_TIMEOUT:-30}"      # secondes laissées à 'docker stop'

usage() {
    cat <<'EOF'
Usage : llm_services.sh [options]

Sans option : vérification seule (aucune modification).

  -s, --stop       arrêter ce qui est trouvé (systemd, Docker, processus)
  -d, --disable    comme --stop, et empêcher le redémarrage automatique
                   (systemctl disable, docker update --restart=no)
  -f, --force      avec --stop : SIGKILL sur les processus qui résistent
  -y, --yes        ne pas demander de confirmation
  -o, --only NOM   ne traiter que "ollama", "vllm" ou "llama" (llama-server et ggml-rpc-server)
  -h, --help       cette aide

Variables : PORTS ("11434 8000 8080 50052"), GRACE (15 s), DOCKER_STOP_TIMEOUT (30 s)
Code de sortie : 0 = rien d'actif, 1 = service actif (ou arrêt incomplet), 2 = usage
EOF
}

die_usage() { [ $# -gt 0 ] && echo "$*" >&2; usage >&2; exit 2; }

while [ $# -gt 0 ]; do
    case "$1" in
        -s|--stop) STOP=1 ;;
        -d|--disable) STOP=1; DISABLE=1 ;;
        -f|--force) FORCE=1 ;;
        -y|--yes) YES=1 ;;
        -o|--only)
            [ $# -ge 2 ] || die_usage "--only attend ollama, vllm ou llama"
            WANT_OLLAMA=0; WANT_VLLM=0; WANT_LLAMA=0
            case "$2" in
                ollama) WANT_OLLAMA=1 ;;
                vllm) WANT_VLLM=1 ;;
                llama) WANT_LLAMA=1 ;;
                *) die_usage "--only attend ollama, vllm ou llama (reçu : $2)" ;;
            esac
            shift ;;
        -h|--help) usage; exit 0 ;;
        *) die_usage "Option inconnue : $1" ;;
    esac
    shift
done
[ "$FORCE" = 1 ] && [ "$STOP" = 0 ] && die_usage "--force n'a de sens qu'avec --stop"

SUDO=""
[ "$(id -u)" -ne 0 ] && SUDO="sudo"
if [ "$STOP" = 1 ] && [ -n "$SUDO" ] && ! command -v sudo >/dev/null 2>&1; then
    echo "Il faut être root ou avoir sudo pour arrêter des services." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Motifs de recherche selon la sélection
# ---------------------------------------------------------------------------
UNIT_PARTS=(); PROC_PARTS=()
if [ "$WANT_OLLAMA" = 1 ]; then
    UNIT_PARTS+=("ollama")
    PROC_PARTS+=('(^|/)ollama (serve|runner)')       # pas 'ollama pull' ni 'ollama list'
fi
if [ "$WANT_VLLM" = 1 ]; then
    UNIT_PARTS+=("vllm")
    PROC_PARTS+=('vllm serve|vllm\.entrypoints|-m vllm|VLLM::')
fi
if [ "$WANT_LLAMA" = 1 ]; then
    UNIT_PARTS+=('llama-server|llama\.cpp|rpc-server')   # noms d'unités systemd, de conteneurs ou d'images
    PROC_PARTS+=('(^|/)(llama-server|ggml-rpc-server|rpc-server)( |$)')
fi
join_by_pipe() { local IFS='|'; echo "$*"; }
UNIT_RE="$(join_by_pipe "${UNIT_PARTS[@]}")"
PROC_RE="$(join_by_pipe "${PROC_PARTS[@]}")"

# ---------------------------------------------------------------------------
# Détection
# ---------------------------------------------------------------------------
UNITS=(); ACTIVE_UNITS=(); ENABLED_UNITS=()
CONT_IDS=(); CONT_NAMES=(); CONT_UP=(); CONT_DESC=()
HOST_PIDS=(); HOST_DESC=()
DOCKER=""

init_docker() {
    command -v docker >/dev/null 2>&1 || return 1
    if docker info >/dev/null 2>&1; then
        DOCKER="docker"
    elif [ -n "$SUDO" ] && $SUDO docker info >/dev/null 2>&1; then
        DOCKER="$SUDO docker"
    else
        return 1
    fi
}

find_units() {
    UNITS=()
    if ! command -v systemctl >/dev/null 2>&1 || [ ! -d /run/systemd/system ]; then
        return
    fi
    local u
    while IFS= read -r u; do
        [ -n "$u" ] && UNITS+=("$u")
    done < <(
        {
            systemctl list-unit-files --type=service --no-legend 2>/dev/null
            systemctl list-units --type=service --all --no-legend --plain 2>/dev/null
        } | awk '{print $1}' | grep -E '\.service$' | sort -u | grep -Ei "$UNIT_RE"
    )
}

find_containers() {
    CONT_IDS=(); CONT_NAMES=(); CONT_UP=(); CONT_DESC=()
    [ -n "$DOCKER" ] || return
    local id name image status ports cmd restart up
    while IFS='|' read -r id name image status ports cmd; do
        [ -z "$id" ] && continue
        # Nom, image ou commande contient ollama / vllm (la commande est le dernier champ)
        grep -Eiq "$UNIT_RE" <<< "$name $image $cmd" || continue
        restart="$($DOCKER inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$id" 2>/dev/null)"
        up=0
        [[ "$status" == Up* || "$status" == Restarting* ]] && up=1
        CONT_IDS+=("$id"); CONT_NAMES+=("$name"); CONT_UP+=("$up")
        CONT_DESC+=("$name  ($image)  $status  restart=${restart:-no}  ports=${ports:-aucun}")
    done < <($DOCKER ps -a --no-trunc \
             --format '{{.ID}}|{{.Names}}|{{.Image}}|{{.Status}}|{{.Ports}}|{{.Command}}' 2>/dev/null)
}

is_containerized() {
    grep -Eq '/docker/|docker-[0-9a-f]{12,}\.scope|kubepods|libpod|containerd' \
        "/proc/$1/cgroup" 2>/dev/null
}
unit_of() {
    grep -ao '[^/]*\.service' "/proc/$1/cgroup" 2>/dev/null | grep -v '^user@' | tail -1
}

find_host_procs() {
    HOST_PIDS=(); HOST_DESC=()
    local line pid cmd u a0
    while IFS= read -r line; do
        pid="${line%% *}"; cmd="${line#* }"
        [ "$pid" = "$$" ] || [ "$pid" = "$PPID" ] && continue
        # Ignorer les shells, éditeurs, pagers... dont la ligne de commande ne fait que CITER le motif
        a0="$(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | head -n 1)"; a0="${a0##*/}"
        case "$a0" in
            sh|bash|dash|zsh|fish|sudo|su|ssh|tmux|screen|watch|timeout|nohup|tail|less|more|grep|egrep|pgrep|nano|vim|vi|emacs|cat|head|journalctl|strace|gdb) continue ;;
        esac
        is_containerized "$pid" && continue          # déjà couvert par la section Docker
        u="$(unit_of "$pid")"
        HOST_PIDS+=("$pid")
        HOST_DESC+=("$pid  ${u:+[$u]  }$(cut -c1-110 <<< "$cmd")")
    done < <(pgrep -af -- "$PROC_RE" 2>/dev/null)
}

# ---------------------------------------------------------------------------
# Affichage
# ---------------------------------------------------------------------------
show_ports() {
    command -v ss >/dev/null 2>&1 || { echo "  (ss absent)"; return; }
    local p line found=0
    for p in $PORTS; do
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            found=1
            echo "  :$p  ->  $(awk '{print $4, $6}' <<< "$line")"
        done < <(ss -H -ltnp "( sport = :$p )" 2>/dev/null)
    done
    [ "$found" = 1 ] || echo "  aucun port en écoute parmi : $PORTS"
}

show_loaded_models() {
    command -v curl >/dev/null 2>&1 || return
    local out names
    if [ "$WANT_OLLAMA" = 1 ] && out="$(curl -fsS --max-time 2 http://127.0.0.1:11434/api/ps 2>/dev/null)"; then
        names="$(grep -o '"name":"[^"]*"' <<< "$out" | cut -d'"' -f4 | paste -sd, -)"
        echo "  Ollama (11434) : modèles chargés = ${names:-aucun}"
    fi
    if [ "$WANT_VLLM" = 1 ] && out="$(curl -fsS --max-time 2 http://127.0.0.1:8000/v1/models 2>/dev/null)"; then
        names="$(grep -o '"id":"[^"]*"' <<< "$out" | cut -d'"' -f4 | grep -v '^modelperm' | paste -sd, -)"
        echo "  vLLM (8000)    : modèles servis = ${names:-aucun}"
    fi
}

show_gpu() {
    if ! command -v nvidia-smi >/dev/null 2>&1 || ! nvidia-smi >/dev/null 2>&1; then
        echo "  nvidia-smi indisponible"
        return
    fi
    nvidia-smi --query-gpu=index,name,memory.used,memory.total --format=csv,noheader,nounits 2>/dev/null \
        | awk -F', ' '{printf "  GPU %s : %s : %s / %s MiB\n", $1, $2, $3, $4}'
    local apps
    apps="$(nvidia-smi --query-compute-apps=pid,process_name,used_memory --format=csv,noheader,nounits 2>/dev/null)"
    if [ -n "$apps" ]; then
        echo "  Processus GPU (pid, nom, MiB) :"
        sed 's/^/    /' <<< "$apps"
    else
        echo "  Aucun processus de calcul sur les GPU."
    fi
}

TOTAL_ACTIVE=0
report() {
    ACTIVE_UNITS=(); ENABLED_UNITS=()
    find_units; find_containers; find_host_procs

    local u a e i running=0
    echo "== Services systemd =="
    if [ "${#UNITS[@]}" -eq 0 ]; then
        echo "  (aucun)"
    else
        for u in "${UNITS[@]}"; do
            a="$(systemctl is-active "$u" 2>/dev/null)"
            e="$(systemctl is-enabled "$u" 2>/dev/null)"
            echo "  $u : ${a:-?} / ${e:-?}"
            case "$a" in active|activating|reloading) ACTIVE_UNITS+=("$u") ;; esac
            case "$e" in enabled|enabled-runtime) ENABLED_UNITS+=("$u") ;; esac
        done
    fi

    echo "== Conteneurs Docker =="
    if [ -z "$DOCKER" ]; then
        echo "  (Docker absent ou inaccessible)"
    elif [ "${#CONT_IDS[@]}" -eq 0 ]; then
        echo "  (aucun)"
    else
        for i in "${!CONT_IDS[@]}"; do
            echo "  ${CONT_DESC[$i]}"
            running=$((running + CONT_UP[i]))
        done
    fi

    echo "== Processus hors conteneur =="
    if [ "${#HOST_PIDS[@]}" -eq 0 ]; then
        echo "  (aucun)"
    else
        printf '  %s\n' "${HOST_DESC[@]}"
    fi

    echo "== Ports en écoute (indicatif : un autre programme peut les utiliser) =="
    show_ports
    local models
    models="$(show_loaded_models)"
    [ -n "$models" ] && { echo "== API =="; echo "$models"; }
    echo "== GPU =="
    show_gpu

    TOTAL_ACTIVE=$(( ${#ACTIVE_UNITS[@]} + running + ${#HOST_PIDS[@]} ))
    echo "-----------------------------------------------"
    echo "Résumé : ${#ACTIVE_UNITS[@]} service(s) systemd actif(s), $running conteneur(s) en cours, ${#HOST_PIDS[@]} processus hors conteneur."
}

# ---------------------------------------------------------------------------
# Arrêt
# ---------------------------------------------------------------------------
confirm() {
    [ "$YES" = 1 ] && return 0
    if [ ! -t 0 ]; then
        echo "Entrée non interactive : ajoute --yes pour confirmer." >&2
        return 1
    fi
    local r
    read -r -p "Continuer ? [o/N] " r
    [[ "$r" =~ ^(o|O|y|Y|oui|yes)$ ]]
}

do_stop() {
    local u i t

    # 1. systemd en premier : sinon Restart=always relance les processus tués
    for u in "${ENABLED_UNITS[@]+"${ENABLED_UNITS[@]}"}"; do
        [ "$DISABLE" = 1 ] && { echo "systemctl disable $u"; $SUDO systemctl disable "$u" 2>&1 | sed 's/^/  /'; }
    done
    for u in "${ACTIVE_UNITS[@]+"${ACTIVE_UNITS[@]}"}"; do
        echo "systemctl stop $u"
        $SUDO systemctl stop "$u" || echo "  échec de l'arrêt de $u" >&2
    done

    # 2. Docker
    for i in "${!CONT_IDS[@]}"; do
        if [ "$DISABLE" = 1 ]; then
            echo "docker update --restart=no ${CONT_NAMES[$i]}"
            $DOCKER update --restart=no "${CONT_IDS[$i]}" >/dev/null || echo "  échec" >&2
        fi
        if [ "${CONT_UP[$i]}" = 1 ]; then
            echo "docker stop ${CONT_NAMES[$i]}"
            $DOCKER stop -t "$DOCKER_STOP_TIMEOUT" "${CONT_IDS[$i]}" >/dev/null \
                || echo "  échec de l'arrêt de ${CONT_NAMES[$i]}" >&2
        fi
    done

    # 3. Processus restants (lancés à la main, ou qui n'ont pas suivi l'arrêt)
    find_host_procs
    if [ "${#HOST_PIDS[@]}" -gt 0 ]; then
        echo "SIGTERM : ${HOST_PIDS[*]}"
        $SUDO kill -TERM "${HOST_PIDS[@]}" 2>/dev/null
        for ((t = 0; t < GRACE; t++)); do
            sleep 1
            find_host_procs
            [ "${#HOST_PIDS[@]}" -eq 0 ] && break
        done
        if [ "${#HOST_PIDS[@]}" -gt 0 ]; then
            if [ "$FORCE" = 1 ]; then
                echo "SIGKILL : ${HOST_PIDS[*]}"
                $SUDO kill -KILL "${HOST_PIDS[@]}" 2>/dev/null
                sleep 1
            else
                echo "Processus toujours actifs après ${GRACE}s : ${HOST_PIDS[*]} (relancer avec --force)" >&2
            fi
        fi
    fi
}

# ---------------------------------------------------------------------------
# Programme principal
# ---------------------------------------------------------------------------
init_docker || true
echo "Machine : $(hostname)  |  $(date '+%F %T')  |  recherche : ${UNIT_RE//|/, }"
echo "==============================================="
report

if [ "$STOP" = 0 ]; then
    if [ "$TOTAL_ACTIVE" -gt 0 ]; then
        echo "Vérification seule. Pour arrêter : $0 --stop   (ajouter --disable pour empêcher le redémarrage)"
        exit 1
    fi
    exit 0
fi

HAS_TARGETS=$(( TOTAL_ACTIVE ))
[ "$DISABLE" = 1 ] && HAS_TARGETS=$(( HAS_TARGETS + ${#UNITS[@]} + ${#CONT_IDS[@]} ))
if [ "$HAS_TARGETS" -eq 0 ]; then
    echo "Rien à arrêter."
    exit 0
fi

echo
echo "Plan :"
[ "${#ACTIVE_UNITS[@]}" -gt 0 ] && echo "  - systemctl stop : ${ACTIVE_UNITS[*]}"
running_names=()
for i in "${!CONT_IDS[@]}"; do [ "${CONT_UP[$i]}" = 1 ] && running_names+=("${CONT_NAMES[$i]}"); done
[ "${#running_names[@]}" -gt 0 ] && echo "  - docker stop : ${running_names[*]}"
[ "${#HOST_PIDS[@]}" -gt 0 ] && echo "  - SIGTERM sur les processus restants$([ "$FORCE" = 1 ] && echo ', puis SIGKILL') : ${HOST_PIDS[*]}"
if [ "$DISABLE" = 1 ]; then
    echo "  - désactivation du redémarrage automatique : systemd (${#ENABLED_UNITS[@]} unité(s) enabled), Docker (${#CONT_IDS[@]} conteneur(s))"
fi
confirm || { echo "Annulé."; exit 1; }

do_stop
echo
echo "=============== État après arrêt ==============="
report
[ "$TOTAL_ACTIVE" -eq 0 ] && exit 0
exit 1
