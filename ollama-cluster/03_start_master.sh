#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Fichier : 03_start_master.sh
# Paquet  : ollama-cluster 2.3.0 (2026-12-16)
# Modifié : 2026-12-16   (dernière modification du contenu de ce fichier)
# Rôle    : Démarre llama-server (API OpenAI, --metrics, mmproj vision, règle ufw de l'API)
# Où      : master
# ---------------------------------------------------------------------------
# À lancer sur le MASTER, une fois que 02_start_worker.sh tourne sur tous les workers.
# Reste au premier plan : laisse le terminal ouvert (Ctrl+C pour arrêter).
# Les logs sont horodatés ; l'état des connexions vers les workers est suivi en direct.
set -euo pipefail
source "$(dirname "$0")/lib_common.sh"
extract_config_opt "$@"; set -- ${REST_ARGS[@]+"${REST_ARGS[@]}"}   # --config FICHIER (ou CONFIG_FILE=...)
load_config                                                         # défaut : config.env à côté des scripts
require_config WORKER_IPS WORKER_PORT API_KEY
# Mode routeur : MODELS_PRESET = fichier de profils (plusieurs modèles, chacun avec sa configuration,
# chargés à la demande) ; sinon un seul modèle fixe : MODEL_PATH
ROUTER=0; MODELS_PRESET="${MODELS_PRESET:-}"; PRESET_RENDERED=""
if [ -n "$MODELS_PRESET" ]; then ROUTER=1; else require_config MODEL_PATH; fi

LOG_INTERVAL="${LOG_INTERVAL:-60}"     # secondes entre deux messages d'état

# config.env est commun à toutes les machines : signaler un lancement sur la mauvaise machine
if [ -n "${MASTER_IP:-}" ] && ! has_local_ip "$MASTER_IP"; then
    log "⚠️  Cette machine ($(hostname -I | xargs)) n'a pas l'IP du master ($MASTER_IP) : 03_start_master.sh se lance sur le master."
fi

LLAMA_SERVER="$LLAMA_DIR/build/bin/llama-server"
[ -x "$LLAMA_SERVER" ] || { echo "❌ llama-server introuvable : $LLAMA_SERVER (lance ./01_build_llama_cpp.sh)" >&2; exit 1; }
if [ "$ROUTER" = 0 ]; then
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
:
else
    MODEL_REF=""; MODEL_PATH=""; MMPROJ=""; MMPROJ_SRC=""
    case "$MODELS_PRESET" in /*) ;; *) MODELS_PRESET="$PKG_DIR/$MODELS_PRESET" ;; esac
    ROUTER_HELP="$(timeout 20 "$LLAMA_SERVER" --help 2>&1 || true)"
    grep -q -- '--models-preset' <<< "$ROUTER_HELP" \
        || { echo "❌ Ce llama-server ne gère pas le mode routeur (--models-preset) : mets-le à jour avec ./01_build_llama_cpp.sh (même version sur toutes les machines)." >&2; exit 1; }
    MODELS_MAX="${MODELS_MAX:-1}"
    [[ "$MODELS_MAX" =~ ^[0-9]+$ ]] || { echo "❌ MODELS_MAX doit être un entier (0 = illimité) : $MODELS_MAX" >&2; exit 1; }
    PRESET_RENDERED="$(mktemp "${TMPDIR:-/tmp}/models-preset.XXXXXX")"; chmod 600 "$PRESET_RENDERED"
    render_models_preset "$MODELS_PRESET" "$PRESET_RENDERED" || { rm -f "$PRESET_RENDERED"; exit 1; }
    mapfile -t PROFILES < <(sed -n 's/^\[\(.*\)\]$/\1/p' "$PRESET_RENDERED" | grep -vxF '*')
    log "🗂️  Mode routeur : ${#PROFILES[@]} profil(s) dans $MODELS_PRESET"
fi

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

if [ "$ROUTER" = 1 ]; then
    # Routeur : le contexte, les couches GPU, le tensor-split et le mmproj viennent des profils (section [*]
    # et sections de modèles). Les options passées ici seraient héritées par TOUS les modèles et prendraient
    # le dessus sur les profils : on ne passe donc que ce qui est commun (workers RPC, réseau, clé, métriques).
    ARGS=(--models-preset "$PRESET_RENDERED" --models-max "$MODELS_MAX" --rpc "$RPC_LIST"
          --host "${API_HOST:-0.0.0.0}" --port "${API_PORT:-8080}"
          --api-key "$API_KEY" --metrics)
    if [ "${MODELS_AUTOLOAD:-yes}" = no ]; then ARGS+=(--no-models-autoload); fi
else
    ARGS=(-m "$MODEL_PATH" --rpc "$RPC_LIST"
          -ngl "${N_GPU_LAYERS:-99}" -c "${CTX_SIZE:-8192}"
          --host "${API_HOST:-0.0.0.0}" --port "${API_PORT:-8080}"
          --api-key "$API_KEY"
          --metrics)   # --metrics : expose /metrics (utilisé par 04_monitor.sh pour les tokens/s)
    [ -n "${TENSOR_SPLIT:-}" ] && ARGS+=(--tensor-split "$TENSOR_SPLIT")
    [ -n "$MMPROJ" ] && ARGS+=(--mmproj "$MMPROJ")
    [ -n "$MMPROJ" ] && [ "${MMPROJ_OFFLOAD:-yes}" = no ] && ARGS+=(--no-mmproj-offload)
fi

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
                if [ "$ROUTER" = 1 ]; then log "⏳ Aucun worker connecté pour l'instant (routeur : aucun modèle chargé tant qu'aucune requête n'en demande un)"
                else log "⏳ Aucun worker connecté pour l'instant (chargement du modèle en cours ?)"; fi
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
    if [ -n "$PRESET_RENDERED" ]; then rm -f "$PRESET_RENDERED"; fi
    return 0
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

STDBUF=()
command -v stdbuf >/dev/null 2>&1 && STDBUF=(stdbuf -oL -eL)

log "══ Master llama-server ══"
log "   Paquet          : ollama-cluster $PKG_VERSION ($PKG_DATE)"
log "   Configuration   : $CONFIG_FILE"
log "   IP de ce master : $(hostname -I | xargs)"
log "   Workers         : $RPC_LIST"
if [ "$ROUTER" = 1 ]; then
    log "   Mode            : routeur multi-modèles (max chargés simultanément : $MODELS_MAX$([ "$MODELS_MAX" = 0 ] && echo ' = illimité'), chargement auto : ${MODELS_AUTOLOAD:-yes})"
    log "   Profils         : ${PROFILES[*]}   (champ \"model\" des requêtes = nom du profil)"
    log "   Défauts config  : contexte ${CTX_SIZE:-8192}, couches GPU ${N_GPU_LAYERS:-99}${TENSOR_SPLIT:+, tensor-split $TENSOR_SPLIT} (la section [*] puis chaque profil ont la priorité)"
else
    log "   Modèle          : ${MODEL_REF:+$MODEL_REF -> }$MODEL_PATH"
    [ -n "$MMPROJ" ] && log "   Vision (mmproj) : $MMPROJ${MMPROJ_OFFLOAD:+ (offload GPU : $MMPROJ_OFFLOAD)}"
    log "   Contexte / couches GPU : ${CTX_SIZE:-8192} / ${N_GPU_LAYERS:-99}${TENSOR_SPLIT:+ / tensor-split $TENSOR_SPLIT}"
fi
log "   API             : http://${API_HOST:-0.0.0.0}:${API_PORT:-8080}  (en-tête Authorization: Bearer <API_KEY>)"
log "   Depuis un autre poste : interface de chat http://$MASTER_IP:${API_PORT:-8080}/  (saisir la clé API dans les paramètres)"
log "                           API OpenAI : http://$MASTER_IP:${API_PORT:-8080}/v1  ($([ "$ROUTER" = 1 ] && echo "modèle : nom d'un profil" || echo "modèle : n'importe quel nom"))"
# Un modèle laissé en mémoire par Ollama occupe la VRAM dont llama-server a besoin
if pgrep -f '(^|/)ollama runner' >/dev/null 2>&1; then
    log "⚠️  Ollama a un modèle chargé en mémoire GPU (ollama runner). Libère la VRAM : ./llm_services.sh --stop"
fi

if [ "$ROUTER" = 1 ]; then log "🚀 Démarrage du routeur llama-server (les modèles se chargent à la première requête ; plusieurs minutes pour un gros modèle)"
else log "🚀 Démarrage de llama-server (le chargement d'un gros modèle peut durer plusieurs minutes)"; fi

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
