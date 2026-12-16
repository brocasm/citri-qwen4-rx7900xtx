# Routes /metrics et /monitor du serveur Citron — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ajouter à `Citron::Server` les routes `/metrics` (JSON par défaut, texte Prometheus), `/metrics/prometheus` et `/monitor` (page HTML autonome), avec un historique borné de 500 requêtes terminées et un état live mis à jour à chaque token.

**Architecture:** Un nouvel objet `Citron::Metrics` (`lib/citron/metrics.rb`) possède ses totaux, son historique et son état live derrière son propre mutex. `Server#completion` l'alimente (callback `Timings#on_token` + enregistrement en fin de génération) et `Server#handle` sert les routes ; `Server#http` monte `/metrics` et `/monitor`. Le texte Prometheus est rendu par `Metrics#prometheus`, la page HTML par `Citron::MonitorPage.monitor_page` (fichier Ruby, pas de fichier statique).

**Tech Stack:** Ruby 3.x stdlib uniquement (`json`, `webrick`, `securerandom`, `Mutex`), WEBrick, Minitest.

**Spec:** `docs/superpowers/specs/2026-12-16-metrics-monitor-design.md`

## Global Constraints

- Ruby 3.x stdlib uniquement (WEBrick déjà utilisé ; pas de gem).
- Les tests `test/server_test.rb` construisent le `Server` par `allocate` + `instance_variable_set` sans modèle réel : tout nouvel état doit être nil-safe (`@metrics ||= Metrics.new`, ne pas supposer `@images`, `@created`).
- Le serveur tourne avec DFlash2 (`--draft`) : les champs `drafts_offered`/`drafts_accepted` sont acceptés mais restent `0` tant que `Generation`/`DFlash2` ne les propagent pas ; ne pas modifier leurs signatures dans cette itération.
- Aucune rétention du contenu des prompts/réponses : l'historique ne garde que compteurs, timings, raison de fin et id.
- Pas de modification de l'UI Svelte (dist figé) : `/monitor` est servi par WEBrick en plus du DocumentRoot.
- Historique en mémoire limité à 500 requêtes terminées ; `/metrics` JSON renvoie les 12 dernières par défaut, `?all_requests=true` les 500, du plus récent au plus ancien.
- Pas de sampler hardware, pas d'API de contrôle (load/unload), pas de serveur Prometheus ni Grafana.
- Les lectures de `/metrics` ne prennent jamais `@slot` (elles ne doivent pas attendre une génération en cours) ; un mutex propre aux metrics protège les écritures.
- Les requêtes rejetées avant génération (400/404/415) ne sont pas enregistrées ; une génération lancée est enregistrée en fin de génération, y compris en cas d'erreur ou de flux client coupé.
- Note de prérequis (hors périmètre) : le harnais existant utilise `Object#stub` de `minitest/mock`. Si l'environnement Ruby 3.4 + minitest 6.1 ne le fournit pas, exécuter les tests avec `minitest-mock` installé ou Minitest 5.x ; ne pas ajouter de dépendance côté serveur.

## Review Focus

- Requête rejetée avant toute génération (400/404/415) : aucune entrée dans l'historique ni incrément des totaux (test dans Task 3).
- Exception `StandardError` pendant la génération (réponse 500) : requête enregistrée avec `finish: 'error'`, état live revenu à `idle` (test dans Task 3).
- Client stream déconnecté (`Errno::EPIPE`) pendant la génération : requête enregistrée avec `finish: 'disconnect'` (raison distincte des erreurs serveur), le handler ne plante pas, live `idle` (test dans Task 3).
- `GET /metrics` pendant que `@slot` est verrouillé : réponse 200 immédiate, sans prendre `@slot` (test dans Task 4).
- État live pendant la génération : `reading` avant le premier token, `generating` avec `generated` incrémenté par `Timings#on_token` à chaque token, puis `idle` (test dans Task 2).

---

### Task 1: État métriques en mémoire (`Citron::Metrics`)

**Files:**
- Create: `lib/citron/metrics.rb`
- Test: `test/metrics_test.rb`

**Interfaces:**
- Consumes: rien.
- Produces: `Citron::Metrics` avec :
  - `begin_generation(prompt_tokens)` -> `nil`
  - `token(predicted_n)` -> `nil`
  - `end_generation` -> `nil`
  - `record(id:, time:, duration_s:, finish:, prompt_tokens:, cached_tokens:, output_tokens:, prompt_ms:, decode_ms:, decode_tok_s:, drafts_offered: 0, drafts_accepted: 0)` -> `nil`
  - `snapshot(all_requests: false)` -> `{ live: Hash, requests: Array<Hash>, requests_kept: Integer, totals: Hash }`
  - `prometheus` -> `String`
  - Clés d'un record : `id, time, duration_s, finish, prompt_tokens, cached_tokens, output_tokens, prompt_ms, decode_ms, decode_tok_s, drafts_offered, drafts_accepted`.
  - Clés de `live` : `state, busy, elapsed_s, prompt_tokens, generated, tok_s`.
  - Clés de `totals` : `requests, prompt_tokens, cached_tokens, output_tokens, prompt_ms, decode_ms, drafts_offered, drafts_accepted`.

- [ ] **Step 1: Write the failing tests**

```ruby
# test/metrics_test.rb
require 'minitest/autorun'
require_relative '../lib/citron/metrics'

class MetricsTest < Minitest::Test
  def record(m, **overrides)
    fields = {id: 'req-1', time: 100.0, duration_s: 1.5, finish: 'stop', prompt_tokens: 10,
              cached_tokens: 4, output_tokens: 2, prompt_ms: 1000.0, decode_ms: 500.0,
              decode_tok_s: 4.0}
    m.record(**fields.merge(overrides))
  end

  def test_record_accumulates_totals_and_history
    m = Citron::Metrics.new
    record(m)
    snapshot = m.snapshot
    assert_equal({requests: 1, prompt_tokens: 10, cached_tokens: 4, output_tokens: 2,
                  prompt_ms: 1000.0, decode_ms: 500.0, drafts_offered: 0, drafts_accepted: 0},
                 snapshot[:totals])
    assert_equal 1, snapshot[:requests_kept]
    expected_keys = %i[id time duration_s finish prompt_tokens cached_tokens output_tokens
                       prompt_ms decode_ms decode_tok_s drafts_offered drafts_accepted].sort
    assert_equal expected_keys, snapshot[:requests].first.keys.sort
    assert_equal 'stop', snapshot[:requests].first[:finish]
  end

  def test_record_accumulates_speculative_drafts_when_given
    m = Citron::Metrics.new
    record(m, drafts_offered: 3, drafts_accepted: 2)
    snapshot = m.snapshot
    assert_equal 3, snapshot[:totals][:drafts_offered]
    assert_equal 2, snapshot[:totals][:drafts_accepted]
    assert_equal 3, snapshot[:requests].first[:drafts_offered]
    assert_equal 2, snapshot[:requests].first[:drafts_accepted]
  end

  def test_snapshot_limits_and_order
    m = Citron::Metrics.new
    13.times { |i| record(m, id: "r#{i}") }
    snapshot = m.snapshot
    assert_equal 13, snapshot[:requests_kept]
    assert_equal 12, snapshot[:requests].size
    assert_equal 'r12', snapshot[:requests].first[:id]
    assert_equal 'r1', snapshot[:requests].last[:id]
    all = m.snapshot(all_requests: true)
    assert_equal 13, all[:requests].size
    assert_equal 'r12', all[:requests].first[:id]
    assert_equal 'r0', all[:requests].last[:id]
  end

  def test_history_keeps_only_500_records
    m = Citron::Metrics.new
    505.times { |i| record(m, id: "r#{i}") }
    snapshot = m.snapshot(all_requests: true)
    assert_equal 500, snapshot[:requests_kept]
    assert_equal 500, snapshot[:requests].size
    assert_equal 'r504', snapshot[:requests].first[:id]
    assert_equal 'r5', snapshot[:requests].last[:id]
  end

  def test_live_state_transitions
    m = Citron::Metrics.new
    assert_equal 'idle', m.snapshot[:live][:state]
    refute m.snapshot[:live][:busy]
    m.begin_generation(7)
    assert_equal 'reading', m.snapshot[:live][:state]
    assert m.snapshot[:live][:busy]
    assert_equal 7, m.snapshot[:live][:prompt_tokens]
    m.token(1)
    live = m.snapshot[:live]
    assert_equal 'generating', live[:state]
    assert_equal 1, live[:generated]
    assert_kind_of Float, live[:tok_s]
    assert_kind_of Float, live[:elapsed_s]
    m.end_generation
    assert_equal 'idle', m.snapshot[:live][:state]
    refute m.snapshot[:live][:busy]
    assert_equal 0, m.snapshot[:live][:generated]
  end

  def test_prometheus_text
    m = Citron::Metrics.new
    record(m)
    text = m.prometheus
    assert_equal 10, text.scan(/^# TYPE /).size
    {
      'llamacpp:prompt_tokens_total' => '6',
      'llamacpp:prompt_tokens_cached_total' => '4',
      'llamacpp:tokens_predicted_total' => '2',
      'llamacpp:prompt_tokens_seconds' => '6.0',
      'llamacpp:predicted_tokens_seconds' => '4.0',
      'llamacpp:requests_processing' => '0',
      'citron:requests_total' => '1',
      'citron:drafts_offered_total' => '0',
      'citron:drafts_accepted_total' => '0',
      'citron:model_loaded' => '1'
    }.each do |name, value|
      assert_includes text, "# HELP #{name} "
      assert_match(/^# TYPE #{name} (counter|gauge)$/, text)
      assert_includes text, "#{name} #{value}\n"
    end
  end

  def test_prometheus_requests_processing_is_one_while_busy
    m = Citron::Metrics.new
    m.begin_generation(1)
    assert_includes m.prometheus, "llamacpp:requests_processing 1\n"
  end
end
```

- [ ] **Step 2: Run test to verify it fails**

Run: `ruby test/metrics_test.rb`
Expected: FAIL/ERROR with `cannot load such file -- .../lib/citron/metrics`.

- [ ] **Step 3: Implement `Citron::Metrics` in `lib/citron/metrics.rb`**

Un mutex `@lock` protège toutes les lectures/écritures. L'historique est un `Array` borné : après chaque ajout, `shift` tant que `size > 500` ; `snapshot` renvoie une copie inversée (plus récent en premier), tronquée à 12 sauf `all_requests: true`. **`snapshot` retourne des copies défensives de `totals` et `live`** (`.dup`), pour que les consommateurs (ex. `metrics_json` qui merge `created` dans `totals`) ne mutent pas l'état interne.

`begin_generation` met `live` à `{state: 'reading', busy: true, elapsed_s: 0.0, prompt_tokens: prompt_tokens, generated: 0, tok_s: 0.0}` et mémorise l'instant courant (`Process.clock_gettime(Process::CLOCK_MONOTONIC)`). `token(predicted_n)` passe `state` à `'generating'`, met `generated: predicted_n`, `elapsed_s` à la durée écoulée arrondie à 3 décimales et `tok_s` à `predicted_n / elapsed_s` arrondi à 2 décimales (0.0 si durée nulle). `end_generation` remet `live` à `{state: 'idle', busy: false, elapsed_s: 0.0, prompt_tokens: 0, generated: 0, tok_s: 0.0}`.

`record` incrémente `requests` de 1, `prompt_tokens`, `cached_tokens`, `output_tokens`, `prompt_ms`, `decode_ms`, `drafts_offered`, `drafts_accepted`, et ajoute le hash de record complet à l'historique. `prompt_ms`/`decode_ms` sont stockés en flottants dans `totals` (initialisés à `0.0`).

`prometheus` rend, pour chaque ligne, `# HELP <name> <help>\n# TYPE <name> <kind>\n<name> <value>\n` dans cet ordre exact :

| name | kind | help | value |
|---|---|---|---|
| `llamacpp:prompt_tokens_total` | counter | `Prompt tokens read` | `prompt_tokens - cached_tokens` |
| `llamacpp:prompt_tokens_cached_total` | counter | `Prompt tokens the conversation cache already held` | `cached_tokens` |
| `llamacpp:tokens_predicted_total` | counter | `Tokens generated` | `output_tokens` |
| `llamacpp:prompt_tokens_seconds` | gauge | `Average prompt read throughput in tokens/s` | `(prompt_tokens - cached_tokens) / (prompt_ms / 1000.0)` arrondi à 3, ou `0` si `prompt_ms <= 0` |
| `llamacpp:predicted_tokens_seconds` | gauge | `Average generation throughput in tokens/s` | `output_tokens / (decode_ms / 1000.0)` arrondi à 3, ou `0` si `decode_ms <= 0` |
| `llamacpp:requests_processing` | gauge | `Requests running` | `live[:busy] ? 1 : 0` |
| `citron:requests_total` | counter | `Requests finished` | `requests` |
| `citron:drafts_offered_total` | counter | `Speculative draft tokens offered` | `drafts_offered` |
| `citron:drafts_accepted_total` | counter | `Speculative draft tokens accepted` | `drafts_accepted` |
| `citron:model_loaded` | gauge | `1 while the model is loaded` | `1` |

- [ ] **Step 4: Run test to verify it passes**

Run: `ruby test/metrics_test.rb`
Expected: PASS (7 runs, 0 failures, 0 errors).

- [ ] **Step 5: Commit**

```bash
git add lib/citron/metrics.rb test/metrics_test.rb
git commit -m "Add in-memory metrics state and Prometheus rendering"
```

---

### Task 2: Callback `Timings#on_token` et enregistrement en fin de génération

**Files:**
- Modify: `lib/citron/server.rb`
- Modify: `test/server_test.rb`

**Interfaces:**
- Consumes: `Citron::Metrics` (Task 1) : `begin_generation`, `token`, `end_generation`, `record`, `snapshot`.
- Produces:
  - `Server#metrics` (privé) -> `Citron::Metrics`, avec initialisation défensive `@metrics ||= Metrics.new` ; `Server#initialize` pose `@metrics = Metrics.new`.
  - `Timings#on_token` (accesseur) : appelé dans `record_token` avec `predicted_n` (`Integer`), distinct de `on_progress`.
  - Chaque requête entrant dans `completion` est enregistrée après `run_completion` avec les champs de record de Task 1.

- [ ] **Step 1: Write the failing tests**

Ajouter dans `test/server_test.rb` avant le `end` final de `ServerTest` :

```ruby
  def test_timings_reports_each_token_to_on_token
    timings = Citron::Server::Timings.new
    seen = []
    timings.on_token = ->(n) { seen << n }
    timings.start_prompt(2, 0)
    timings.finish_prompt
    timings.record_token
    timings.record_token
    assert_equal [1, 2], seen
  end

  def test_completion_records_totals_and_history
    @cache.cached_tokens = 1
    status, body = request({messages: [{role: 'user', content: 'Hello'}]}, pieces: %w[a b])
    assert_equal 200, status
    response = JSON.parse(body)
    snapshot = @server.send(:metrics).snapshot
    assert_equal 1, snapshot[:totals][:requests]
    assert_equal 2, snapshot[:totals][:prompt_tokens]
    assert_equal 1, snapshot[:totals][:cached_tokens]
    assert_equal 2, snapshot[:totals][:output_tokens]
    record = snapshot[:requests].first
    assert_equal response['id'], record[:id]
    assert_equal 'stop', record[:finish]
    assert_equal 2, record[:prompt_tokens]
    assert_equal 1, record[:cached_tokens]
    assert_equal 2, record[:output_tokens]
    assert_kind_of Numeric, record[:duration_s]
    assert_equal 0, record[:drafts_offered]
    assert_equal 'idle', snapshot[:live][:state]
  end

  def test_metrics_live_tracks_tokens_during_generation
    seen = []
    res = Response.new(200)
    req = Request.new('/v1/completions', 'POST', JSON.generate(prompt: 'Hi'))
    generate = lambda do |ids, limit, timings:, **, &emit|
      timings.start_prompt(ids.size, 0)
      timings.finish_prompt
      emit.call(0)
      seen << @server.send(:metrics).snapshot[:live]
    end
    capture_io do
      Citron::Vocab.stub(:tokens, [11]) do
        Citron::Vocab.stub(:piece, ->(_, _) { 'x' }) do
          @cache.stub(:generate, generate) { @server.handle(req, res) }
        end
      end
    end
    assert_equal 200, res.status
    assert_equal 'generating', seen.first[:state]
    assert_equal 1, seen.first[:generated]
    live = @server.send(:metrics).snapshot[:live]
    assert_equal 'idle', live[:state]
    refute live[:busy]
  end
```

- [ ] **Step 2: Run test to verify it fails**

Run: `ruby test/server_test.rb -n '/timings_reports|completion_records|live_tracks/'`
Expected: FAIL/ERROR (`on_token` inconnu, `metrics` absent).

- [ ] **Step 3: Wire metrics into `Server` in `lib/citron/server.rb`**

1. En tête : `require_relative 'metrics'`.
2. Dans `Timings`, ajouter `attr_accessor :on_token` et, dans `record_token`, après la mise à jour de `@last_token`, appeler `@on_token&.call(@predicted_n)`.
3. Dans `Server#initialize`, après `@created = Time.now.to_i`, ajouter `@metrics = Metrics.new`.
4. Ajouter la méthode privée `def metrics = (@metrics ||= Metrics.new)`.
5. Dans `completion`, dans le bloc `@slot.synchronize` du proc `generate` : mémoriser `started_at = Time.now.to_f` et l'instant monotone `started`, appeler `metrics.begin_generation(ids.size)` puis affecter `timings.on_token = ->(n) { metrics.token(n) }` avant `run_completion` ; après `run_completion`/`timings.to_h`/`warn`, appeler `metrics.end_generation` puis `metrics.record` avec `id: base[:id]`, `time: started_at`, `duration_s` écoulé arrondi à 3, `finish: reason`, `prompt_tokens: usage[:prompt_tokens]`, `cached_tokens: usage.dig(:prompt_tokens_details, :cached_tokens)`, `output_tokens: stats[:predicted_n]`, `prompt_ms: stats[:prompt_ms]`, `decode_ms: stats[:predicted_ms]`, `decode_tok_s: stats[:predicted_per_second].round(1)`, `drafts_offered: stats.fetch(:drafts_offered, 0)`, `drafts_accepted: stats.fetch(:drafts_accepted, 0)`, et enfin renvoyer `[reason, usage, stats]`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `ruby test/server_test.rb -n '/timings_reports|completion_records|live_tracks/'`
Expected: PASS.
Run: `ruby test/metrics_test.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/citron/server.rb test/server_test.rb
git commit -m "Record completed requests in server metrics"
```

---

### Task 3: Enregistrement des erreurs, des flux coupés et exclusion des requêtes rejetées

**Files:**
- Modify: `lib/citron/server.rb`
- Modify: `test/server_test.rb`

**Interfaces:**
- Consumes: Task 2 (`metrics`, `Timings#on_token`, `Metrics#record`).
- Note: le code Task 2 n'a **aucun** `ensure` (contrairement à ce que pouvait suggérer une note précédente) — Task 3 doit **remplacer** le bloc `generate` par la version complète `begin`/`ensure` avec `finish` correctement affecté (pas l'augmenter). L'overlap est accepté (chaque tâche a son cycle TDD propre).
- Produces: le proc `generate` de `completion` enregistre toujours dans un `ensure` : `finish` vaut la raison de succès, ou `'error'` si une exception traverse la génération ; l'état live revient toujours à `idle` ; les rejets avant génération n'enregistrent rien.

- [ ] **Step 1: Write the failing tests**

Ajouter dans `test/server_test.rb` avant le `end` final de `ServerTest` :

```ruby
  def test_rejected_request_is_not_recorded
    res = Response.new(200)
    req = Request.new('/v1/chat/completions', 'POST', JSON.generate(messages: []))
    @server.handle(req, res)
    assert_equal 400, res.status
    snapshot = @server.send(:metrics).snapshot
    assert_equal 0, snapshot[:totals][:requests]
    assert_empty snapshot[:requests]
    assert_equal 0, snapshot[:requests_kept]
  end

  def test_failed_generation_is_recorded_as_error
    res = Response.new(200)
    req = Request.new('/v1/completions', 'POST', JSON.generate(prompt: 'Hi'))
    capture_io do
      Citron::Vocab.stub(:tokens, [11]) do
        @cache.stub(:generate, ->(*, **) { raise 'boom' }) do
          @server.handle(req, res)
        end
      end
    end
    assert_equal 500, res.status
    snapshot = @server.send(:metrics).snapshot
    assert_equal 1, snapshot[:totals][:requests]
    assert_equal 'error', snapshot[:requests].first[:finish]
    assert_equal 'idle', snapshot[:live][:state]
    refute snapshot[:live][:busy]
  end

  def test_stream_disconnect_is_recorded
    res = Response.new(200)
    req = Request.new('/v1/completions', 'POST', JSON.generate(prompt: 'Hi', stream: true))
    socket = Object.new
    socket.define_singleton_method(:write) { |_| raise Errno::EPIPE }
    generate = lambda do |ids, limit, timings:, **, &emit|
      timings.start_prompt(ids.size, 0)
      timings.finish_prompt
      emit.call(0)
    end
    capture_io do
      Citron::Vocab.stub(:tokens, [11]) do
        Citron::Vocab.stub(:piece, ->(_, _) { 'x' }) do
          @cache.stub(:generate, generate) do
            @server.handle(req, res)
            res.body.call(socket)
          end
        end
      end
    end
    snapshot = @server.send(:metrics).snapshot
    assert_equal 1, snapshot[:totals][:requests]
    assert_equal 'disconnect', snapshot[:requests].first[:finish]
    assert_equal 'idle', snapshot[:live][:state]
  end
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `ruby test/server_test.rb -n '/rejected_request|failed_generation|stream_disconnect/'`
Expected: FAIL (les deux générations en erreur ne sont pas enregistrées ou le live reste occupé).

- [ ] **Step 3: Make generation recording exception-safe in `lib/citron/server.rb`**

Remplacer le proc `generate` de `completion` par une version `begin`/`ensure` : initialiser `usage = stats = nil` et `finish = 'error'`, dérouler `run_completion`, `timings.to_h`, `warn`, puis affecter `finish = reason` et renvoyer `[reason, usage, stats]`. Dans `ensure` :

- `stats ||= (timings.to_h rescue nil)` (couvre l'échec avant `start_prompt`).
- appeler `metrics.end_generation`.
- appeler `metrics.record` avec : `id: base[:id]`, `time: started_at`, `duration_s` écoulé arrondi à 3, `finish: finish`, `prompt_tokens: usage ? usage[:prompt_tokens] : ids.size`, `cached_tokens: usage ? usage.dig(:prompt_tokens_details, :cached_tokens) : (stats ? stats[:cache_n] : 0)`, `output_tokens: stats ? stats[:predicted_n] : 0`, `prompt_ms: stats ? stats[:prompt_ms] : 0.0`, `decode_ms: stats ? stats[:predicted_ms] : 0.0`, `decode_tok_s: stats ? stats[:predicted_per_second].round(1) : 0.0`, `drafts_offered: stats ? stats.fetch(:drafts_offered, 0) : 0`, `drafts_accepted: stats ? stats.fetch(:drafts_accepted, 0) : 0`.

**Détection de la déconnexion client** : dans `stream_response`, le `rescue Errno::EPIPE, Errno::ECONNRESET, IOError` indique que le client s'est déconnecté. Pour que l'enregistrement porte `finish: 'disconnect'`, ajouter un flag `disconnected = false` dans `completion`, le passer au proc `generate`, et dans `stream_response` le mettre à `true` avant le `rescue` (ou utiliser une closure partagée). Le proc `generate` vérifie ce flag dans son `ensure` : si `disconnected`, `finish = 'disconnect'` sinon `finish = reason` (ou `'error'` si exception).

Ne rien ajouter dans `completion` avant le proc `generate` : les validations (`ArgumentError`, 404, 415, 405) doivent continuer à échouer avant toute génération et ne rien enregistrer.

- [ ] **Step 4: Run tests to verify they pass**

Run: `ruby test/server_test.rb -n '/rejected_request|failed_generation|stream_disconnect|completion_records|live_tracks/'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/citron/server.rb test/server_test.rb
git commit -m "Record failed and disconnected generations as error metrics"
```

---

### Task 4: Route `GET /metrics` JSON et montage WEBrick

**Files:**
- Modify: `lib/citron/server.rb`
- Modify: `test/server_test.rb`

**Interfaces:**
- Consumes: `Metrics#snapshot` (Task 1), `Server#metrics` (Task 2).
- Produces:
  - `GET /metrics` -> JSON `{engine: {model, max_context, images}, live, requests, requests_kept, totals, time}` ; `totals` inclut `created` (valeur `@created`) ; `requests` = 12 dernières (plus récentes d'abord) ou 500 si `?all_requests=true` ; 405 hors GET/HEAD.
  - `Server#metrics_json(all_requests:)` (privé) et paramètre de requête lu via `WEBrick::HTTPUtils.parse_query(req.query_string.to_s)`.
  - `Server#http` monte aussi `/metrics`.

- [ ] **Step 1: Extend the test harness and write failing tests**

Dans `test/server_test.rb` :

1. Remplacer les structs `Request` et `Response` par :

```ruby
  Request = Struct.new(:path,:request_method,:body,:headers,:query_string) do
    def [](name)
      (headers || {})[name.to_s.downcase] || (name == 'content-type' ? 'application/json' : nil)
    end
  end
  Response = Struct.new(:status,:body,:chunked) do
    def [](key) = (@headers ||= {})[key]
    def []=(key,value)
      (@headers ||= {})[key] = value
    end
  end
```

2. Ajouter après le helper `request` :

```ruby
  def get(path, headers: {}, query: '')
    res = Response.new(200)
    @server.handle(Request.new(path, 'GET', nil, headers, query), res)
    [res.status, res.body, res]
  end
```

3. Ajouter avant le `end` final de `ServerTest` :

```ruby
  def test_metrics_json_defaults
    @server.instance_variable_set(:@created, 123)
    status, body = get('/metrics')
    assert_equal 200, status
    data = JSON.parse(body)
    assert_equal({'model' => 'test-model', 'max_context' => 128, 'images' => false}, data['engine'])
    assert_equal 'idle', data.dig('live', 'state')
    assert_equal false, data.dig('live', 'busy')
    assert_equal 0, data.dig('live', 'generated')
    assert_equal [], data['requests']
    assert_equal 0, data['requests_kept']
    assert_equal 0, data.dig('totals', 'requests')
    assert_equal 0, data.dig('totals', 'drafts_offered')
    assert_equal 123, data.dig('totals', 'created')
    assert_kind_of Numeric, data['time']
  end

  def test_metrics_json_all_requests
    m = @server.send(:metrics)
    13.times do |i|
      m.record(id: "r#{i}", time: 100.0, duration_s: 1.0, finish: 'stop', prompt_tokens: 2,
               cached_tokens: 0, output_tokens: 1, prompt_ms: 1.0, decode_ms: 1.0, decode_tok_s: 1.0)
    end
    _, body = get('/metrics')
    data = JSON.parse(body)
    assert_equal 12, data['requests'].size
    assert_equal 'r12', data['requests'].first['id']
    assert_equal 13, data['requests_kept']
    _, all_body = get('/metrics', query: 'all_requests=true')
    all = JSON.parse(all_body)
    assert_equal 13, all['requests'].size
    assert_equal 'r12', all['requests'].first['id']
    assert_equal 'r0', all['requests'].last['id']
  end

  def test_metrics_does_not_take_the_generation_slot
    @slot.lock
    status, body = get('/metrics')
    assert_equal 200, status
    assert_equal 'idle', JSON.parse(body).dig('live', 'state')
  ensure
    @slot.unlock
  end

  def test_metrics_rejects_post
    res = Response.new(200)
    @server.handle(Request.new('/metrics', 'POST', nil, {}, ''), res)
    assert_equal 405, res.status
  end
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `ruby test/server_test.rb -n '/metrics_json|metrics_does_not_take|metrics_rejects/'`
Expected: FAIL (404 Unknown endpoint, ou 500 si la route touche `@slot`).

- [ ] **Step 3: Implement the JSON metrics route in `lib/citron/server.rb`**

1. Au début de `handle`, après `method = req.request_method`, lire `params = WEBrick::HTTPUtils.parse_query(req.query_string.to_s)`.
2. Ajouter dans le `case route` une branche :

```ruby
               when '/metrics'
                 return error(res, 405, 'Use GET') unless %w[GET HEAD].include?(method)
                 result = metrics_json(all_requests: params['all_requests'] == 'true')
```

3. Ajouter la méthode privée :

```ruby
    def metrics_json(all_requests:)
      snapshot = metrics.snapshot(all_requests: all_requests)
      # snapshot returns defensive copies (Task 1), so merge is safe
      totals = snapshot[:totals].merge(created: @created)
      {engine: {model: @name, max_context: @capacity, images: !@images.nil?}}
        .merge(snapshot).merge(totals: totals, time: Time.now.to_f)
    end
```

4. Dans `http`, ajouter `/metrics` à `%w[/v1 /props /slots /health /tools]` (devient `%w[/v1 /props /slots /health /tools /metrics]`).

- [ ] **Step 4: Run tests to verify they pass**

Run: `ruby test/server_test.rb -n '/metrics_json|metrics_does_not_take|metrics_rejects/'`
Expected: PASS.
Run: `ruby test/metrics_test.rb`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/citron/server.rb test/server_test.rb
git commit -m "Serve JSON metrics at GET /metrics"
```

---

### Task 5: Route Prometheus (`/metrics/prometheus`, `Accept`, `?format=prometheus`)

**Files:**
- Modify: `lib/citron/server.rb`
- Modify: `test/server_test.rb`

**Interfaces:**
- Consumes: `Metrics#prometheus` (Task 1), route `/metrics` (Task 4).
- Produces:
  - `GET /metrics/prometheus` -> toujours texte Prometheus, `Content-Type: text/plain; version=0.0.4; charset=utf-8`.
  - `GET /metrics` -> texte Prometheus si `Accept` contient `text/plain` ou `openmetrics`, ou si `?format=prometheus` ; sinon JSON.
  - `Server#prometheus?(req, params)` (privé).

- [ ] **Step 1: Write the failing tests**

Ajouter dans `test/server_test.rb` avant le `end` final de `ServerTest` :

```ruby
  def seed_metrics_request
    @server.send(:metrics).record(id: 'r1', time: 100.0, duration_s: 1.0, finish: 'stop',
      prompt_tokens: 10, cached_tokens: 4, output_tokens: 2, prompt_ms: 1000.0,
      decode_ms: 500.0, decode_tok_s: 4.0)
  end

  def test_metrics_prometheus_route
    seed_metrics_request
    status, body, res = get('/metrics/prometheus')
    assert_equal 200, status
    assert_equal 'text/plain; version=0.0.4; charset=utf-8', res['Content-Type']
    assert_equal 10, body.scan(/^# TYPE /).size
    assert_includes body, "llamacpp:prompt_tokens_total 6\n"
    assert_includes body, "citron:requests_total 1\n"
    assert_includes body, "citron:model_loaded 1\n"
  end

  def test_metrics_prometheus_via_accept_and_format
    seed_metrics_request
    expected = get('/metrics/prometheus')[1]
    [
      [{'accept' => 'text/plain'}, ''],
      [{'accept' => 'application/openmetrics-text; version=1.0.0'}, ''],
      [{}, 'format=prometheus']
    ].each do |headers, query|
      status, body = get('/metrics', headers: headers, query: query)
      assert_equal 200, status
      assert_equal expected, body
    end
  end

  def test_metrics_accept_json_stays_json
    status, body = get('/metrics', headers: {'accept' => 'application/json'})
    assert_equal 200, status
    assert_equal 'test-model', JSON.parse(body).dig('engine', 'model')
  end
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `ruby test/server_test.rb -n '/prometheus_route|prometheus_via|accept_json/'`
Expected: FAIL (404 pour `/metrics/prometheus`, JSON au lieu de texte pour Accept/format).

- [ ] **Step 3: Implement Prometheus selection in `lib/citron/server.rb`**

1. Étendre la branche `when '/metrics'` en `when '/metrics', '/metrics/prometheus'` ; avant `result = ...`, ajouter :

```ruby
                 if route == '/metrics/prometheus' || prometheus?(req, params)
                   res['Content-Type'] = 'text/plain; version=0.0.4; charset=utf-8'
                   res.body = metrics.prometheus
                   return
                 end
```

2. Ajouter la méthode privée :

```ruby
    def prometheus?(req, params)
      accept = req['accept'].to_s.downcase
      params['format'] == 'prometheus' || accept.include?('text/plain') || accept.include?('openmetrics')
    end
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `ruby test/server_test.rb -n '/prometheus_route|prometheus_via|accept_json|metrics_json|metrics_does_not_take|metrics_rejects/'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/citron/server.rb test/server_test.rb
git commit -m "Serve Prometheus text at /metrics/prometheus and via Accept/format"
```

---

### Task 6: Page HTML `/monitor`

**Files:**
- Create: `lib/citron/monitor_page.rb`
- Modify: `lib/citron/server.rb`
- Modify: `test/server_test.rb`

**Interfaces:**
- Consumes: JSON `/metrics?all_requests=true` (Task 4).
- Produces:
  - `Citron::MonitorPage.monitor_page` -> `String` HTML autonome (CSS inline, JS vanilla).
  - `GET /monitor` -> `Content-Type: text/html; charset=utf-8`, 200 ; 405 hors GET/HEAD.
  - `Server#http` monte aussi `/monitor`.

- [ ] **Step 1: Write the failing tests**

Ajouter dans `test/server_test.rb` avant le `end` final de `ServerTest` :

```ruby
  def test_monitor_page
    status, body, res = get('/monitor')
    assert_equal 200, status
    assert_equal 'text/html; charset=utf-8', res['Content-Type']
    assert_includes body, '<title>Citron Monitor</title>'
    %w[model state requests-kept last-wall decode-speed requests theme].each do |id|
      assert_includes body, %(id="#{id}")
    end
    assert_includes body, '/metrics?all_requests=true'
    assert_includes body, 'setInterval(poll, 2000)'
    assert_includes body, 'localStorage'
  end

  def test_monitor_rejects_post
    res = Response.new(200)
    @server.handle(Request.new('/monitor', 'POST', nil, {}, ''), res)
    assert_equal 405, res.status
  end
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `ruby test/server_test.rb -n '/monitor_page|monitor_rejects/'`
Expected: FAIL (404 Unknown endpoint).

- [ ] **Step 3: Implement the monitor page and route**

1. Créer `lib/citron/monitor_page.rb` définissant `Citron::MonitorPage.monitor_page` qui renvoie un heredoc HTML5 autonome (CSS inline, JS vanilla, aucun asset externe) avec :
   - `<title>Citron Monitor</title>` et les ids exacts `model`, `state`, `requests-kept`, `last-wall`, `decode-speed`, `requests`, `theme`.
   - thème sombre/clair via variables CSS et `data-theme` sur `<html>`, bouton `theme` persistant la valeur sous la clé `localStorage` `citron-monitor-theme`.
   - JS : `poll()` fait `await fetch('/metrics?all_requests=true')` puis met à jour `model`, `state` (et un indicateur occupé/idle), `requests-kept`, `last-wall` (durée `duration_s` de la requête la plus récente, ou `—`), `decode-speed` (moyenne pondérée `totals.output_tokens / (totals.decode_ms / 1000)` en tok/s, ou `—` si `decode_ms <= 0`) et la liste `requests` (id, heure depuis `time` epoch secondes, `finish`, tokens prompt/cachés/générés, `decode_tok_s`, détail au clic avec `prompt_ms`, `decode_ms`, `duration_s`).
   - `poll();` puis `setInterval(poll, 2000);`.
   - Aucun affichage de prompt/réponse.
2. Dans `lib/citron/server.rb` : `require_relative 'monitor_page'` en tête ; ajouter dans le `case route` la branche :

```ruby
               when '/monitor'
                 return error(res, 405, 'Use GET') unless %w[GET HEAD].include?(method)
                 res['Content-Type'] = 'text/html; charset=utf-8'
                 res.body = MonitorPage.monitor_page
                 return
```

3. Dans `http`, ajouter `/monitor` à la liste des préfixes montés (ex. `%w[/v1 /props /slots /health /tools /metrics /monitor]`).

- [ ] **Step 4: Run tests to verify they pass**

Run: `ruby test/server_test.rb -n '/monitor_page|monitor_rejects/'`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/citron/monitor_page.rb lib/citron/server.rb test/server_test.rb
git commit -m "Add standalone HTML monitor page at GET /monitor"
```

---

### Task 7: Vérification finale

**Files:** none (verification only).

- [ ] **Step 1: Run the new unit tests**

Run: `ruby test/metrics_test.rb`
Expected: PASS (0 failures, 0 errors).

- [ ] **Step 2: Run the server test suite**

Run: `ruby test/server_test.rb`
Expected: all tests PASS. If `Object#stub` is unavailable in the environment (Minitest 6 without `minitest-mock`), enable `minitest-mock`/Minitest 5 first rather than changing server code.

- [ ] **Step 3: Check working tree**

Run: `git status --short`
Expected: no output (all changes committed).
