#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Fichier : 02_start_worker.sh
# Paquet  : ollama-cluster 2.2.0 (2026-12-16)
# Modifié : 2026-12-16   (dernière modification du contenu de ce fichier)
# Rôle    : Démarre le serveur RPC (ggml-rpc-server) et suit les connexions du master
# Où      : workers
# ---------------------------------------------------------------------------
# À lancer sur chaque WORKER, après 01_build_llama_cpp.sh.
# Reste au premier plan : laisse le terminal ouvert (Ctrl+C pour arrêter).
# Les logs sont horodatés ; l'état des connexions du master est suivi en direct.
set -euo pipefail
source "$(dirname "$0")/lib_common.sh"
extract_config_opt "$@"; set -- ${REST_ARGS[@]+"${REST_ARGS[@]}"}   # --config FICHIER (ou CONFIG_FILE=...)
load_config                                                         # défaut : config.env à côté des scripts
require_config MASTER_IP WORKER_PORT

# config.env est commun à toutes les machines : éviter de lancer le script de worker sur le master
if has_local_ip "$MASTER_IP" && [ "${FORCE_ROLE:-0}" != 1 ]; then
    echo "❌ Cette machine est le master ($MASTER_IP) : 02_start_worker.sh se lance sur un worker (FORCE_ROLE=1 pour passer outre)." >&2
    exit 1
fi
if [ -n "${WORKER_IPS:-}" ] && [[ "$WORKER_IPS" != *CHANGE_ME* ]]; then
    in_list=0
    for ip in $WORKER_IPS; do has_local_ip "$ip" && in_list=1; done
    [ "$in_list" = 1 ] || echo "⚠️  Aucune IP de cette machine ($(hostname -I | xargs)) dans WORKER_IPS : le master ne la contactera pas." >&2
fi
BIND_ADDR="$(resolve_bind_ip)"

LOG_INTERVAL="${LOG_INTERVAL:-60}"     # secondes entre deux messages d'état
PROBE_MS="${PROBE_MS:-1000}"           # connexion plus courte et sans données = simple sonde

# Le binaire s'appelle ggml-rpc-server dans les versions récentes (rpc-server avant)
RPC_BIN=""
for name in ggml-rpc-server rpc-server; do
    if [ -x "$LLAMA_DIR/build/bin/$name" ]; then RPC_BIN="$LLAMA_DIR/build/bin/$name"; break; fi
done

# Vérifier le binaire AVANT d'ouvrir le port dans le pare-feu
if [ -z "$RPC_BIN" ]; then
    echo "❌ serveur RPC introuvable dans $LLAMA_DIR/build/bin (ggml-rpc-server ou rpc-server)" >&2
    FOUND="$(find "$HOME" -maxdepth 6 -type f \( -name ggml-rpc-server -o -name rpc-server \) -perm -u+x 2>/dev/null | head -n 5 || true)"
    if [ -n "$FOUND" ]; then
        echo "Binaire(s) trouvé(s) ailleurs : corrige LLAMA_DIR dans config.env." >&2
        sed 's/^/   /' <<< "$FOUND" >&2
    elif [ -d "$LLAMA_DIR/.git" ]; then
        echo "Les sources sont là mais le build manque ou a échoué : lance ./01_build_llama_cpp.sh" >&2
    else
        echo "llama.cpp n'est pas cloné dans $LLAMA_DIR : lance ./01_build_llama_cpp.sh" >&2
    fi
    exit 1
fi

# Option d'écoute : par défaut le serveur n'écoute que sur 127.0.0.1, inutilisable depuis le master
HELP="$(timeout 10 "$RPC_BIN" --help 2>&1 || true)"
if grep -q -- ' -H' <<< "$HELP"; then
    HOST_OPT="-H"
elif grep -q -- '--host' <<< "$HELP"; then
    HOST_OPT="--host"
else
    echo "⚠️  Option d'écoute non détectée dans --help, j'utilise -H (vérifie : $RPC_BIN --help)." >&2
    HOST_OPT="-H"
fi

# Pare-feu : n'autorise que le master, en TCP, sur le port RPC
if command -v ufw >/dev/null 2>&1; then
    sudo ufw allow from "$MASTER_IP" to any port "$WORKER_PORT" proto tcp
    if sudo ufw status | grep -q 'Status: inactive'; then
        echo "⚠️  ufw est inactif : la règle n'est pas appliquée et le port $WORKER_PORT est ouvert à tout le réseau." >&2
        echo "   Pour l'activer : sudo ufw allow ssh && sudo ufw enable" >&2
    fi
else
    echo "⚠️  ufw absent : aucune règle de pare-feu appliquée, le port $WORKER_PORT est ouvert à tout le réseau." >&2
fi

ARGS=("$HOST_OPT" "$BIND_ADDR" -p "$WORKER_PORT")
[ "${RPC_CACHE:-0}" = "1" ] && ARGS+=(-c)

# ---------------------------------------------------------------------------
# Filtre des logs du serveur : horodate, et regroupe les "sondes" (connexion ouverte puis
# fermée sans données) au lieu d'afficher 3 lignes à chaque fois.
# ---------------------------------------------------------------------------
rpc_log_filter() {
    set +e
    local line t0=0 activity=0 probes=0 last_flush=0 hinted=0 now dur_ms last_probe=""

    flush_probes() {
        [ "$probes" -gt 0 ] || return 0
        log "ℹ️  $probes sonde(s) de connexion, dernière à $last_probe (ouverte puis fermée sans données : pas une session d'inférence)"
        if [ "$hinted" = 0 ]; then
            log "   ggml-rpc-server ne journalise pas l'IP source. Pour l'identifier : sudo tcpdump -ni any 'tcp port $WORKER_PORT and tcp[tcpflags] & tcp-syn != 0'"
            hinted=1
        fi
        probes=0; last_flush="$(now_s)"
    }

    while IFS= read -r line; do
        [ -z "$line" ] && continue
        case "$line" in
            "Accepted client connection") t0="$(now_us)"; activity=0; continue ;;
            "recv returned 0 (peer closed?)") continue ;;
            "Client connection closed")
                dur_ms=$(( ($(now_us) - t0) / 1000 ))
                if [ "$activity" = 0 ] && [ "$dur_ms" -lt "$PROBE_MS" ]; then
                    probes=$((probes + 1))
                    printf -v last_probe '%(%H:%M:%S)T' -1
                    now="$(now_s)"
                    [ $((now - last_flush)) -ge 30 ] && flush_probes
                else
                    flush_probes
                    log "🔌 Session client terminée (durée $(( (dur_ms + 500) / 1000 )) s)"
                fi
                continue ;;
        esac
        activity=1
        log "$line"
    done
    flush_probes
}

# ---------------------------------------------------------------------------
# Suivi en direct des connexions établies vers ce worker (IP source visible ici)
# ---------------------------------------------------------------------------
watch_worker_connections() {
    set +e
    local prev="" cur c ip n since=0 step=2
    while sleep "$step"; do
        cur="$(ss -Htn state established "( sport = :$WORKER_PORT )" 2>/dev/null | awk '{print $NF}' | sort)"
        while IFS= read -r c; do
            [ -z "$c" ] && continue
            grep -Fxq "$c" <<< "$prev" && continue
            ip="$(peer_ip "$c")"
            if [ "$ip" = "$MASTER_IP" ]; then
                log "🔗 Master connecté : $ip:${c##*:}"
            else
                log "⚠️  Connexion depuis une IP inattendue : $ip:${c##*:} (master attendu : $MASTER_IP)"
            fi
        done <<< "$cur"
        while IFS= read -r c; do
            [ -z "$c" ] && continue
            grep -Fxq "$c" <<< "$cur" || log "⛔ Connexion fermée : $(peer_ip "$c"):${c##*:}"
        done <<< "$prev"
        prev="$cur"

        since=$((since + step))
        if [ "$since" -ge "$LOG_INTERVAL" ]; then
            since=0
            n="$(grep -c . <<< "$cur" || true)"
            if [ "${n:-0}" -gt 0 ]; then
                log "✅ $n connexion(s) active(s) : $(tr '\n' ' ' <<< "$cur")"
            else
                log "⏳ En attente du master (aucune connexion active)"
            fi
        fi
    done
}

# ---------------------------------------------------------------------------
# Lancement
# ---------------------------------------------------------------------------
SRV_PID=""; WATCH_PID=""
cleanup() {
    trap - EXIT INT TERM
    if [ -n "$WATCH_PID" ]; then kill "$WATCH_PID" 2>/dev/null || true; fi
    if [ -n "$SRV_PID" ]; then kill "$SRV_PID" 2>/dev/null || true; fi
    return 0
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

STDBUF=()
command -v stdbuf >/dev/null 2>&1 && STDBUF=(stdbuf -oL -eL)     # logs en direct, pas par blocs

log "══ Worker RPC ══"
log "   Paquet         : ollama-cluster $PKG_VERSION ($PKG_DATE)"
log "   Configuration  : $CONFIG_FILE"
log "   Serveur        : $RPC_BIN"
log "   Écoute sur     : $BIND_ADDR:$WORKER_PORT${BIND_IP:+  (BIND_IP=$BIND_IP)}"
log "   IP de ce worker: $(hostname -I | xargs)"
log "   Master attendu : $MASTER_IP"
log "🚀 Démarrage : ${ARGS[*]}"

${STDBUF[@]+"${STDBUF[@]}"} "$RPC_BIN" "${ARGS[@]}" > >(rpc_log_filter) 2>&1 &
SRV_PID=$!

if command -v ss >/dev/null 2>&1; then
    watch_worker_connections &
    WATCH_PID=$!
else
    log "⚠️  'ss' absent : suivi des connexions indisponible."
fi

rc=0
wait "$SRV_PID" || rc=$?
sleep 0.3
log "⚠️  Serveur RPC arrêté (code $rc)"
exit "$rc"
