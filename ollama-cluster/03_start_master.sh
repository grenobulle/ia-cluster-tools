#!/usr/bin/env bash
# À lancer sur le MASTER, une fois que 02_start_worker.sh tourne sur tous les workers.
# Reste au premier plan : laisse le terminal ouvert (Ctrl+C pour arrêter).
# Les logs sont horodatés ; l'état des connexions vers les workers est suivi en direct.
set -euo pipefail
source "$(dirname "$0")/config.env"
source "$(dirname "$0")/lib_common.sh"
require_config MODEL_PATH WORKER_IPS WORKER_PORT API_KEY

LOG_INTERVAL="${LOG_INTERVAL:-60}"     # secondes entre deux messages d'état

# config.env est commun à toutes les machines : signaler un lancement sur la mauvaise machine
if [ -n "${MASTER_IP:-}" ] && ! has_local_ip "$MASTER_IP"; then
    log "⚠️  Cette machine ($(hostname -I | xargs)) n'a pas l'IP du master ($MASTER_IP) : 03_start_master.sh se lance sur le master."
fi

LLAMA_SERVER="$LLAMA_DIR/build/bin/llama-server"
[ -x "$LLAMA_SERVER" ] || { echo "❌ llama-server introuvable : $LLAMA_SERVER (lance ./01_build_llama_cpp.sh)" >&2; exit 1; }
# MODEL_PATH peut être un chemin GGUF ou "ollama:nom[:tag]" (modèle téléchargé par Ollama)
MODEL_REF=""
if [[ "$MODEL_PATH" == ollama:* ]]; then
    MODEL_REF="$MODEL_PATH"
    MODEL_PATH="$(resolve_ollama_model "$MODEL_REF")" || exit 1
    log "📦 $MODEL_REF -> $MODEL_PATH ($(stat -c %s "$MODEL_PATH" | awk '{printf "%.1f", $1/1073741824}') Go)"
fi
[ -f "$MODEL_PATH" ] || { echo "❌ Modèle introuvable : $MODEL_PATH" >&2; exit 1; }

# Projecteur vision (mmproj) pour les modèles multimodaux : MMPROJ_PATH = chemin | ollama:<nom> | none | vide (auto)
MMPROJ=""; MMPROJ_SRC=""
case "${MMPROJ_PATH:-}" in
    none|off|no) log "🖼️  mmproj désactivé (MMPROJ_PATH=none) : modèle utilisé en texte seul" ;;
    "")
        if [ -n "$MODEL_REF" ]; then
            rc=0; MMPROJ="$(resolve_ollama_model "$MODEL_REF" projector)" || rc=$?
            if [ "$rc" = 1 ]; then exit 1
            elif [ "$rc" = 2 ]; then MMPROJ=""
            else MMPROJ_SRC="auto : couche projecteur du modèle Ollama"; fi
        else
            mapfile -t _mm < <(find "$(dirname "$MODEL_PATH")" -maxdepth 1 -type f -iname 'mmproj*.gguf' 2>/dev/null | sort)
            if [ "${#_mm[@]}" -eq 1 ]; then MMPROJ="${_mm[0]}"; MMPROJ_SRC="auto : à côté du modèle"
            elif [ "${#_mm[@]}" -gt 1 ]; then
                log "⚠️  ${#_mm[@]} fichiers mmproj à côté du modèle : aucun utilisé. Choisis-en un avec MMPROJ_PATH dans config.env :"
                printf '     %s\n' "${_mm[@]}" >&2
            fi
        fi ;;
    ollama:*)
        rc=0; MMPROJ="$(resolve_ollama_model "$MMPROJ_PATH" projector)" || rc=$?
        [ "$rc" = 1 ] && exit 1
        [ "$rc" = 2 ] && { echo "❌ Le modèle $MMPROJ_PATH n'a pas de projecteur vision (mmproj)." >&2; exit 1; }
        MMPROJ_SRC="projecteur de $MMPROJ_PATH" ;;
    *)
        [ -f "$MMPROJ_PATH" ] || { echo "❌ mmproj introuvable : $MMPROJ_PATH (MMPROJ_PATH dans config.env ; 'none' pour désactiver)" >&2; exit 1; }
        MMPROJ="$MMPROJ_PATH"; MMPROJ_SRC="MMPROJ_PATH" ;;
esac
[ -n "$MMPROJ" ] && log "🖼️  mmproj : $MMPROJ ($MMPROJ_SRC)"

# ---------------------------------------------------------------------------
# Vérification des workers (connexion TCP + temps de réponse)
# ---------------------------------------------------------------------------
RPC_LIST=""
WORKERS=()
for ip in $WORKER_IPS; do
    t0="$(now_us)"
    if ! timeout 3 bash -c "</dev/tcp/$ip/$WORKER_PORT" 2>/dev/null; then
        echo "❌ Worker injoignable : $ip:$WORKER_PORT" >&2
        echo "   02_start_worker.sh est-il lancé ? IP correcte ? règle ufw pour $(hostname -I | awk '{print $1}') ?" >&2
        exit 1
    fi
    log "✅ Worker $ip:$WORKER_PORT joignable (connexion TCP en $(( ($(now_us) - t0) / 1000 )) ms)"
    WORKERS+=("$ip")
    RPC_LIST+="${RPC_LIST:+,}$ip:$WORKER_PORT"
done

# Pare-feu : ouvrir l'API aux autres postes (API_ALLOW_FROM : "auto" = le réseau local du master, "any",
# une liste de CIDR, ou "none" pour ne rien toucher). Sans effet si l'API n'écoute qu'en local.
API_PORT_="${API_PORT:-8080}"
if [ "${API_HOST:-0.0.0.0}" != "127.0.0.1" ] && [ "${API_ALLOW_FROM:-auto}" != "none" ] && command -v ufw >/dev/null 2>&1; then
    if sudo -n true 2>/dev/null || [ -t 0 ]; then
        if sudo ufw status 2>/dev/null | grep -q 'Status: active'; then
            ALLOW="${API_ALLOW_FROM:-auto}"
            if [ "$ALLOW" = auto ]; then
                ALLOW="$(python3 - "$MASTER_IP" <<'PY' 2>/dev/null || true
import ipaddress, subprocess, sys
ip = sys.argv[1]
for l in subprocess.run(["ip", "-4", "-o", "addr"], capture_output=True, text=True).stdout.splitlines():
    f = l.split()
    if len(f) > 3 and f[3].split("/")[0] == ip:
        print(ipaddress.ip_interface(f[3]).network)
PY
)"
                [ -n "$ALLOW" ] || { log "⚠️  Réseau local du master introuvable : règle ufw de l'API non ajoutée (définis API_ALLOW_FROM)."; ALLOW=none; }
            fi
            if [ "$ALLOW" = any ]; then
                sudo ufw allow "$API_PORT_/tcp" >/dev/null && log "Pare-feu : port API $API_PORT_/tcp ouvert à tous"
            elif [ "$ALLOW" != none ]; then
                for net in $ALLOW; do
                    sudo ufw allow from "$net" to any port "$API_PORT_" proto tcp >/dev/null && log "Pare-feu : API ouverte à $net (port $API_PORT_/tcp)"
                done
            fi
        fi
    else
        log "ℹ️  sudo demande un mot de passe : règle ufw de l'API non ajoutée (ouvre le port $API_PORT_/tcp à la main si besoin)."
    fi
fi

ARGS=(-m "$MODEL_PATH" --rpc "$RPC_LIST"
      -ngl "${N_GPU_LAYERS:-99}" -c "${CTX_SIZE:-8192}"
      --host "${API_HOST:-0.0.0.0}" --port "${API_PORT:-8080}"
      --api-key "$API_KEY"
      --metrics)   # --metrics : expose /metrics (utilisé par 04_monitor.sh pour les tokens/s)
[ -n "${TENSOR_SPLIT:-}" ] && ARGS+=(--tensor-split "$TENSOR_SPLIT")
[ -n "$MMPROJ" ] && ARGS+=(--mmproj "$MMPROJ")
[ -n "$MMPROJ" ] && [ "${MMPROJ_OFFLOAD:-yes}" = no ] && ARGS+=(--no-mmproj-offload)

# ---------------------------------------------------------------------------
# Filtre des logs de llama-server : horodate et repère les lignes utiles
#   🔗 lignes RPC (connexion aux workers, répartition des couches)
#   ✅ serveur prêt   ❌ erreurs
# ---------------------------------------------------------------------------
llama_log_filter() {
    set +e
    local line low tag
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        low="${line,,}"
        tag=""
        case "$low" in
            *error*|*failed*)      tag="❌ " ;;
            *"listening on"*)      tag="✅ " ;;
            *rpc*)                 tag="🔗 " ;;
        esac
        log "$tag$line"
    done
}

# ---------------------------------------------------------------------------
# Suivi en direct des connexions établies vers les workers
# ---------------------------------------------------------------------------
watch_worker_links() {
    set +e
    local prev_up="" up c ip n since=0 step=2 total="${#WORKERS[@]}"
    while sleep "$step"; do
        up=""
        while IFS= read -r c; do
            [ -n "$c" ] && up+="$(peer_ip "$c")"$'\n'
        done < <(ss -Htn state established "( dport = :$WORKER_PORT )" 2>/dev/null | awk '{print $NF}')

        n=0
        for ip in "${WORKERS[@]}"; do
            if grep -Fxq "$ip" <<< "$up"; then
                n=$((n + 1))
                grep -Fxq "$ip" <<< "$prev_up" || log "🔗 Connecté au worker $ip:$WORKER_PORT"
            else
                grep -Fxq "$ip" <<< "$prev_up" && log "⛔ Connexion perdue avec le worker $ip:$WORKER_PORT"
            fi
        done
        prev_up="$up"

        since=$((since + step))
        if [ "$since" -ge "$LOG_INTERVAL" ]; then
            since=0
            if [ "$n" -eq "$total" ]; then
                log "✅ $n/$total worker(s) connecté(s)"
            elif [ "$n" -eq 0 ]; then
                log "⏳ Aucun worker connecté pour l'instant (chargement du modèle en cours ?)"
            else
                log "⚠️  $n/$total worker(s) connecté(s)"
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
command -v stdbuf >/dev/null 2>&1 && STDBUF=(stdbuf -oL -eL)

log "══ Master llama-server ══"
log "   IP de ce master : $(hostname -I | xargs)"
log "   Workers         : $RPC_LIST"
log "   Modèle          : ${MODEL_REF:+$MODEL_REF -> }$MODEL_PATH"
[ -n "$MMPROJ" ] && log "   Vision (mmproj) : $MMPROJ${MMPROJ_OFFLOAD:+ (offload GPU : $MMPROJ_OFFLOAD)}"
log "   Contexte / couches GPU : ${CTX_SIZE:-8192} / ${N_GPU_LAYERS:-99}${TENSOR_SPLIT:+ / tensor-split $TENSOR_SPLIT}"
log "   API             : http://${API_HOST:-0.0.0.0}:${API_PORT:-8080}  (en-tête Authorization: Bearer <API_KEY>)"
log "   Depuis un autre poste : interface de chat http://$MASTER_IP:${API_PORT:-8080}/  (saisir la clé API dans les paramètres)"
log "                           API OpenAI : http://$MASTER_IP:${API_PORT:-8080}/v1  (modèle : n'importe quel nom)"
# Un modèle laissé en mémoire par Ollama occupe la VRAM dont llama-server a besoin
if pgrep -f '(^|/)ollama runner' >/dev/null 2>&1; then
    log "⚠️  Ollama a un modèle chargé en mémoire GPU (ollama runner). Libère la VRAM : ./llm_services.sh --stop"
fi

log "🚀 Démarrage de llama-server (le chargement d'un gros modèle peut durer plusieurs minutes)"

${STDBUF[@]+"${STDBUF[@]}"} "$LLAMA_SERVER" "${ARGS[@]}" > >(llama_log_filter) 2>&1 &
SRV_PID=$!

if command -v ss >/dev/null 2>&1; then
    watch_worker_links &
    WATCH_PID=$!
else
    log "⚠️  'ss' absent : suivi des connexions indisponible."
fi

rc=0
wait "$SRV_PID" || rc=$?
sleep 0.3
log "⚠️  llama-server arrêté (code $rc)"
exit "$rc"
