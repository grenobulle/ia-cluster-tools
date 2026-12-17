#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Fichier : 04_monitor.sh
# Paquet  : ollama-cluster 2.3.0 (2026-12-16)
# Modifié : 2026-12-16   (dernière modification du contenu de ce fichier)
# Rôle    : Tableau de bord web (master) ou agent de mesure (workers)
# Où      : master + workers
# ---------------------------------------------------------------------------
# Moniteur du cluster : tableau de bord web en temps réel (GPU, tokens, réseau, CPU, mémoire, températures…).
#
#   Sur le MASTER  : ./04_monitor.sh            -> serveur web http://<MASTER_IP>:MONITOR_PORT
#   Sur chaque WORKER : ./04_monitor.sh         -> agent de mesure (le master vient lire ses mesures)
#
# Le rôle est détecté d'après les IP de la machine ; forcer : ./04_monitor.sh master|agent
# Reste au premier plan (Ctrl+C pour arrêter). Aucun paquet à installer : Python 3 suffit.
set -euo pipefail
source "$(dirname "$0")/lib_common.sh"
extract_config_opt "$@"; set -- ${REST_ARGS[@]+"${REST_ARGS[@]}"}   # --config FICHIER (ou CONFIG_FILE=...)
load_config                                                         # défaut : config.env à côté des scripts
require_config MASTER_IP API_KEY

log "Configuration : $CONFIG_FILE"
ROLE="${1:-auto}"
case "$ROLE" in
    auto)
        if has_local_ip "$MASTER_IP"; then ROLE=master; else ROLE=agent; fi ;;
    master|agent) ;;
    *) echo "Usage : $0 [master|agent]" >&2; exit 2 ;;
esac

command -v python3 >/dev/null 2>&1 || { echo "❌ python3 est requis (sudo apt install python3)." >&2; exit 1; }
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' \
    || { echo "❌ Python 3.8 minimum requis (trouvé : $(python3 -V 2>&1))." >&2; exit 1; }
[ -f "$SCRIPT_DIR/monitor.py" ] || { echo "❌ monitor.py introuvable dans $SCRIPT_DIR" >&2; exit 1; }
command -v nvidia-smi >/dev/null 2>&1 || echo "⚠️  nvidia-smi absent : les indicateurs GPU resteront vides sur cette machine." >&2

export MASTER_IP WORKER_IPS WORKER_PORT API_PORT API_KEY API_HOST SCRIPT_DIR
export MODELS_PRESET MODELS_MAX MODELS_AUTOLOAD OLLAMA_HOST
export MONITOR_PORT MONITOR_HOST MONITOR_AGENT_PORT MONITOR_INTERVAL MONITOR_HISTORY_MIN MONITOR_IFACE MONITOR_DISKS MONITOR_AUTH MONITOR_LOG_DIR

if [ "$ROLE" = master ]; then
    if ! has_local_ip "$MASTER_IP" && [ "${FORCE_ROLE:-0}" != 1 ]; then
        echo "❌ Cette machine n'est pas le master ($MASTER_IP). Pour un agent : ./04_monitor.sh agent (FORCE_ROLE=1 pour forcer)." >&2
        exit 1
    fi
    require_config WORKER_IPS
    [ -f "$SCRIPT_DIR/monitor.html" ] || { echo "❌ monitor.html introuvable dans $SCRIPT_DIR" >&2; exit 1; }
    if command -v ufw >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        if sudo ufw status | grep -q 'Status: active'; then
            sudo ufw allow "${MONITOR_PORT}/tcp" >/dev/null && log "Pare-feu : port ${MONITOR_PORT}/tcp ouvert"
        fi
    fi
    [ -z "$MONITOR_AUTH" ] && log "ℹ️  Tableau de bord sans mot de passe : définis MONITOR_AUTH=\"utilisateur:motdepasse\" dans config.env pour le protéger."
    log "Tableau de bord : http://$MASTER_IP:$MONITOR_PORT/   (Ctrl+C pour arrêter)"
    log "Les workers doivent faire tourner : ./04_monitor.sh (agent sur le port $MONITOR_AGENT_PORT)"
    exec python3 -I "$SCRIPT_DIR/monitor.py" server
fi

# --- agent (worker) ---
if has_local_ip "$MASTER_IP" && [ "${FORCE_ROLE:-0}" != 1 ]; then
    echo "❌ Cette machine est le master : lance ./04_monitor.sh sans argument (ou FORCE_ROLE=1)." >&2
    exit 1
fi
BIND_ADDR="$(resolve_bind_ip)"
export BIND_ADDR
if command -v ufw >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    if sudo ufw status | grep -q 'Status: active'; then
        sudo ufw allow from "$MASTER_IP" to any port "$MONITOR_AGENT_PORT" proto tcp >/dev/null \
            && log "Pare-feu : $MASTER_IP autorisé sur le port ${MONITOR_AGENT_PORT}/tcp"
    fi
fi
log "Agent de mesure sur $BIND_ADDR:$MONITOR_AGENT_PORT (lecture réservée au porteur de la clé API ; Ctrl+C pour arrêter)"
exec python3 -I "$SCRIPT_DIR/monitor.py" agent
