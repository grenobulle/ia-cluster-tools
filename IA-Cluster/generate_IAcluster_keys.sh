#!/usr/bin/env bash
# ==============================================================================
#  INFORMATIONS SUR LE SCRIPT
# ==============================================================================
#  Nom                 : generate_IAcluster_keys.sh
#  Version             : 1.0.0
#  Date de création    : 2026-10-23
#  Auteur              : IA Collaboratrice, Gemini latest 2026-10-23, généré à la demande de l'utilisateur Ayman SARHAN
#  Mainteneur          : Ayman SARHAN
#  Licence             : MIT (Utilisation, modification et distribution libres)
#  Droits d'auteur     : Copyright (c) 2026 Entreprise / Utilisateur
#
#  Outils de développement :
#      - GNU Bash 5.2 : contrôle de syntaxe et d'exécution
#      - OpenSSH ssh-keygen : utilitaire natif de génération cryptographique
#  Plateforme cible    : Linux / Unix (générique, testé sur Ubuntu/Debian)
#  Statut des tests    : validé en environnement d'administration local
#
#  Historique des versions :
#      1.0.0 (2026-10-23)  Version initiale : création sécurisée du dossier,
#                          génération automatique du couple de clés Ed25519
#                          et affichage des formats d'intégration pour le
#                          script de provisionnement.
# ==============================================================================
#
# generate_cluster_keys.sh
# - Prépare un répertoire local sécurisé (~/.ssh/ia-cluster)
# - Génère un couple de clés SSH basé sur l'algorithme Ed25519
# - Restreint rigoureusement les permissions Unix sur les fichiers générés
# - Formate la sortie pour faciliter l'injection dans setup_ia_cluster_user.sh
#
# Usage :
#   ./generate_cluster_keys.sh
#
# Note de sécurité : 
#   Ce script s'exécute sans privilèges root (pas de sudo) pour garantir que
#   les clés appartiennent à votre utilisateur d'administration actuel.
# ==============================================================================

set -euo pipefail

# --- CONFIGURATION ---
KEY_DIR="$HOME/.ssh/ia-cluster"
KEY_NAME="id_ed25519_cluster"
KEY_PATH="${KEY_DIR}/${KEY_NAME}"
COMMENT="IA-Cluster_user@$(hostname)-$(date +%Y%m%d)"

echo -e "\e[1;34m━━━ Génération des clés SSH pour le Cluster IA ━━━\e[0m"

# 1. Création du dossier sécurisé si inexistant
if [ ! -d "$KEY_DIR" ]; then
    mkdir -p "$KEY_DIR"
    chmod 700 "$KEY_DIR"
    echo "[OK] Dossier créé : $KEY_DIR (permissions 700)"
fi

# 2. Vérification pour ne pas écraser une clé existante
if [ -f "$KEY_PATH" ]; then
    echo -e "\e[1;31m[ERREUR]\e[0m Une clé existe déjà à l'emplacement : $KEY_PATH"
    echo "Génération annulée pour éviter toute perte de données."
    exit 1
fi

# 3. Génération de la clé Ed25519 sans mot de passe (pour l'automatisation du cluster)
echo "[..] Génération du couple de clés Ed25519..."
ssh-keygen -t ed25519 -N "" -f "$KEY_PATH" -C "$COMMENT"

# 4. Sécurisation explicite des fichiers
chmod 600 "$KEY_PATH"
chmod 644 "${KEY_PATH}.pub"

echo -e "\e[1;32m[OK] Clés générées avec succès !\e[0m"
echo "--------------------------------------------------------"
echo "Clé PRIVÉE (À GARDER SECRÈTE) : $KEY_PATH"
echo "Clé PUBLIQUE (À DISTRIBUER)    : ${KEY_PATH}.pub"
echo "--------------------------------------------------------"

# 5. Affichage des instructions pour le script précédent
echo -e "\n\e[1;36m💡 COMMENT L'UTILISER DANS LE SCRIPT setup_ia_cluster_user.sh :\e[0m"
echo "Option A : Copiez-collez la ligne suivante dans la section CONFIGURATION du script :"
echo -e "\e[33mSSH_PUBLIC_KEY=\"$(cat "${KEY_PATH}.pub")\"\e[0m"
echo ""
echo "Option B : Lancez simplement votre script en lui passant le chemin du fichier .pub :"
echo -e "\e[32msudo ./setup_ia_cluster_user.sh \"${KEY_PATH}.pub\"\e[0m"

