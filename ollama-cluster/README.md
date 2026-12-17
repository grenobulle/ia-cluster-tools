# Cluster llama.cpp (RPC) : scripts

> **Paquet ollama-cluster 2.3.0** · 2026-12-16 · même version sur toutes les machines (affichée au démarrage de `02` et `03`). Chaque fichier porte en en-tête sa version et la date de sa dernière modification.

Inférence distribuée d'un gros modèle GGUF sur plusieurs machines : les **workers** exposent leur GPU via `ggml-rpc-server`, le **master** lance `llama-server` et répartit les couches.

## Emplacement

Copier ce dossier sur **chaque** machine, au même chemin (recommandé : `~/ollama-cluster/`).

```
~/ollama-cluster/
├── config.env.template       modèle de configuration (aucun secret) : cp config.env.template config.env
├── config.env                configuration commune (copie du modèle, à remplir ; identique sur chaque machine)
├── lib_common.sh             fonctions communes (logs, modèles Ollama, mise à jour d'Ollama) : ne pas lancer
├── 00_install_deps.sh        dépendances de compilation + installation/mise à jour d'Ollama (OLLAMA_UPDATE)
├── 01_build_llama_cpp.sh     clone/met à jour et compile llama.cpp, puis met à jour Ollama (OLLAMA_UPDATE)
├── 02_start_worker.sh        démarre le serveur RPC        (workers)
├── 03_start_master.sh        démarre llama-server          (master)
├── 04_monitor.sh             tableau de bord web (master) + agents de mesure (workers)
├── monitor.py, monitor.html  collecteur Python (stdlib) et page web, lancés par 04 : ne pas lancer à la main
├── llm_services.sh           utilitaire : vérifie/arrête Ollama, vLLM et llama.cpp (llama-server, ggml-rpc-server)
├── model_upload_ollama.sh    utilitaire : télécharge des modèles Ollama
├── ollama_set_models_dir.sh  utilitaire : applique OLLAMA_MODELS au service systemd ollama
├── ollama_merge_stores.sh    utilitaire : fusionne plusieurs magasins Ollama dans un seul (OLLAMA_MODELS)
├── consolidate_models.sh     utilitaire : regroupe tous les modèles sur 2 partitions (local + NAS)
├── find_llms.sh              utilitaire : inventaire en lecture seule des modèles présents sur la machine
├── models.conf               liste des modèles pour model_upload_ollama.sh
├── models.ini.template       modèle de profils du mode routeur (plusieurs modèles) : cp models.ini.template models.ini
└── llama.cpp/                créé par 01 (sources + build/)
```

Lancer les scripts avec `./script.sh` depuis ce dossier (`chmod +x *.sh` si besoin).

## Qui lance quoi

| Script | Master | Worker(s) |
|---|:---:|:---:|
| `config.env` (à éditer une fois, **identique partout**) | oui | oui |
| `00_install_deps.sh` | oui | oui |
| `llm_services.sh --stop` (optionnel) | oui | oui |
| `model_upload_ollama.sh`, `ollama_set_models_dir.sh` (optionnels) | oui (là où Ollama stocke les modèles) | non |
| `ollama_merge_stores.sh`, `consolidate_models.sh`, `find_llms.sh` (optionnels) | sur chaque machine qui stocke des modèles | idem |
| `01_build_llama_cpp.sh` | oui | oui |
| `02_start_worker.sh` | non | oui |
| `03_start_master.sh` | oui | non |
| `04_monitor.sh` (optionnel) | oui : tableau de bord web | oui : agent de mesure |

## Ordre d'exécution

1. **Configurer** : `cp config.env.template config.env && chmod 600 config.env`, puis remplir `config.env` **une seule fois** (sur le master) : `WORKER_IPS`, `MASTER_IP`, `MODEL_PATH`, `API_KEY`. Les valeurs `CHANGE_ME` bloquent les scripts. Copier ensuite tout le dossier, `config.env` compris, sur chaque machine (voir « Un seul `config.env` pour toutes les machines »).
2. **Dépendances**, sur chaque machine : `./00_install_deps.sh` (met aussi Ollama à jour s'il est installé ; `OLLAMA_UPDATE=yes` pour l'installer)
3. **Libérer le GPU** (optionnel, si Ollama ou vLLM tournent) :
   ```bash
   ./llm_services.sh            # vérification seule, ne modifie rien
   ./llm_services.sh --stop     # arrête Ollama, vLLM, llama-server et ggml-rpc-server (systemd / Docker / processus) ; --disable empêche le redémarrage
   ```
4. **Compiler**, sur chaque machine : `./01_build_llama_cpp.sh`
   - La version affichée (`Version : xxxxxxx`) doit être **identique** partout (protocole RPC).
   - Machine sans GPU NVIDIA : `WITH_CUDA=0 ./01_build_llama_cpp.sh`
   - Relancer ce script suffit pour tout mettre à jour : llama.cpp (git pull + compilation) puis Ollama.
5. **Workers d'abord** : `./02_start_worker.sh` (terminal ouvert).
6. **Master ensuite** : `./03_start_master.sh` (vérifie que chaque worker répond, puis lance l'API).
7. **Tester** :
   ```bash
   curl http://<MASTER_IP>:8080/v1/models -H "Authorization: Bearer <API_KEY>"
   ```

## Variables de `config.env`

Le fichier est commenté ligne par ligne ; voici le résumé. Les variables `MODELS_P1`, `MODELS_P2`, `CONSOLIDATE_*` et `OLLAMA_MODELS` peuvent être surchargées par l'environnement (`MODELS_P2=/mnt/x sudo -E ./consolidate_models.sh plan`). « Master » = `03_start_master.sh`, « worker » = `02_start_worker.sh`.

| Variable | Utilisée par | Rôle | Exemples |
|---|---|---|---|
| `LLAMA_DIR` | toutes | Dossier de llama.cpp (cloné et compilé par `01`) | défaut : `./llama.cpp` à côté des scripts |
| `MASTER_IP` | worker | IP du master ; seule adresse autorisée dans ufw pour le port RPC | `172.26.22.147` |
| `WORKER_IPS` | master | IP des workers, séparées par des espaces | `"172.26.22.11 172.26.22.12"` |
| `WORKER_PORT` | master + worker | Port TCP du serveur RPC (identique partout, distinct de `API_PORT`) | `50052` |
| `BIND_IP` | worker | Adresse d'écoute du serveur RPC (option `-H`). `auto` (défaut) = l'IP de la machine utilisée pour joindre le master, donc la bonne sur chaque worker avec un fichier commun | `"auto"`, `"0.0.0.0"`, `"172.26.22.196"` |
| `RPC_CACHE` | worker | `1` = cache local des tenseurs (option `-c`), rechargements plus rapides | `0` / `1` |
| `MMPROJ_PATH` | master | Projecteur vision (`mmproj`) : vide = automatique, chemin GGUF, `ollama:<nom>`, ou `none` pour désactiver | `""`, `"$HOME/models/mmproj-F16.gguf"`, `"none"` |
| `MMPROJ_OFFLOAD` | master | `yes` = projecteur sur le GPU du master, `no` = sur CPU (économise de la VRAM) | `yes`, `no` |
| `MODELS_PRESET` | master | Fichier de profils (INI) : active le **mode routeur** (plusieurs modèles, une configuration chacun, chargés à la demande) ; vide = un seul modèle (`MODEL_PATH`). Relatif = dossier des scripts | `""`, `"models.ini"` |
| `MODELS_MAX` | master (routeur) | Modèles chargés en même temps (`0` = illimité) ; chacun occupe de la VRAM du cluster | `1`, `2` |
| `MODELS_AUTOLOAD` | master (routeur) | `yes` = un modèle non chargé l'est à la première requête qui le nomme ; `no` = chargement explicite seulement | `yes`, `no` |
| `MODEL_PATH` | master | Modèle à servir : chemin GGUF, ou `ollama:<nom>` pour un modèle téléchargé par Ollama | `"$HOME/models/qwen2.5-72b-q4_k_m.gguf"`, `"ollama:qwen3.5:35b-a3b-q8_0"` |
| `API_KEY` | master | Clé exigée par l'API (`Authorization: Bearer ...`) | `openssl rand -hex 24` |
| `API_HOST` | master | Adresse d'écoute de l'API | `"0.0.0.0"` (réseau), `"127.0.0.1"` (local) |
| `API_PORT` | master | Port HTTP de l'API | `8080` |
| `API_ALLOW_FROM` | master | Postes autorisés dans ufw pour l'API : `auto` (réseau du master), CIDR, `any`, `none` | `"auto"`, `"172.26.0.0/16"` |
| `CTX_SIZE` | master | Contexte en tokens (option `-c`) ; plus il est grand, plus le cache KV consomme de VRAM | `4096`, `8192`, `32768` |
| `N_GPU_LAYERS` | master | Couches placées sur les GPU, workers inclus (option `-ngl`) ; `99` = toutes | `99`, `40`, `0` |
| `TENSOR_SPLIT` | master | Proportions de répartition entre périphériques (option `--tensor-split`) ; vide = automatique | `""`, `"2,1"`, `"1,1,1"` |
| `OLLAMA_UPDATE` | toutes | Politique de mise à jour d'Ollama par `00` et `01` : `auto` (si installé et plus ancien), `yes` (installe aussi si absent), `no` | `auto` |
| `OLLAMA_MODELS` | master (ou machine qui télécharge) | Dossier des modèles d'Ollama ; vide = détection automatique. Lu par `model_upload_ollama.sh` et `03` (`ollama:<nom>`) ; ne change pas à lui seul le dossier du service | `"/data/ollama/models"` |
| `MONITOR_PORT` | `04` master | Port du tableau de bord : `http://<MASTER_IP>:<port>` | `8090` |
| `MONITOR_HOST` | `04` master | Adresse d'écoute du tableau de bord | `"0.0.0.0"`, `"127.0.0.1"` |
| `MONITOR_AGENT_PORT` | `04` master + workers | Port des agents sur les workers (lecture avec `API_KEY`) | `9101` |
| `MONITOR_INTERVAL` | `04` | Secondes entre deux mesures | `2` |
| `MONITOR_HISTORY_MIN` | `04` master | Minutes d'historique gardées en mémoire (perdues à l'arrêt) | `60` |
| `MONITOR_IFACE` | `04` | Interface réseau mesurée ; `auto` = celle qui mène au cluster | `"auto"`, `"enp0s31f6"` |
| `MONITOR_DISKS` | `04` | Points de montage dont l'occupation est affichée | `"/"`, `"/ /mnt/nas_ia"` |
| `MONITOR_LOG_DIR` | `04` master | Dossier d'un journal continu des performances (un CSV par jour, une ligne par nœud et par mesure) ; vide = désactivé | `"/var/log/cluster-ia"` |
| `MONITOR_AUTH` | `04` master | Mot de passe du tableau de bord (HTTP Basic), `utilisateur:motdepasse` ; vide = ouvert | `"admin:xxxx"` |
| `LOG_INTERVAL` | master + worker | Secondes entre deux messages d'état des connexions (les changements s'affichent tout de suite) | `60` |
| `PROBE_MS` | worker | Connexion plus courte que cela et sans données = « sonde », regroupée dans les logs | `1000` |
| `MODELS_P1`, `MODELS_P2` | `consolidate_models.sh` | Dossiers cibles des 2 partitions : disque local et NAS monté | `"/srv/ai-models"`, `"/mnt/nas_ia/models"` |
| `CONSOLIDATE_CATEGORIES` | `consolidate_models.sh` | Catégories à regrouper : `ollama`, `gguf`, `hf` (cache Hugging Face), `weights` (safetensors) | `"ollama gguf hf weights"` |
| `CONSOLIDATE_ROOTS` | `consolidate_models.sh` | Dossiers parcourus pour trouver les modèles | `"/home /root /srv /opt /usr/share/ollama"` |
| `CONSOLIDATE_MIN_MB` | `consolidate_models.sh` | Taille minimale (Mo) d'un fichier GGUF / safetensors pris en compte | `100` |
| `CONSOLIDATE_PIN` | `consolidate_models.sh` | Impose une partition à une catégorie ; vide = automatique | `""`, `"gguf=2 ollama=1"` |

Précisions :

- **`BIND_IP`** : le serveur RPC n'a aucune authentification. `auto` écoute sur l'IP locale qui sert à joindre `MASTER_IP` (déduite avec `ip route get`) ; `0.0.0.0` l'expose sur toutes les interfaces (la valeur de repli si `auto` échoue, avec un avertissement) ; `127.0.0.1` rend le worker injoignable depuis le master.
- **`API_KEY`** : les valeurs `CHANGE_ME` bloquent le démarrage. La clé circule en clair (HTTP) : à réserver à un réseau privé de confiance. Sur les workers, elle n'est pas utilisée. Protéger le fichier : `chmod 600 config.env`.
- **`CTX_SIZE`** : ordre de grandeur pour un 72B à 80 couches et 8 têtes KV, cache en f16 : environ 0,3 Mo par token, soit ~2,5 Go à 8192 et ~10 Go à 32768 (estimation ; varie selon le modèle). Ne peut pas dépasser ce que le modèle supporte.
- **`N_GPU_LAYERS`** : ne baisser que si le modèle ne tient pas dans la mémoire GPU totale ; les couches en RAM ralentissent fortement. Avant cela, ajouter un worker ou réduire `CTX_SIZE`.
- **`TENSOR_SPLIT`** : le nombre de valeurs doit correspondre au nombre de périphériques (GPU locaux, puis ceux des workers). L'ordre exact apparaît dans les logs de démarrage de `llama-server` : lancer d'abord sans `TENSOR_SPLIT` et lire ces logs.
- **Plusieurs workers** : lister toutes les IP dans `WORKER_IPS` sur le master ; chaque worker exécute 00, 01 puis 02. Par défaut, la charge est répartie selon la mémoire de chaque périphérique.

## Un seul `config.env` pour toutes les machines

Le fichier est **identique** sur le master et les workers : on l'édite une fois, puis on copie le dossier. Le rôle d'une machine est celui du script qu'on y lance (`02` = worker, `03` = master), et chaque script ne vérifie que les variables dont il a besoin (`MODEL_PATH` et `API_KEY` ne concernent que le master).

- Ce qui différait d'une machine à l'autre est automatique : `BIND_IP="auto"` prend l'IP de chaque worker.
- Garde-fous contre une erreur de machine : `02` refuse de démarrer sur la machine dont l'IP est `MASTER_IP` (`FORCE_ROLE=1` pour passer outre) et avertit si aucune de ses IP n'est dans `WORKER_IPS` ; `03` avertit s'il ne tourne pas sur `MASTER_IP`.
- Réglage propre à une machine (autre `BIND_IP`, `RPC_CACHE=1` sur un seul worker, `OLLAMA_MODELS`…) : bloc `case "$(hostname -s)"` en bas de `config.env`, exemple fourni en commentaire. Le fichier reste unique.
- Le fichier contient `API_KEY` : les workers la reçoivent aussi sans l'utiliser. À réserver à un réseau privé de confiance, avec `chmod 600 config.env` sur chaque machine.
- Après chaque modification, recopier le dossier (par exemple avec ton `scp … *.{sh,md,env,conf}`) sur toutes les machines, `config.env` compris.

## Plusieurs modèles, chacun avec sa configuration (mode routeur)

Avec `MODELS_PRESET`, `03_start_master.sh` lance `llama-server` en **mode routeur** : un seul serveur et une seule API, mais plusieurs *profils*. Chaque profil a son modèle, son contexte, ses couches GPU, son `mmproj`, ses paramètres de génération. Un profil est chargé **à la demande**, selon le champ `model` de la requête, et le plus ancien est déchargé quand `MODELS_MAX` est atteint.

```bash
cp models.ini.template models.ini         # puis adapter les profils
# config.env :
MODELS_PRESET="models.ini"
MODELS_MAX=1                              # un modèle à la fois (VRAM du cluster)
./03_start_master.sh
```

Exemple de `models.ini` :

```ini
version = 1
[*]
flash-attn = on
[code]
model = ollama:qwen3-coder:30b
ctx-size = 65536
load-on-startup = true
[vision]
model = ollama:gemma3:27b           # projecteur vision (mmproj) ajouté automatiquement
ctx-size = 8192
[creatif]
model = /home/IA-Cluster_user/models/autre.gguf
mmproj = none
temp = 0.9
```

```bash
curl http://<MASTER_IP>:8088/v1/chat/completions -H "Authorization: Bearer <API_KEY>" -H "Content-Type: application/json" \
  -d '{"model":"vision","messages":[{"role":"user","content":"Bonjour"}]}'     # charge le profil "vision" s'il ne l'est pas
```

- **Clés d'un profil** : les options de `llama-server` sans les tirets de tête (`ctx-size`, `n-gpu-layers`, `tensor-split`, `mmproj`, `temp`, `top-k`…, voir `llama-server --help`), une par ligne, sans commentaire en fin de ligne. `load-on-startup = true` charge le profil au démarrage ; `stop-timeout = N` règle le délai de déchargement.
- **Priorité** : section du profil > section `[*]` > valeurs par défaut de `config.env` (`CTX_SIZE`, `N_GPU_LAYERS`, `TENSOR_SPLIT`, ajoutées à `[*]` si le fichier ne les définit pas).
- **Modèles Ollama** : `model = ollama:nom` et `mmproj = ollama:nom` sont convertis en chemins de fichiers à chaque démarrage, comme `MODEL_PATH="ollama:..."`. Un modèle Ollama sans clé `mmproj` reçoit son projecteur vision s'il en a un ; `mmproj = none` l'en empêche. `03` vérifie que tous les fichiers existent avant de démarrer et affiche les profils.
- **Réglages communs** (workers RPC, adresse, port, `API_KEY`, `--metrics`) viennent de `config.env` et ne se mettent pas dans les profils. `MODEL_PATH`, `MMPROJ_PATH` et `MMPROJ_OFFLOAD` sont ignorés en mode routeur.
- **VRAM** : chaque modèle chargé occupe de la mémoire sur les GPU du master et des workers. Avec `MODELS_MAX=1`, changer de profil décharge l'ancien puis recharge le nouveau (poids renvoyés aux workers par le réseau : activer `RPC_CACHE=1` sur les workers accélère les rechargements). Plusieurs modèles simultanés : seulement si la VRAM totale le permet.
- **Version de llama.cpp** : le mode routeur est récent ; `03` refuse de démarrer si `llama-server --help` ne connaît pas `--models-preset` (lancer `./01_build_llama_cpp.sh` partout).
- **Monitoring** : le tableau de bord détecte le routeur, liste les profils et leur état (chargé, déchargé, échec), puis affiche les mesures du ou des modèles chargés (tokens cumulés, contexte, paramètres réels). Il interroge les modèles avec `autoload=false` : une mesure ne charge jamais un modèle. Sans modèle chargé, il l'indique (alerte d'information).
- **Panneau « Modèles disponibles et options »** (tableau de bord, sous « Modèle en cours ») : liste les profils du routeur (fichier de profils effectivement chargé, avec contexte, couches GPU, `mmproj`, paramètres et état), les modèles **Ollama** installés (taille, famille, quantification, capacité vision, « en mémoire » avec la VRAM utilisée) et, en mode modèle unique, le modèle de `llama-server`. Dessous, une grille d'options : ✔ activé, ✖ désactivé, ◇ valeur par défaut (routeur, chargement auto, vision, flash attention, cache K/V, parallélisme, métriques, clé API, écoute de l'API, workers RPC…). Les données viennent de la vraie ligne de commande de `llama-server` et de l'API locale d'Ollama (`OLLAMA_HOST`, défaut `127.0.0.1:11434`) ; aucune clé n'est affichée. Elles figurent aussi dans l'export JSON (`catalog`, `options`).
- **Un autre jeu de profils** : combiner avec `--config` (un `config.env` par jeu, avec son propre `MODELS_PRESET`).

## Utiliser un autre fichier de configuration

Par défaut, tous les scripts lisent `config.env` à côté d'eux. Pour utiliser un fichier personnalisé (autre cluster, essai avec un autre modèle, config par machine), le copier sous un autre nom puis le désigner :

```bash
cp config.env.template ~/cluster-test.env && chmod 600 ~/cluster-test.env     # ou : cp config.env ~/cluster-test.env
./03_start_master.sh --config ~/cluster-test.env
./04_monitor.sh --config ~/cluster-test.env agent
CONFIG_FILE=~/cluster-test.env ./02_start_worker.sh                          # équivalent, par variable d'environnement
```

- **Priorité** : `--config FICHIER` (ou `--config=FICHIER`) > variable `CONFIG_FILE` > `config.env` du dossier des scripts. L'option peut être placée n'importe où dans la ligne de commande.
- **Tous les scripts** qui lisent la configuration l'acceptent : `00` à `04`, `model_upload_ollama.sh`, `ollama_set_models_dir.sh`, `ollama_merge_stores.sh`, `consolidate_models.sh` (le relancement sous `sudo` conserve le fichier choisi).
- Le fichier peut être n'importe où (chemin relatif ou absolu) ; les scripts, `monitor.py` et `llama.cpp/` restent ceux du dossier du paquet. Le fichier utilisé est affiché au démarrage de `02`, `03` et `04`.
- Un fichier introuvable arrête le script avec un message clair. Un fichier lisible par d'autres utilisateurs déclenche un avertissement (il contient `API_KEY` : `chmod 600`).
- Les valeurs `CHANGE_ME` bloquent toujours le démarrage, et le message nomme le fichier fautif.
- Pour repartir d'un fichier plus ancien, y reprendre ses valeurs dans `config.env.template` : les anciennes copies de `config.env` fonctionnent aussi, mais leur ligne `SCRIPT_DIR=` (remplacée par une version qui respecte le dossier des scripts) ne doit pas servir à placer `llama.cpp/` ailleurs : utiliser `LLAMA_DIR`.
- Le même fichier doit être utilisé sur le master et les workers (mêmes `MASTER_IP`, `WORKER_IPS`, `WORKER_PORT`, `API_KEY`).

## Utiliser un modèle téléchargé par Ollama

Les modèles récupérés par `model_upload_ollama.sh` (ou `ollama pull`) sont des fichiers GGUF stockés dans le dossier d'Ollama sous un nom de hash. Plus besoin de lien symbolique : dans `config.env` du **master**, mettre `ollama:` suivi du nom tel qu'affiché par `ollama list` :

```bash
MODEL_PATH="ollama:qwen3.5:35b-a3b-q8_0"
MODEL_PATH="ollama:hf.co/mradermacher/Tower-Plus-9B-GGUF"     # tag :latest par défaut
```

À chaque démarrage, `03_start_master.sh` lit le manifeste du modèle, retrouve le fichier GGUF, vérifie sa taille (modèle incomplet → message et arrêt) et affiche `📦 ollama:… -> /chemin/du/blob (N Go)`. Le serveur Ollama n'a pas besoin de tourner. Points à connaître :

- Le modèle doit être téléchargé **sur le master** (les workers reçoivent les poids via RPC et n'ont pas besoin du fichier).
- Dossier d'Ollama différent des défauts : définir `OLLAMA_MODELS` dans `config.env`.
- Libérer la VRAM : Ollama garde un modèle en mémoire GPU quelques minutes après usage ; `03` avertit s'il en détecte un, et `./llm_services.sh --stop` l'arrête.
- Le projecteur d'un modèle vision (couche `projector` du manifeste) est retrouvé automatiquement et passé à `llama-server` par `--mmproj` (voir `MMPROJ_PATH`). Les adaptateurs ne sont pas transmis.
- Tous les modèles d'Ollama ne sont pas lisibles par llama.cpp (Ollama a son propre moteur pour certaines architectures récentes). En cas d'erreur « unknown model architecture », utiliser un GGUF classique.

## Modèles vision : paramètre `mmproj`

Un modèle multimodal (qui accepte des images) a besoin d'un **projecteur** (`mmproj`) en plus du GGUF principal. `03_start_master.sh` le passe à `llama-server` par `--mmproj`, selon `MMPROJ_PATH` dans `config.env` :

| `MMPROJ_PATH` | Effet |
|---|---|
| `""` (défaut) | automatique : projecteur du modèle Ollama s'il en a un, sinon le seul `mmproj*.gguf` placé à côté du GGUF ; s'il y en a plusieurs, aucun n'est utilisé et `03` liste les candidats |
| `"/chemin/mmproj-F16.gguf"` | fichier explicite (erreur s'il n'existe pas) |
| `"ollama:<nom>"` | projecteur d'un autre modèle Ollama |
| `"none"` | vision désactivée, même si un projecteur existe |

`MMPROJ_OFFLOAD="no"` garde le projecteur sur le CPU du master (ajoute `--no-mmproj-offload`) pour économiser de la VRAM. Le projecteur tourne sur le master ; seuls les poids du modèle texte sont répartis sur les workers. Il doit correspondre au modèle (même famille). Le choix retenu est affiché au démarrage (`🖼️ mmproj : …`) et dans le panneau « Modèle en cours » du monitoring.

## Changer le dossier des modèles d'Ollama (autre disque)

1. Renseigner `OLLAMA_MODELS` dans `config.env` (chemin absolu), par exemple `OLLAMA_MODELS="${OLLAMA_MODELS:-/data/ollama/models}"`.
2. Appliquer ce dossier au **service systemd** (c'est lui qui écrit les modèles) :
   ```bash
   ./ollama_set_models_dir.sh --migrate     # copie les modèles du dossier du SERVICE ; sans l'option, dossier vide
   ./ollama_set_models_dir.sh --from /home/ayman/.ollama/models    # modèles ailleurs (ex. téléchargés par un utilisateur)
   ```
   Le script arrête le service, crée le dossier (propriétaire `ollama`), copie les modèles si demandé, écrit l'override `/etc/systemd/system/ollama.service.d/zz-models-dir.conf`, redémarre le service et vérifie. Si la copie échoue ou est interrompue (Ctrl+C), la configuration reste inchangée et le service est relancé.
   Avant de copier, le script vérifie que la destination a assez de place (taille de la source + 5 %) et signale un `ollama serve` lancé par un utilisateur, qui pourrait écrire dans la source pendant la copie.
   **Suppression de l'ancien dossier (avec `--migrate`)** : une fois la migration vérifiée (chaque fichier de l'ancien dossier existe dans le nouveau, à la même taille ; les fichiers `*-partial` sont ignorés), le script propose de supprimer l'ancien dossier. Il faut taper `SUPPRIMER` ; toute autre réponse, une entrée non interactive ou `--yes` conserve l'ancien dossier (`--yes` ne valide jamais la suppression). Garde-fous : suppression refusée si la copie est incomplète, si le dossier est protégé (`/`, `/usr`, `/home`, ...), s'il n'a pas de `manifests/` et `blobs/`, ou s'il contient le nouveau dossier (ou inversement). Pense à vérifier tes modèles (`ollama run …`) avant de confirmer : la suppression est définitive.
3. Vérifier : `./model_upload_ollama.sh -n` affiche le dossier utilisé et le statut de chaque modèle.

**Où sont mes modèles ?** Si `--migrate` répond « rien à copier », les modèles ne sont pas dans le dossier du service : un `ollama serve` lancé par un utilisateur les stocke dans `~/.ollama/models` de cet utilisateur. Les repérer avec `sudo find /home /root /usr/share -type d -name blobs`, puis utiliser `--from`.

Sans service systemd (serveur lancé à la main), `OLLAMA_MODELS` de `config.env` suffit : `model_upload_ollama.sh` l'exporte avant de lancer `ollama serve`. Si `config.env` et le service divergent, `model_upload_ollama.sh` avertit et utilise le dossier réel du service. Les dossiers parents doivent être traversables par l'utilisateur `ollama`.

## Fusionner les magasins Ollama dans un seul dossier

Ollama garde ses modèles dans un magasin par utilisateur (`~/.ollama/models`). `find_llms.sh` en montre souvent plusieurs ; `sudo ./ollama_merge_stores.sh` les fusionne dans `OLLAMA_MODELS` (par défaut `/home/IA-Cluster_user/.ollama/models`, voir `config.env`).

```bash
./llm_services.sh --stop                    # Ollama ne doit pas tourner
sudo ./ollama_merge_stores.sh plan          # simulation : sources trouvées, fichiers à déplacer, doublons, conflits
sudo ./ollama_merge_stores.sh apply
```

- **Même partition** (cas de deux dossiers `/home/...`) : chaque fichier est simplement renommé, sans copie et sans place supplémentaire. **Autre partition** : copie, vérification des tailles, puis suppression de la source après accord.
- **Suppression** : seuls les fichiers déjà présents à l'identique dans la destination (doublons, copies vérifiées) sont proposés à la suppression ; il faut taper `SUPPRIMER` (jamais avec `--yes`, jamais sans terminal).
- **Conflits** : même chemin avec un contenu différent (par exemple un même nom de modèle pointant vers deux versions) : rien n'est écrasé. Les téléchargements partiels (`*-partial`) : on garde le plus avancé.
- **Sources** : tous les magasins trouvés dans `CONSOLIDATE_ROOTS` (un dossier avec `manifests/` **et** `blobs/` ; les caches Hugging Face, qui n'ont que `blobs/`, sont ignorés), ou `--from DIR` (répétable). Une source entièrement vidée est remplacée par un lien symbolique vers la destination (`--no-symlink` pour l'éviter).
- **Propriétaire** : les fichiers fusionnés appartiennent à l'utilisateur de la destination (`--owner USER[:GROUPE]` pour changer). L'utilisateur qui lance Ollama doit pouvoir écrire dans le dossier ; les anciens propriétaires n'ont plus qu'un accès en lecture. Si c'est le service systemd `ollama` qui l'utilise : `--owner ollama:ollama`, `chmod o+x` sur les dossiers parents, puis `./ollama_set_models_dir.sh`.
- Seuls les modèles au format Ollama sont concernés. Les GGUF, caches Hugging Face et poids safetensors (vLLM) ne sont pas lisibles par Ollama : voir la section suivante.

## Regrouper tous les modèles sur 2 partitions

`sudo ./consolidate_models.sh scan | plan | apply` déplace les modèles dispersés vers `MODELS_P1` (disque local) et `MODELS_P2` (NAS monté), en équilibrant l'espace libre restant. Variables : `MODELS_P1`, `MODELS_P2`, `CONSOLIDATE_CATEGORIES`, `CONSOLIDATE_ROOTS`, `CONSOLIDATE_MIN_MB`, `CONSOLIDATE_PIN` (voir `config.env`).

1. `./llm_services.sh --stop` (le script utilise la même détection et refuse de travailler si Ollama, vLLM, llama-server ou ggml-rpc-server tournent ; `--force` pour passer outre).
2. `sudo ./consolidate_models.sh scan` : inventaire (Ollama, GGUF, cache Hugging Face, poids safetensors). `plan` : simulation, rien n'est modifié.
3. `sudo ./consolidate_models.sh apply`.

Règles :
- **Déplacer** : même partition = renommage instantané ; autre partition = copie, vérification (mêmes fichiers et tailles), puis suppression de la source seulement si tu tapes `SUPPRIMER` (jamais avec `--yes`, jamais sans terminal). Un lien symbolique reste à l'ancien emplacement. Interrompu, on relance `apply` : les copies reprennent.
- **Équilibre** : chaque élément va sur la partition qui a le plus d'espace libre restant. Le magasin Ollama est indivisible (il va d'un seul bloc sur une partition).
- **NAS SMB/CIFS** : pas de propriétaires ni de liens symboliques, donc Ollama et le cache Hugging Face y sont exclus ; chargements plus lents (réseau). Un NAS de 600 Go ne peut pas tout contenir : ce qui ne tient pas reste en place et est signalé.
- **Machine hôte du NAS** : si une machine du cluster héberge le partage (ici `172.26.21.70`), lancer le regroupement depuis la machine qui monte `/mnt/nas_ia` (le master) ; sur une machine où ce dossier n'est pas monté, le script refuse de continuer.
- **Docker** : les dossiers montés dans un conteneur sont ignorés (un lien symbolique vers l'extérieur du montage n'y est pas suivi) ; `--include-docker` pour forcer.
- **Après Ollama** : mettre `OLLAMA_MODELS` sur le nouveau dossier dans `config.env`, puis `./ollama_set_models_dir.sh`.
- Le journal des opérations est dans `consolidate_models.log`. Options : `--only CAT`, `--no-symlink`, `-y`.

## Utiliser le cluster depuis d'autres postes

Une fois `03_start_master.sh` lancé, tout poste du réseau peut interroger le modèle :

- **Interface de chat** : ouvrir `http://<MASTER_IP>:<API_PORT>/` (ex. `http://172.26.22.147:8088/`) et saisir la clé API dans les paramètres de la page.
- **API compatible OpenAI** : `http://<MASTER_IP>:<API_PORT>/v1`, avec l'en-tête `Authorization: Bearer <API_KEY>`. Le nom du modèle peut être quelconque.
  ```bash
  curl http://172.26.22.147:8088/v1/chat/completions \
    -H "Authorization: Bearer <API_KEY>" -H "Content-Type: application/json" \
    -d '{"model":"cluster","messages":[{"role":"user","content":"Bonjour"}]}'
  ```
  Les outils qui savent parler à une API OpenAI (Open WebUI, Continue, scripts Python avec le paquet `openai` et `base_url`) fonctionnent avec ces deux paramètres.
- **Pare-feu** : `API_HOST` doit valoir `0.0.0.0` (ou l'IP du master) et `03` ouvre le port dans ufw pour `API_ALLOW_FROM` (par défaut le réseau local du master). Pour une autre plage : `API_ALLOW_FROM="172.26.0.0/16"`. Si ufw est inactif ou si `sudo` demande un mot de passe, la règle n'est pas ajoutée : `sudo ufw allow from 172.26.0.0/16 to any port 8088 proto tcp`.
- La clé circule en HTTP clair : réseau de confiance seulement. Pour un usage plus large, placer un proxy HTTPS devant le port.

## Tableau de bord de monitoring (`04_monitor.sh`)

Page web en temps réel sur le master : `http://<MASTER_IP>:8090/`. Rien à installer (Python 3 suffit), pas de service externe.

```bash
./04_monitor.sh      # sur chaque worker : agent de mesure (port 9101)
./04_monitor.sh      # sur le master     : serveur web (port 8090), à lancer dans un autre terminal que 03
```

Le rôle est détecté d'après l'IP de la machine (`master` ou `agent` pour le forcer). Lance les agents d'abord, puis le master ; un worker sans agent apparaît « hors ligne ».

**Indicateurs** (rafraîchis toutes les `MONITOR_INTERVAL` secondes, courbes sur 5 à 60 min) :

| Famille | Contenu |
|---|---|
| Tokens (cluster) | génération et lecture du prompt en tok/s (temps réel, y compris pendant une réponse en cours), totaux, requêtes en cours / en attente, slots, cache KV (si fourni par ta version), état du serveur, modèle, contexte |
| GPU (par GPU et par nœud) | charge, VRAM, bus mémoire, température, puissance / limite, horloges, ventilateur, état P, motifs de bridage (puissance, thermique), processus qui occupent la VRAM, énergie consommée (Wh) |
| Réseau (par nœud) | débit reçu / émis, paquets/s, utilisation du lien (si la vitesse est connue), retransmissions TCP, erreurs et pertes, totaux, connexions RPC et clients API |
| Système | CPU, charge, mémoire, swap, disques, processus `llama-server`, `ggml-rpc-server`, `ollama`, `vllm` (CPU, RAM, durée) |
| Alertes | nœud hors ligne, GPU ≥ 83 °C (≥ 90 critique), bridage, VRAM > 95 %, lien saturé, retransmissions, mémoire ou disque pleins, `llama-server` arrêté ou sans métriques, `ggml-rpc-server` absent, worker non connecté |

**Logs de performances** : les boutons `⬇ CSV` et `⬇ JSON` de la page téléchargent l'historique gardé en mémoire (5 à 60 min ou tout). Le CSV a une ligne par nœud et par mesure (`time, epoch, node, ip, gpu_pct, vram_pct, vram_mb, power_w, temp_c, cpu_pct, mem_pct, load1, rx_Bps, tx_Bps`) et des lignes `cluster` avec `gen_tps` et `prompt_tps` ; le JSON ajoute en plus les caractéristiques des machines, du modèle et les paramètres de lancement. Même URL en ligne de commande : `curl -u user:pass -o perf.csv "http://<MASTER_IP>:8090/api/export?format=csv&minutes=30"` (`minutes=0` = tout). Pour garder l'historique au-delà de `MONITOR_HISTORY_MIN` et après un redémarrage, renseigne `MONITOR_LOG_DIR` : le serveur écrit alors un CSV par jour (`cluster-perf-AAAAMMJJ.csv`).

**Caractéristiques** : chaque nœud a un bloc repliable « Caractéristiques du poste et des GPU » (constructeur et modèle, BIOS, système, noyau, CPU, RAM, carte réseau ; par GPU : VRAM, pilote, CUDA, compute capability, VBIOS, bus et lien PCIe, limites de puissance, horloges max). Le panneau « Modèle en cours » lit l'en-tête du fichier GGUF sur le master (nom, architecture, quantification, couches, experts, vocabulaire, contexte d'entraînement…) et les paramètres réels de `llama-server` (contexte, `-ngl`, workers RPC, tensor-split…). La clé API est masquée. Les poids du modèle ne sont jamais lus.

À savoir :
- **Les tokens sont comptés par `llama-server` sur le master** : les workers n'ont pas de compteur propre. Chaque worker montre sa charge GPU et réseau, le débit de tokens est celui du cluster.
- Les tokens/s exigent `--metrics` : `03_start_master.sh` l'ajoute désormais ; **relance-le une fois** pour en profiter (sans cela, le tableau de bord le signale).
- Les agents sont protégés par `API_KEY` (même clé que l'API) ; le port `MONITOR_AGENT_PORT` n'est ouvert dans ufw qu'au master. Le port du tableau de bord (`MONITOR_PORT`) est ouvert par `04` si ufw est actif ; ajoute `MONITOR_AUTH` si le réseau n'est pas de confiance (HTTP, en clair).
- L'historique est en mémoire : un redémarrage de `04` sur le master l'efface. Pas d'unité systemd fournie (lancer dans `tmux`/`screen`).
- Sans `nvidia-smi` sur une machine, ses indicateurs GPU restent vides ; le reste fonctionne.

## Lire les logs de connexion

`02_start_worker.sh` et `03_start_master.sh` horodatent chaque ligne et suivent les connexions en direct (via `ss`) :

| Symbole | Où | Signification |
|---|---|---|
| `🔗 Master connecté : ip:port` | worker | le master a ouvert une session RPC |
| `⚠️ Connexion depuis une IP inattendue` | worker | une connexion vient d'une IP différente de `MASTER_IP` |
| `⛔ Connexion fermée` / `🔌 Session client terminée (durée N s)` | worker | fin d'une session |
| `ℹ️ N sonde(s) de connexion` | worker | connexions ouvertes puis fermées sans données (test de port, vérification de `03`, scan réseau) ; remplacent les lignes `Accepted client connection / recv returned 0 / Client connection closed` |
| `✅ N connexion(s) active(s)` / `⏳ En attente du master` | worker | état périodique (`LOG_INTERVAL`) |
| `✅ Worker ip:port joignable (… ms)` | master | test avant démarrage, avec temps de connexion TCP |
| `🔗 Connecté au worker` / `⛔ Connexion perdue avec le worker` | master | état de la liaison llama-server → worker |
| `✅ N/M worker(s) connecté(s)` / `⚠️ …` / `⏳ …` | master | état périodique |
| `🔗`, `✅`, `❌` devant une ligne de llama-server | master | ligne contenant « rpc », « listening on » ou « error/failed » |

Notes : `ggml-rpc-server` ne journalise pas l'IP source des sondes ; pour la connaître : `sudo tcpdump -ni any 'tcp port 50052 and tcp[tcpflags] & tcp-syn != 0'`. Le suivi des connexions nécessite la commande `ss` (paquet `iproute2`, présent par défaut sur Ubuntu).

## Utilitaires

- `llm_services.sh [-s|-d] [-f] [-y] [-o ollama|vllm|llama]` : liste services systemd, conteneurs Docker, processus, ports (11434, 8000, 8080, 50052) et VRAM pour Ollama, vLLM et llama.cpp (`llama-server`, `ggml-rpc-server`). `--stop` arrête tout cela ; `-o` limite à une famille. Sans option : lecture seule (code de sortie 1 si quelque chose tourne).
- `ollama_set_models_dir.sh [--migrate] [--from DIR] [-y]` : applique `OLLAMA_MODELS` au service systemd (voir « Changer le dossier des modèles d'Ollama »).
- `consolidate_models.sh [scan|plan|apply]` : regroupe les modèles sur 2 partitions (voir « Regrouper tous les modèles sur 2 partitions »).
- `find_llms.sh` (avec `sudo`) : inventaire en lecture seule des fichiers de modèles, dépôts Ollama et caches Hugging Face (`/home`, `/root`, `/usr/share`, `/opt`, `/var/lib`). Plus large que `consolidate_models.sh scan` : sert à vérifier ce qui reste hors du périmètre.
- `model_upload_ollama.sh [-c catégorie] [-n] [-u] [--no-verify] [-f fichier]` : télécharge les modèles de `models.conf` **absents ou incomplets** (catégories : general, code, reasoning, fim, vision, math, cad, ovh, translation). Un téléchargement interrompu est repris là où il s'était arrêté ; un modèle listé par `ollama list` mais dont un fichier manque ou est tronqué (taille différente du manifeste) est réparé ; les modèles complets sont ignorés. `-n` = dry-run (affiche absent / incomplet / complet), `-u` = re-puller aussi les modèles complets, `--no-verify` = pas de contrôle d'intégrité, `-l` = liste des catégories. Si le serveur est arrêté (par exemple après `llm_services.sh --stop`), le script le redémarre via `sudo systemctl start ollama` (sinon `ollama serve` avec ton utilisateur, dont les modèles sont dans `~/.ollama/models`, avec un avertissement). Le dossier des modèles est déduit du serveur réellement lancé (`OLLAMA_MODELS`, unité systemd, ou propriétaire du processus `ollama serve`) : si Ollama tourne dans Docker, pointer `OLLAMA_MODELS` vers le dossier monté. `START_WAIT` (défaut 60 s) = attente du serveur Ollama après démarrage ; en cas d'échec, le script affiche l'état du service et le journal. Indépendant du cluster RPC. Prévoir beaucoup d'espace disque (la liste complète dépasse 400 Go).

## Sécurité

- `ggml-rpc-server` n'a **aucune authentification** : ne jamais l'exposer hors d'un réseau privé de confiance. `02_start_worker.sh` n'autorise que `MASTER_IP` dans ufw (et avertit si ufw est inactif).
- Le tableau de bord (`MONITOR_PORT`) est en HTTP : `MONITOR_AUTH` n'apporte qu'une protection basique. Les agents des workers n'acceptent que les requêtes portant `API_KEY`.
- `llama-server` exige `API_KEY`. Mettre `API_HOST="127.0.0.1"` pour ne l'ouvrir qu'en local.

## Dépannage

- **`rpc-server` introuvable** : il s'appelle `ggml-rpc-server` depuis les versions récentes ; les scripts gèrent les deux noms.
- **`Does not match the generator used previously`** : un ancien dossier `build/` a été créé avec un autre générateur ; `01` le nettoie automatiquement.
- **`nvcc introuvable`** : installer le CUDA Toolkit (le pilote seul ne suffit pas) ou utiliser `WITH_CUDA=0`.
- **`model requires ollama version vX or newer`** : Ollama est trop ancien pour ce modèle. `model_upload_ollama.sh` ne retente pas et affiche la version requise ; lancer `./00_install_deps.sh` ou `./01_build_llama_cpp.sh` (mise à jour d'Ollama selon `OLLAMA_UPDATE`), ou directement `curl -fsSL https://ollama.com/install.sh | sh`, puis relancer.
- **Worker injoignable depuis le master** : vérifier que `02` tourne, que `WORKER_IPS` est correct et que `MASTER_IP` (config des workers) est bien l'IP du master.
- **Lent / débordement mémoire** : la somme des VRAM (master + workers) doit dépasser la taille du modèle plus le cache KV ; régler `TENSOR_SPLIT` si les GPU sont déséquilibrés.
