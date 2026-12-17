#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Fichier : 00_install_deps.sh
# Paquet  : ollama-cluster 2.2.0 (2026-12-16)
# Modifié : 2026-12-16   (dernière modification du contenu de ce fichier)
# Rôle    : Dépendances de compilation, contrôle GPU/CUDA, installation/mise à jour d'Ollama
# Où      : toutes les machines
# ---------------------------------------------------------------------------
# À lancer une fois sur CHAQUE machine (master et workers).
# Installe les dépendances de compilation, vérifie le GPU/CUDA, puis installe ou met à jour
# Ollama selon OLLAMA_UPDATE (config.env : auto par défaut = mise à jour si déjà installé).
set -euo pipefail
source "$(dirname "$0")/lib_common.sh"
extract_config_opt "$@"; set -- ${REST_ARGS[@]+"${REST_ARGS[@]}"}   # --config FICHIER (ou CONFIG_FILE=...)
load_config                                                         # défaut : config.env à côté des scripts

sudo apt-get update
# libssl-dev : requis par les versions récentes de llama.cpp ; libcurl4-openssl-dev : anciennes versions
sudo apt-get install -y build-essential cmake ninja-build ccache git pkg-config \
    libssl-dev libcurl4-openssl-dev

echo
if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
    echo "GPU détecté(s) :"
    nvidia-smi -L | sed 's/^/  /'
    if ! command -v nvcc >/dev/null 2>&1 && [ ! -x /usr/local/cuda/bin/nvcc ]; then
        echo "⚠️  CUDA Toolkit introuvable (nvcc) : nécessaire pour compiler avec le GPU."
        echo "   nvidia-smi ne montre que le pilote. Installe le CUDA Toolkit, ou compile sans GPU :"
        echo "   WITH_CUDA=0 ./01_build_llama_cpp.sh"
    else
        echo "✅ CUDA Toolkit : $( (command -v nvcc || echo /usr/local/cuda/bin/nvcc) )"
    fi
else
    echo "Aucun GPU NVIDIA détecté : compile avec WITH_CUDA=0 ./01_build_llama_cpp.sh"
fi

echo
update_ollama
