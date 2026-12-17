#!/bin/bash
# ---------------------------------------------------------------------------
# Fichier : find_llms.sh
# Paquet  : ollama-cluster 2.3.0 (2026-12-16)
# Modifié : 2026-12-10   (dernière modification du contenu de ce fichier)
# Rôle    : Inventaire en lecture seule des modèles présents sur la machine (sudo)
# Où      : machine qui stocke des modèles
# ---------------------------------------------------------------------------

# Vérification des privilèges root pour pouvoir lire tous les comptes utilisateurs
if [ "$EUID" -ne 0 ]; then
  echo "Erreur : Exécutez ce script avec sudo pour scanner tous les comptes utilisateurs."
  echo "Usage : sudo ./find_llms.sh"
  exit 1
fi

echo "=== Recherche des modèles LLM sur le système ==="
echo ""

# 1. Recherche des fichiers de poids de modèles (taille > 100 Mo pour éviter les faux positifs)
echo "--- 1. Fichiers de modèles (.gguf, .safetensors, .ggml, .bin > 100 Mo) ---"
find /home /root /usr/share /opt /var/lib -type f \
  \( -iname "*.gguf" -o -iname "*.safetensors" -o -iname "*.ggml" -o -iname "pytorch_model*.bin" -o -iname "consolidated.*.pth" \) \
  -size +100M -exec du -h {} + 2>/dev/null | sort -hr

echo ""

# 2. Recherche spécifique des dépôts Ollama (blobs > 100 Mo)
echo "--- 2. Modèles Ollama (blobs > 100 Mo) ---"
find /home /root /usr/share/ollama -type d -name "blobs" 2>/dev/null | while read -r blob_dir; do
  echo "Dépôt Ollama trouvé : $blob_dir"
  find "$blob_dir" -type f -size +100M -exec du -h {} + 2>/dev/null | sort -hr
done

echo ""

# 3. Recherche des caches Hugging Face par utilisateur
echo "--- 3. Caches Hugging Face détectés ---"
find /home /root -type d -path "*/.cache/huggingface/hub" 2>/dev/null | while read -r hf_dir; do
  size=$(du -sh "$hf_dir" 2>/dev/null | cut -f1)
  echo "Cache Hugging Face ($size) : $hf_dir"
  ls -1 "$hf_dir" | grep "^models--" | sed 's/^models--/  -> /g; s/--/\//g'
done

echo ""
echo "=== Recherche terminée ==="
