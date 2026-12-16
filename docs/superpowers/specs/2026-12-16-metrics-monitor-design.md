# Design : routes /metrics et /monitor du serveur Citron

## Intent

Ajouter au serveur Citron (`lib/citron/server.rb`) deux endpoints inspirés du projet Strata
(`~/llm-lab/strata/terminal/serve/`), pour exposer les metrics du moteur d'inférence et servir une page
HTML de monitoring :

- **`GET /metrics`** : les métriques du serveur — JSON par défaut, texte Prometheus si
  `Accept: text/plain` (ou `application/openmetrics-text`) ou `?format=prometheus`.
- **`GET /monitor`** : une page HTML autonome (comme `monitor.html` de Strata) qui lit `/metrics`
  et affiche l'état du modèle, la vitesse moyenne de décodage et la liste des dernières requêtes
  avec leur détail (timings, tokens, raison de fin).

## Why

Le serveur Citron est déjà servi sur `0.0.0.0:8080` derrière un reverse proxy ; aujourd'hui les
seules traces du moteur sont les lignes `warn` dans le terminal. Strata montre sur sa page
Monitor : l'état (idle/reading/generating), la vitesse moyenne par token, et l'historique des
requêtes. On veut la même visibilité sur Citron, sans dépendance externe (pas de Prometheus à
installer, pas de npm — le serveur est du Ruby + WEBrick pur, l'UI est du dist Svelte).

## Goals

- `/metrics` JSON : état live, totaux depuis le démarrage, et les ~12 dernières requêtes terminées
  (format inspiré de `Server#metrics` de Strata, adapté aux données que Citron a réellement).
- `/metrics` Prometheus : texte `llamacpp:*` + `citron:*` (noms et format de Strata), servi sur
  `/metrics/prometheus` et sur `/metrics` avec l'en-tête Accept ou `?format=prometheus`.
- `/monitor` : page HTML mono-fichier (CSS inline, JS vanilla), style sombre/clair, qui poll
  `/metrics` toutes les 2 s et affiche : cartes (modèle/état, requêtes retenues, dernière
  wall-clock, vitesse moyenne de décodage) + liste des requêtes avec détail (prompt ms, decode ms,
  tokens prompt/cachés/générés, raison de fin).
- Historique limité : les 500 dernières requêtes terminées en mémoire (deque maxsize), comme Strata ;
  `/metrics` en JSON renvoie les 12 dernières par défaut, `?all_requests=true` les 500.

## Non-goals

- Pas de sampler hardware (GPU/CPU/RAM/disk) : Strata le fait (sysfs/rocm-smi) mais Citron est écrit
  en Ruby et le hardware n'est pas demandé — la page reste purement moteur. (Note : possible plus tard.)
- Pas d'API de contrôle (load/unload de Strata) : Citron charge le modèle au démarrage, pas de déchargement.
- Pas de rétention des corps de requêtes/réponses (Strata `api_monitor` avec 256 KiB/requête) :
  on ne garde que les métriques (timings, tokens, raison), jamais le texte des prompts/réponses.
  C'est un choix : pas de contenu utilisateur en mémoire, cohérent avec un serveur exposé sur le réseau.
- Pas de Prometheus server ni de Grafana : juste la sortie texte scrapeable.

## Contraintes

- Ruby 3.x stdlib uniquement (WEBrick déjà utilisé ; pas de gem).
- Les tests (`test/server_test.rb`) construisent le Server par `allocate` + `instance_variable_set`
  sans modèle réel : tout nouvel état doit être initialisé de façon défensive (nil-safe).
- Le serveur tourne avec DFlash2 (`--draft`) : les métriques doivent inclure les stats de décodage
  spéculatif quand disponibles.
- Pas de modification de l'UI Svelte (dist figé) : `/monitor` est servi par WEBrick en plus du
  DocumentRoot, comme `/metrics`.

## Approaches

### 1. State in-memory dans `Server` + routes montées dans `http` (retenu)

Un petit module `Citron::Metrics` (ou classe interne) accumule : `totals` (requêtes, prompt tokens,
cached tokens, output tokens, prompt_ms, decode_ms, drafts offered/accepted), `history` (deque des
12/500 dernières requêtes terminées), et un `live` dérivé de l'état du slot. `handle` gagne les
routes `/metrics`, `/metrics/prometheus` et `/monitor`. La page monitor est un fichier Ruby qui
renvoie le HTML (ou un fichier statique servi par WEBrick).

**Trade-off** : simple, fidèle à l'existant, pas de dépendance. Limité à un seul slot (Citron n'en a
qu'un : `@slot` mutex), donc `live` est trivial.

### 2. Sampler hardware + historique complet (écarté)

Comme Strata : thread d'échantillonnage 1 Hz, sysfs amdgpu, deque d'histoires. **Écarté** : demande
du Ruby natif/sysfs, hors périmètre demandé, et le serveur doit rester simple.

### 3. Réutiliser le `Timings` existant sans nouveau state (écarté)

`Timings.to_h` existe déjà par requête ; sans accumulation il n'y a ni totaux ni historique —
la page Monitor aurait besoin d'un state. Écarté car insuffisant.

## Design (option 1)

### State (dans `Server#initialize`)

- `@metrics_totals` : `{requests, prompt_tokens, cached_tokens, output_tokens, prompt_ms, decode_ms,
  drafts_offered, drafts_accepted}` — compté dans `completion` après chaque génération (y compris
  stream), plus `created` (déjà existant).
- `@metrics_history` : `Deque` (max 500) de records `{id, time, duration_s, finish, prompt_tokens,
  cached_tokens, output_tokens, prompt_ms, decode_ms, decode_tok_s, drafts_offered, drafts_accepted}`.
- `@metrics_live` : `{state: 'idle'|'reading'|'generating', busy, elapsed_s, prompt_tokens, generated,
  tok_s}` — mis à jour **pendant** la génération, pas seulement aux frontières (voir ci-dessous).
  Les lectures de `/metrics` se font **sans prendre `@slot`** : sinon l'endpoint serait bloqué
  pendant toute la génération. Un petit mutex propre aux metrics (`@metrics_lock`) protège les
  écritures ; les lectures copient l'état courant.

### Mise à jour live (décision builder, question 1)

`Timings` gagne un second callback `on_token` (distinct de `on_progress`, déjà occupé par le SSE
`prompt_progress` dans `stream_response`), appelé dans `record_token`. Le serveur le câble dans
`completion` pour incrémenter `generated`, recalculer `tok_s` et `elapsed_s` à chaque token.
L'état passe de `reading` (occupé, aucun token émis — prefill) à `generating` au premier token,
revient à `idle` après la génération. Cela rend les deux états de Strata observables sans
hook supplémentaire sur le prefill.

### Routes (dans `handle`, montées dans `http`)

- `GET /metrics` :
  - JSON : `{engine: {model, max_context, images}, live: {...}, requests: [...12], requests_kept,
    totals: {...}, time}`.
  - Prometheus (`Accept: text/plain` | `application/openmetrics-text` | `?format=prometheus`) : texte
    avec `llamacpp:prompt_tokens_total`, `llamacpp:prompt_tokens_cached_total`,
    `llamacpp:tokens_predicted_total`, `llamacpp:prompt_tokens_seconds`, `llamacpp:predicted_tokens_seconds`,
    `llamacpp:requests_processing`, `citron:requests_total`, `citron:drafts_offered_total`,
    `citron:drafts_accepted_total`, `citron:model_loaded` (gauges/compteurs).
- `GET /metrics/prometheus` : toujours le texte Prometheus.
- `GET /monitor` : HTML (Content-Type text/html), page autonome.

### Page monitor (`/monitor`)

HTML + CSS inline + JS vanilla (~150 lignes), comme `monitor.html`/`monitor.js` de Strata :
- Cartes : modèle+état (dot idle/occupé), requêtes retenues, dernière wall-clock, vitesse moyenne
  de décodage (pondérée par les tokens, `Σ predicted_n / Σ predicted_ms`).
- Liste des requêtes (id, heure, raison de fin, tokens prompt/cachés/générés, tok/s) avec détail
  au clic (timings).
- Poll `GET /metrics?all_requests=true` toutes les 2 s ; thème sombre/clair persisté.
- Le HTML est généré par une méthode Ruby `monitor_page` (pas de fichier statique, pour rester dans
  le système de fichiers existant et éviter un chemin cassé si l'UI n'est pas buildée).

### Enregistrement des requêtes (décision builder, questions 2 et 3)

L'enregistrement d'une requête dans l'historique et les totaux a lieu **à la fin de la
génération** (dans `completion`, après `run_completion`), pas à la livraison de la réponse : le
travail GPU a eu lieu même si le client se déconnecte. `finish` est la raison de fin connue ;
en cas d'exception pendant la génération (`StandardError` → 500), l'enregistrement se fait quand
même avec `error` (raison `error`) ; une requête stream coupée (`Errno::EPIPE`) est aussi
enregistrée. Les requêtes **rejetées avant la génération** (400, aucune génération lancée) ne sont
pas enregistrées — aucun travail GPU, aucun record. C'est le comportement de Strata (#3040).

### DFlash2

Les stats de décodage spéculatif (`rounds, proposed, accepted`) sont déjà renvoyées par
`DFlash2.decode` mais non propagées jusqu'à `Server`. **Choix retenu (call mineur)** : ne pas
modifier la signature de `Generation`/`DFlash2` dans cette itération — les totaux `drafts_offered/
accepted` restent `0` (ou `null`) tant que le serveur ne les reçoit pas ; le code est écrit pour
accepter ces champs quand ils seront propagés plus tard. (Si le builder veut les vraies stats, il
faudra un petit changement dans `prompt_cache.rb`/`generation.rb` — signalé dans la revue.)

## Left to the builder

- Détail exact du format Prometheus (HELP/TYPE strings).
- Nommage des champs JSON (garder proches de Strata : `engine`, `live`, `requests`, `totals`).
- Le `id` des requêtes (uuid court hex, comme Strata).
- Tests : nouveaux cas dans `test/server_test.rb` pour `/metrics` JSON, Prometheus et `/monitor`
  (la page HTML contient les éléments clés ; les totaux s'incrémentent après une requête).