#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Fichier : 01_build_llama_cpp.sh
# Paquet  : ollama-cluster 2.2.0 (2026-12-16)
# Modifié : 2026-12-16   (dernière modification du contenu de ce fichier)
# Rôle    : Clone/met à jour et compile llama.cpp (RPC, CUDA), puis met à jour Ollama
# Où      : toutes les machines
# ---------------------------------------------------------------------------
set -euo pipefail
source "$(dirname "$0")/lib_common.sh"
extract_config_opt "$@"; set -- ${REST_ARGS[@]+"${REST_ARGS[@]}"}   # --config FICHIER (ou CONFIG_FILE=...)
load_config                                                         # défaut : config.env à côté des scripts

# Met à jour llama.cpp (git pull + compilation), puis Ollama (voir OLLAMA_UPDATE dans config.env).
# WITH_CUDA=0 ./01_build_llama_cpp.sh  -> worker CPU-only
WITH_CUDA="${WITH_CUDA:-1}"
# Par défaut on compile tout : les noms de cibles changent selon les versions de llama.cpp
# (ex. rpc-server est devenu ggml-rpc-server). Pour réduire : BUILD_TARGETS="ggml-rpc-server llama-server"
BUILD_TARGETS="${BUILD_TARGETS-}"

if [ ! -d "$LLAMA_DIR/.git" ]; then
    git clone https://github.com/ggml-org/llama.cpp "$LLAMA_DIR"
else
    git -C "$LLAMA_DIR" pull --ff-only
fi
echo "Version : $(git -C "$LLAMA_DIR" rev-parse --short HEAD)  (doit être identique sur toutes les machines)"

# Générateur : Ninja s'il est installé, sinon Makefiles
if command -v ninja >/dev/null 2>&1; then GENERATOR="Ninja"; else GENERATOR="Unix Makefiles"; fi

# Un dossier build créé avec un autre générateur fait échouer cmake : on le nettoie
CACHE="$LLAMA_DIR/build/CMakeCache.txt"
if [ -f "$CACHE" ] && ! grep -qx "CMAKE_GENERATOR:INTERNAL=$GENERATOR" "$CACHE"; then
    echo "Le dossier build utilise un autre générateur CMake que '$GENERATOR' : nettoyage (une seule fois)."
    rm -rf "$LLAMA_DIR/build"
fi

CMAKE_ARGS=(-G "$GENERATOR" -DCMAKE_BUILD_TYPE=Release -DGGML_RPC=ON)

if [ "$WITH_CUDA" = "1" ]; then
    export PATH=/usr/local/cuda/bin:$PATH
    export LD_LIBRARY_PATH=/usr/local/cuda/lib64:${LD_LIBRARY_PATH:-}

    if ! command -v nvcc >/dev/null 2>&1; then
        echo "❌ nvcc introuvable : le CUDA Toolkit n'est pas installé (nvidia-smi ne montre que le pilote)." >&2
        echo "   Installe le CUDA Toolkit, ou compile sans GPU : WITH_CUDA=0 $0" >&2
        exit 1
    fi
    CMAKE_ARGS+=(-DGGML_CUDA=ON -DCMAKE_CUDA_COMPILER="$(command -v nvcc)")

    # Architecture(s) des GPU présents (ex. "86" ou "75;86"), compatible avec les anciens cmake
    ARCH="$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | sort -u | tr -d '.' | paste -sd';' - || true)"
    if [ -n "$ARCH" ]; then
        CMAKE_ARGS+=("-DCMAKE_CUDA_ARCHITECTURES=$ARCH")
        echo "Architecture CUDA : $ARCH"
    fi
fi

cd "$LLAMA_DIR"
cmake -B build "${CMAKE_ARGS[@]}"      # pas de rm -rf : build incrémental

BUILD_ARGS=(--build build --config Release -j "$(nproc)")
if [ -n "$BUILD_TARGETS" ]; then
    # shellcheck disable=SC2206
    BUILD_ARGS+=(--target $BUILD_TARGETS)
fi
cmake "${BUILD_ARGS[@]}"

RPC_FOUND=""
for name in ggml-rpc-server rpc-server; do
    [ -x "build/bin/$name" ] && RPC_FOUND="build/bin/$name" && break
done
if [ -n "$RPC_FOUND" ]; then echo "✅ serveur RPC : $LLAMA_DIR/$RPC_FOUND"; else echo "⚠️  aucun serveur RPC dans build/bin (ggml-rpc-server / rpc-server)"; fi
if [ -x build/bin/llama-server ]; then echo "✅ llama-server : $LLAMA_DIR/build/bin/llama-server"; else echo "⚠️  build/bin/llama-server absent"; fi

# Mise à jour d'Ollama (même politique que 00 : OLLAMA_UPDATE dans config.env)
echo
update_ollama
