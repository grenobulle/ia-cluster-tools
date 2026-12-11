# IA Cluster tools

Scripts pour mettre en place un cluster IA sur une plateforme hétérogène (postes HP Z4 G4, Ubuntu) :
llama.cpp en mode RPC (1 master + workers), Ollama, gestion des modèles et tableau de bord de monitoring.

| Dossier | Contenu |
|---|---|
| [`ollama-cluster/`](ollama-cluster/README.md) | Le paquet de scripts à copier sur chaque machine (installation, démarrage, modèles, monitoring) |
| `docs/presentations/` | Présentation du projet (FR, EN, bilingue) |

Démarrage rapide : voir [`ollama-cluster/README.md`](ollama-cluster/README.md).

## Configuration et secrets

`ollama-cluster/config.env` est versionné avec `API_KEY="CHANGE_ME"`. **Ne committe jamais la vraie clé** : génère-la sur chaque machine avec
`openssl rand -hex 24` et garde le fichier en `chmod 600`. Une vérification CI refuse tout commit qui change cette valeur.
Pour garder une config locale sans la committer : `git update-index --skip-worktree ollama-cluster/config.env`.

## Travailler avec git

```bash
git switch -c ma-modification      # une branche par changement
bash -n ollama-cluster/*.sh        # vérification rapide avant commit
git commit -am "Décris le changement"
git push -u origin ma-modification # puis ouvre une Pull Request
```

Les scripts doivent rester exécutables (`chmod 755`) et en fin de ligne LF (géré par `.gitattributes`).
