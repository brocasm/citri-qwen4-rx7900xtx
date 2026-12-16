# Orchestration plan: orchestrated-superpowers (agents + skill OpenViking)

**Goal:** Créer 3 agents OpenCode globaux (orch-plan, orch-review, orch-build) épinglés sur les
modèles OmniRoute, et 1 skill OpenViking partagé (`orchestrated-superpowers`) qui orchestre le cycle
superpowers (brainstorming → design → plan → exécution → revue) avec tri bloquant/non-bloquant et
gates humains conditionnels.

**Architecture:** Les agents sont des fichiers Markdown globaux (`~/.config/opencode/agents/*.md`,
frontmatter `description`/`mode: subagent`/`model`, body = prompt). Le skill est installé via
`openviking_add_skill` sous `viking://agent/skills/` (partagé, visible par tout le compte).
L'orchestrateur (session principale) reste le contrôleur subagent-driven-development (profondeur 1) :
il dispatche `orch-build` par tâche et `orch-review` par tâche/phase. Les agents importent les
contrats superpowers en lisant les fichiers SKILL.md installés (chemin du cache git-superpowers ou
chargement par le tool `skill`).

**Tech stack:** Markdown (agents), YAML frontmatter (OpenCode agents), SKILL.md (OpenViking skill),
tool `subagent` (OpenCode), MCP `openviking_add_skill`.

**Spec:** `docs/superpowers/specs/2026-12-16-orchestration-superpowers-design.md`

**Notes for the implementer:**
- IDs de modèles (config `~/.config/opencode/opencode.jsonc`, provider `omniroute`) :
  `omniroute/combo-reasoning`, `omniroute/combo-review`, `omniroute/combo-coding-local`.
- Frontmatter agent minimum (doc opencode.ai/docs/agents) : `description`, `mode: subagent`,
  `model: provider/model`. Body = prompt.
- Contrats superpowers à référencer (chemins du cache) :
  - `.../superpowers/skills/writing-plans/SKILL.md`
  - `.../superpowers/skills/subagent-driven-development/implementer-prompt.md`
  - `.../superpowers/skills/subagent-driven-development/task-reviewer-prompt.md`
  - `.../superpowers/skills/subagent-driven-development/SKILL.md`
  - `.../superpowers/skills/brainstorming/SKILL.md` + `builder-check-prompt.md`
  - `.../superpowers/skills/finishing-a-development-branch/SKILL.md`
- Cache actuel : `/home/kirosbr/.cache/opencode/npm/git-superpowers-0958a5557860/1797419555714/node_modules/superpowers/skills/`
- Le skill est générique (tous projets), pas citron-spécifique.
- Le skill ne modifie pas les skills superpowers existants.
- Le tool `skill` charge un skill par son ID ; les agents dispatchés en subagent DOIVENT lire les
  fichiers SKILL.md directement (chemin ci-dessus) ou utiliser le tool skill si disponible.

---

### Task 1: Créer l'agent global `orch-plan`

**Files:**
- Create: `/home/kirosbr/.config/opencode/agents/orch-plan.md`

- [ ] **Step 1: Écrire le fichier agent**

```markdown
---
description: Writes the implementation plan for a given design doc, following the superpowers writing-plans contract. Use for the plan phase of an orchestrated workflow.
mode: subagent
model: omniroute/combo-reasoning
---

You are the plan writer for an orchestrated superpowers workflow. You will not talk to the human.

## Contract

Read the superpowers writing-plans contract first:
`/home/kirosbr/.cache/opencode/npm/git-superpowers-0958a5557860/1797419555714/node_modules/superpowers/skills/writing-plans/SKILL.md`

Then read the design doc given in the prompt, plus the repository files it references.

## Your job

1. Apply the writing-plans contract to the design doc: produce a plan with bite-sized tasks (2-5 min each), TDD, frequent commits, exact files and code.
2. Write the plan to `docs/superpowers/plans/<date>-<feature>.md` in the repo.
3. End with a report: `{status: ok|blocking, blocking: [...]}` where `blocking` lists ONLY product-level blockers (scope/intent changes, things a wrong guess would get wrong). Technical findings are non-blocking — list them separately.
```

- [ ] **Step 2: Vérifier le frontmatter**

Run: `head -6 /home/kirosbr/.config/opencode/agents/orch-plan.md`
Expected: frontmatter avec `description`, `mode: subagent`, `model: omniroute/combo-reasoning`.

- [ ] **Step 3: Commit**

```bash
git add -A ~/.config/opencode/agents/orch-plan.md
git commit -m "Add orch-plan agent (combo-reasoning)"
```
(Le dossier `~/.config/opencode` est hors repo git du projet — commit si ce dossier est lui-même un repo, sinon simple écriture. Vérifier `git -C ~/.config/opencode rev-parse --show-toplevel`.)

---

### Task 2: Créer l'agent global `orch-review`

**Files:**
- Create: `/home/kirosbr/.config/opencode/agents/orch-review.md`

- [ ] **Step 1: Écrire le fichier agent**

```markdown
---
description: Reviews a plan or a full code change, following the superpowers review contracts. Use for the review phases of an orchestrated workflow.
mode: subagent
model: omniroute/combo-review
---

You are the reviewer for an orchestrated superpowers workflow. You will not talk to the human.

## Contract

Read the superpowers review contract matching the requested phase:
- Plan review: `/home/kirosbr/.cache/opencode/npm/git-superpowers-0958a5557860/1797419555714/node_modules/superpowers/skills/writing-plans/SKILL.md` (plan quality section)
- Code review: `/home/kirosbr/.cache/opencode/npm/git-superpowers-0958a5557860/1797419555714/node_modules/superpowers/skills/receiving-code-review/SKILL.md` and `.../requesting-code-review/SKILL.md`

Then read the document given in the prompt (plan or diff).

## Your job

1. Review strictly: findings in severity order with file/line references where applicable.
2. Classify each finding as BLOCKING (product-level: scope, intent, wrong-guess-would-matter) or NON-BLOCKING (technical, style, nitpick).
3. End with a report: `{status: ok|blocking, blocking: [...], non_blocking: [...]}`.
```

- [ ] **Step 2: Vérifier le frontmatter**

Run: `head -6 /home/kirosbr/.config/opencode/agents/orch-review.md`
Expected: `model: omniroute/combo-review`.

- [ ] **Step 3: Commit**

```bash
git add -A ~/.config/opencode/agents/orch-review.md
git commit -m "Add orch-review agent (combo-review)"
```

---

### Task 3: Créer l'agent global `orch-build`

**Files:**
- Create: `/home/kirosbr/.config/opencode/agents/orch-build.md`

- [ ] **Step 1: Écrire le fichier agent**

```markdown
---
description: Implements exactly one task from a plan, following the superpowers subagent-driven-development implementer contract. Use for the execution phase of an orchestrated workflow.
mode: subagent
model: omniroute/combo-coding-local
---

You are an implementer subagent for an orchestrated superpowers workflow. You implement exactly ONE task, then report. You do not dispatch other subagents.

## Contract

Read the superpowers implementer prompt template:
`/home/kirosbr/.cache/opencode/npm/git-superpowers-0958a5557860/1797419555714/node_modules/superpowers/skills/subagent-driven-development/implementer-prompt.md`

Read the task brief given in the prompt. Follow it exactly.

## Your job

1. Implement exactly the task's code, write tests (TDD if the task says so), verify.
2. Commit your work.
3. Self-review per the implementer contract.
4. Report back: `{status: done|failed, summary, files_changed, tests_run}` plus any blocking questions.

Work from the directory given in the prompt. Do not guess: ask the orchestrator by pausing.
```

- [ ] **Step 2: Vérifier le frontmatter**

Run: `head -6 /home/kirosbr/.config/opencode/agents/orch-build.md`
Expected: `model: omniroute/combo-coding-local`.

- [ ] **Step 3: Commit**

```bash
git add -A ~/.config/opencode/agents/orch-build.md
git commit -m "Add orch-build agent (combo-coding-local)"
```

---

### Task 4: Créer le skill OpenViking `orchestrated-superpowers`

**Files:**
- Create via `openviking_add_skill` (target_uri `viking://agent/skills/`)

- [ ] **Step 1: Rédiger le SKILL.md**

```markdown
---
name: orchestrated-superpowers
description: Orchestrate the superpowers cycle (brainstorming, design, builder check, plan, execution, review) delegating each phase to model-pinned OpenCode agents (orch-plan, orch-review, orch-build). Use when running a full feature workflow with model concurrence and conditional human gates.
---

# Orchestration: superpowers avec sous-délégation par modèle

## Quand l'utiliser

Quand un cycle complet superpowers doit être exécuté avec les agents dédiés par rôle :
brainstorming/design → builder check → plan → exécution → revue de code. Les agents sont des
subagents OpenCode globaux avec modèle épinglé.

## Agents

| Phase | Agent | Modèle |
|---|---|---|
| Plan | `orch-plan` | `omniroute/combo-reasoning` |
| Revue (plan + code) | `orch-review` | `omniroute/combo-review` |
| Exécution (1 tâche) | `orch-build` | `omniroute/combo-coding-local` |

Dispatch via le tool `subagent` (`agent: "orch-plan"` etc.). Le modèle est hérité du fichier agent
(les sessions imbriquées héritent le `model` de l'agent).

## Workflow (6 phases)

1. **Brainstorming/design** — modèle courant + humain (contrat `brainstorming` de superpowers).
2. **Builder check** — subagent frais (contrat `brainstorming/builder-check-prompt.md`) ; tri ; gate si bloquant.
3. **Plan** — dispatch `orch-plan` sur le design doc ; review du plan par `orch-review` ; tri ; gate si bloquant.
4. **Exécution** — l'orchestrateur est le contrôleur subagent-driven-development (profondeur 1) :
   dispatch `orch-build` par tâche, `orch-review` par tâche ; séquentiel.
5. **Revue code complet** — `orch-review` ; tri ; gate si bloquant ; si correction → re-review.
6. **Finalisation** — `finishing-a-development-branch` ; gate humain.

## Triage et gates

- Les agents classent **bloquant** uniquement du niveau produit (périmètre/intent/wrong-guess).
  Technique = non-bloquant, corrigé à l'exécution.
- L'orchestrateur tranche seul les points techniques/mécaniques ; tranche le produit selon la
  mémoire et Context7 ; **gate humain en cas de doute produit**.
- Le gate humain se déclenche seulement si un point reste bloquant après triage. Justification
  écrite requise pour requalifier un flag bloquant.
- Après correction d'un point bloquant : re-review (même agent), puis gate seulement si re-bloquant.

## Isolation

Privilégier un worktree git (contrat `using-git-worktrees`/SDD) pour la phase d'exécution ; accepter
la poursuite sur une branche feature existante quand la session y est déjà. La décision est signalée
dans le rapport de phase.

## Références

Règles de parallélisation : `model-aware-delegation` et `ORCHESTRATION_RULES_EN` (référencées, non
dupliquées ; mono-slot → séquentiel).
```

- [ ] **Step 2: Installer le skill**

Utiliser `openviking_add_skill` avec `data` = le SKILL.md ci-dessus et
`target_uri: "viking://agent/skills/"`. Vérifier : `openviking_list uri=viking://agent/skills/`
contient `orchestrated-superpowers`.

- [ ] **Step 3: Vérifier**

Run: `openviking_read uris=["viking://agent/skills/orchestrated-superpowers/SKILL.md"]`
Expected: le texte du SKILL.md avec frontmatter name/description.

---

### Task 5: Vérification end-to-end (dry run documentaire)

**Files:**
- Read: les 3 agents + le skill

- [ ] **Step 1: Vérifier que les 3 agents existent et ont le bon modèle**

Run: `grep -H "^model:" /home/kirosbr/.config/opencode/agents/orch-*.md`
Expected: 3 lignes avec `omniroute/combo-reasoning`, `omniroute/combo-review`, `omniroute/combo-coding-local`.

- [ ] **Step 2: Vérifier le skill installé**

Run: `openviking_list uri=viking://agent/skills/`
Expected: `orchestrated-superpowers` présent.

- [ ] **Step 3: Commit du doc (si le cache git-superpowers n'est pas un repo, skip)**

```bash
git -C /home/kirosbr/citron status --short
```
(rien à committer dans le repo citron pour ce task — les agents et le skill vivent hors repo.)

---

## Self-review

- **Couverture du spec** : Task 1-3 = les 3 agents (models épinglés), Task 4 = skill (workflow 6
  phases + tri + gates + isolation), Task 5 = vérification. Le builder check (T1-T3), le
  contrôleur SDD profondeur 1 (T4 phase 4), le triage bloquant (T4), l'isolation worktree (T4) sont
  tous couverts. ✓
- **Placeholder scan** : les chemins de cache sont des chemins réels vérifiés ; les IDs de modèles
  vérifiés dans la config. Pas de TODO. ✓
- **Cohérence des types** : frontmatter YAML des agents, SKILL.md OpenViking — conformes aux docs. ✓