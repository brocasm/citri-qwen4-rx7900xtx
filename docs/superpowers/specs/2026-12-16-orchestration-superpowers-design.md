# Design : skill d'orchestration superpowers avec sous-délégation par modèle

## Intent

Créer un workflow d'orchestration qui parcourt le cycle superpowers (brainstorming →
design doc → builder check → writing-plans → exécution → revue de code) en déléguant chaque
phase à un **agent OpenCode global dédié** avec un modèle épinglé, et un **skill OpenViking**
partagé qui décrit ce workflow. Objectif : exploitation de la concurrence de modèles
(plan/réviews sur `combo-reasoning`/`combo-review`, exécution sur `combo-coding-local`).

## Why

Le workflow superpowers actuel (ce qu'on vient de vivre sur citron /metrics) est mono-modèle :
tout se fait sur le modèle de la session. L'utilisateur a des modèles OmniRoute dédiés par rôle
(`combo-reasoning` pour planifier, `combo-review` pour critiquer, `combo-coding-local` pour coder)
et veut que l'orchestration exploite ça automatiquement, avec des gates humains réduits au
strict nécessaire (que sur bloquant, ou sur doute produit).

## Goals

- 3 agents OpenCode **globals** (`~/.config/opencode/agents/`), `mode: subagent`, modèle épinglé :
  - `citron-planner` → `omniroute/combo-reasoning` : rédige le plan d'implémentation (contrat
    writing-plans : tâches bite-sized, TDD, commits fréquents).
  - `citron-reviewer` → `omniroute/combo-review` : revue du plan **et** du code complet.
  - `citron-builder` → `omniroute/combo-coding-local` : exécution du plan.
- 1 skill OpenViking partagé (`viking://agent/skills/`, ex. `orchestrated-superpowers`) décrivant
  le workflow complet : phases, mappings d'agents, règles de gate, tri des rapports.
- Règle de gate : les rapports (plan, revue) sont triés **bloquant / non-bloquant** ; gate humain
  **seulement** s'il y a un point bloquant ; sinon phase suivante. Après correction d'un point
  bloquant : re-review (même agent), puis gate seulement si re-bloquant.
- L'orchestrateur tranche seul les points **techniques/mécaniques** (format, nommage, choix
  d'implémentation non-ambigus) ; tranche le **produit** selon la mémoire et Context7 ; **gate
  humain en cas de doute** sur le produit (ce qu'on construit/exclut, intent).

## Non-goals

- Pas de nouvelle mécanique de parallélisation : réutiliser `subagent` (tool OpenCode) et les
  règles existantes `model-aware-delegation` / `ORCHESTRATION_RULES_EN` comme référence (ne pas
  dupliquer — `model-aware-delegation` est GSD-scoped, on s'y réfère sans l'invoquer comme
  source de vérité).
- Pas de modification des skills superpowers eux-mêmes (ils restent intacts ; le skill
  d'orchestration les **orquestre**, en s'appuyant sur leurs contrats : builder check,
  writing-plans, subagent-driven-development, requesting-code-review).
- Pas de gate humain automatique sur les phases non-bloquantes.
- Pas de gestion de concurrence multi-tâches (une phase à la fois, séquentiel — conforme à
  ORCHESTRATION_RULES_EN pour un modèle mono-slot ; combo-* reste mono-inférence).

## Contraintes

- Agents globaux : `~/.config/opencode/agents/<name>.md`, frontmatter `description` +
  `mode: subagent` + `model: omniroute/<id>` + prompt. Doc : opencode.ai/docs/agents.
- IDs de modèles (config `~/.config/opencode/opencode.jsonc`, provider `omniroute`) :
  `omniroute/combo-reasoning`, `omniroute/combo-review`, `omniroute/combo-coding-local`.
- Le tool `subagent` d'OpenCode accepte `agent:` (nom de l'agent) et passe le modèle résolu ;
  les agents définis par fichier sont prioritaires sur les agents built-in.
- Le skill doit être partagé : `openviking_add_skill` avec `target_uri: viking://agent/skills/`
  (comme les skills existants : model-aware-delegation, gsd-*, better-*).
- Le workflow s'applique à **tous** les projets, pas seulement citron : les agents sont nommés
  par rôle générique (`citron-planner` → nom plus neutre ? voir ci-dessous).

## Approches

### A. Nommage des agents : `citron-*` (écarté) vs générique (retenu)

Le workflow est générique (tous projets). Nommer les agents `citron-planner` etc. lie le nom au
projet courant. **Retenu : noms génériques par rôle** — `plan-writer`, `code-reviewer`,
`plan-implementer` (ou préfixe `orch-` : `orch-plan`, `orch-review`, `orch-build`). L'utilisateur
peut les renommer. Choix proposé dans le doc : `orch-plan`, `orch-review`, `orch-build`.
**Trade-off** : noms courts et lisibles dans les rapports de subagents ; pas de lien projet.

### B. Skill orchestrateur : workflow inline vs référence aux skills superpowers (retenu : référence)

Le skill décrit le workflow **en référence aux contrats superpowers existants** (builder check
prompt, writing-plans, subagent-driven-development, requesting-code-review) plutôt que de les
réécrire. **Retenu** : une seule source de vérité par contrat ; le skill ajoute la couche
« quel agent/modèle pour quelle phase » + « tri bloquant/non-bloquant + gates ».

### C. Granularité des gates (retenu : rapport trié, gate conditionnel)

Chaque phase produit un **rapport structuré** (conformité + qualité, classé bloquant/non-bloquant).
L'orchestrateur lit, tranche les non-bloquants, et ne remonte à l'humain que sur bloquant ou
doute produit. **Retenu** — c'est exactement ce que l'utilisateur a demandé.

## Design

### Agents (fichiers `~/.config/opencode/agents/*.md`)

Chaque agent : frontmatter minimal, prompt qui **importe le contrat de phase** (lit le skill
superpowers correspondant) et rend un rapport structuré `{status: ok|blocking, findings: [...]}`.

- **`orch-plan.md`** — `model: omniroute/combo-reasoning`. Prompt : appliquer le skill
  `writing-plans` au design doc fourni ; produire le plan (bite-sized tasks, TDD, commits) ;
  terminer par un rapport `{status, blocking: [...]}` (points qui empêche l'exécution).
- **`orch-review.md`** — `model: omniroute/combo-review`. Prompt : revue (plan OU code complet,
  selon la phase demandée) ; rapporter `{status, blocking: [...]}` classé par sévérité.
- **`orch-build.md`** — `model: omniroute/combo-coding-local`. Prompt : exécuter les tâches du
  plan une par une (subagent-driven-development : conformité + review par tâche) ; rapporter la
  progression.

### Skill `orchestrated-superpowers` (OpenViking, partagé)

Décrit le workflow en 6 phases :
1. **Brainstorming/design** — modèle courant + l'humain (inchangé).
2. **Builder check** — subagent frais (contrat existant) ; tri bloquant ; gate si bloquant.
3. **Plan** — déléguer à `orch-plan` (combo-reasoning) ; review du plan par `orch-review`
   (combo-review) ; tri ; gate si bloquant.
4. **Exécution** — déléguer à `orch-build` (combo-coding-local), tâches séquentielles ; rapport.
5. **Revue code complet** — `orch-review` ; tri ; gate si bloquant ; si correction → re-review.
6. **Finalisation** — validation humaine (gate), commit/merge.

Règles transverses : l'orchestrateur tranche technique seul, produit selon mémoire/Context7,
gate humain sur doute produit ; `model-aware-delegation`/`ORCHESTRATION_RULES_EN` référencés
comme règles de parallélisation (mono-slot → séquentiel).

## Décisions builder (tri du builder check)

### 1. Contrôleur d'exécution (question 1)

**L'orchestrateur est le contrôleur subagent-driven-development** (profondeur 1) : il dispatche
`orch-build` comme implémenteur **une tâche par dispatch** (prompt de type `implementer-prompt.md`)
et `orch-review` comme reviewer par tâche. Pas de nesting (évite le conflit docs sur
`experimental.subagent_depth`), pas de permission `subagent` à accorder aux agents, et la
séquentialité « une phase à la fois » est triviale. Le prompt de `orch-build` est donc un prompt
d'implémenteur mono-tâche, pas un contrôleur.

### 2. Triage des findings bloquants (question 2)

Les agents (`orch-plan`, `orch-review`) ne classent **bloquant que du niveau produit**
(périmètre, intent, ce qu'on construit/exclut). Un finding technique/mécanique est
non-bloquant par définition (corrigé pendant l'exécution). L'orchestrateur peut requalifier un
flag « bloquant » **uniquement avec justification écrite** dans son rapport de triage ; le gate
humain se déclenche si le point reste bloquant après triage. Le skill documente cette règle de
triage (précédence + justification requise) dans sa section gate.

### 3. Isolation de l'espace de travail (question 3)

Le skill **privilégie** l'isolation (worktree git, contrat `using-git-worktrees` / SDD) pour la
phase d'exécution, mais **accepte la poursuite sur une branche feature existante** quand la
session y est déjà (cas courant : branche `metrics` du repo citron). Phase 6 : terminer via
`finishing-a-development-branch` (merge/PR selon le projet). Pas de mandate rigide : le choix
worktree-vs-branche est une décision de workflow que l'orchestrateur prend, signalée dans son
rapport de phase.

## Left to the builder

- Nom exact des agents (`orch-plan`/`orch-review`/`orch-build` proposé) et du skill.
- Format exact du rapport (JSON vs markdown) et la liste des findings bloquants.
- Le prompt complet de chaque agent (import du contrat superpowers ou copie ciblée).
- Le texte du SKILL.md (frontmatter name/description + body).