# Task 2 Implementation Report: Callback `Timings#on_token` et enregistrement en fin de génération

**Status:** DONE
**Date:** 2026-12-16
**Branch:** `metrics`

## What was implemented

### Pre-fix (folded from Task 1 review, commit `d56b88b`)
- `lib/citron/metrics.rb` — `snapshot` now returns `requests = @history.map(&:dup).reverse` (then limited to `SNAPSHOT_LIMIT`), so per-record hashes are no longer shared with the internal history. Callers mutating a snapshot record can no longer corrupt subsequent snapshots.
- `test/metrics_test.rb` — added `test_snapshot_records_are_isolated_from_history`: records a request, mutates `snapshot[:requests].first[:finish]`, then asserts a fresh snapshot still reports `'stop'`.

### Task 2 (commit `982ef55`) — `lib/citron/server.rb` + `test/server_test.rb`
Per plan Task 2 Step 3:
1. `require_relative 'metrics'` added at the top of `server.rb`.
2. `Timings` gains `attr_accessor :on_token`; `record_token` calls `@on_token&.call(@predicted_n)` after updating `@last_token`.
3. `Server#initialize` sets `@metrics = Metrics.new` after `@created`.
4. Private method `def metrics = (@metrics ||= Metrics.new)` — defensive init so `allocate`-based test harnesses work (Global Constraints requirement).
5. The `generate` proc in `completion` (inside `@slot.synchronize`) now:
   - captures `started_at = Time.now.to_f` and monotonic `started`;
   - calls `metrics.begin_generation(ids.size)`;
   - sets `timings.on_token = ->(n) { metrics.token(n) }` before `run_completion`;
   - after `run_completion`/`timings.to_h`/`warn`, calls `metrics.end_generation` then `metrics.record` with all Task-1 fields (`id`, `time`, `duration_s` rounded to 3 decimals, `finish`, prompt/cached/output tokens, `prompt_ms`, `decode_ms`, `decode_tok_s`, `drafts_offered`/`drafts_accepted` via `fetch(..., 0)`), then returns `[reason, usage, stats]`.

Tests added to `test/server_test.rb` verbatim from the plan's Task 2 Step 1: `test_timings_reports_each_token_to_on_token`, `test_completion_records_totals_and_history`, `test_metrics_live_tracks_tokens_during_generation`.

## TDD Evidence

### Pre-fix
- RED: `ruby test/metrics_test.rb` → `1 failures` (`test_snapshot_records_are_isolated_from_history`: Expected "stop", Actual "mutated") — expected because snapshot shared record hashes with history.
- GREEN: after `map(&:dup)` fix → `8 runs, 95 assertions, 0 failures, 0 errors`.

### Task 2
- RED: `ruby -rminitest/mock test/server_test.rb -n '/timings_reports|completion_records|live_tracks/'` → 3 errors before implementation:
  - `undefined method 'on_token='` for `Citron::Server::Timings` (accessor not yet added),
  - `undefined method 'metrics'` for `Citron::Server` (private reader not yet added),
  - live test got 500 (no metrics wiring). All expected failures for missing Task-2 wiring.
- GREEN: same selector after implementation → `3 runs, 19 assertions, 0 failures, 0 errors, 0 skips`.

## Test results (final)

| Command | Result |
|---|---|
| `ruby test/metrics_test.rb` | 8 runs, 95 assertions, 0 failures, 0 errors |
| `ruby -rminitest/mock test/server_test.rb -n '/timings_reports\|completion_records\|live_tracks/'` | 3 runs, 19 assertions, 0 failures, 0 errors |
| `ruby -rminitest/mock test/server_test.rb` (full suite) | 14 runs, 83 assertions, 0 failures, 0 errors |
| `RUBYOPT=-rminitest/mock ruby test/phase_sampling_test.rb` | 3 runs, 0 failures (regression spot-check) |
| `RUBYOPT=-rminitest/mock ruby test/sampling_test.rb` | 5 runs, 0 failures (regression spot-check) |
| `RUBYOPT=-rminitest/mock ruby test/prompt_cache_test.rb` | 7 runs, 0 failures (regression spot-check) |

## Environment note (minitest 6 / `Object#stub`)

The known caveat from the plan's Global Constraints held: minitest 6.1.0 in the environment does not ship `minitest/mock`, so `Object#stub` is unavailable and all pre-existing `ServerTest` tests that use `stub` error out on a bare `ruby test/server_test.rb` (12–13 errors before and after my change — unchanged by this task). Per the plan's guidance ("enable minitest-mock/Minitest 5 first rather than changing server code") I installed the `minitest-mock` gem (5.27.0) into the user gem dir — **no server or test file changes for the environment**. With `-rminitest/mock` (or `RUBYOPT=-rminitest/mock`) preloaded, the entire suite passes. Future tasks (3–7) must run server tests the same way.

Note: `gem install minitest-mock` also pulled a second gem; only `minitest-mock-5.27.0` was installed/used. Minitest 5 was NOT activated globally (minitest 6.1 remains the default); the mock gem works alongside it.

## Files changed

- `lib/citron/metrics.rb` (pre-fix: snapshot dup isolation)
- `test/metrics_test.rb` (pre-fix: isolation test)
- `lib/citron/server.rb` (Task 2 wiring)
- `test/server_test.rb` (Task 2 tests, verbatim from plan)

## Commits

- `d56b88b` Isolate snapshot request records from metrics history
- `982ef55` Record completed requests in server metrics

## Self-review findings

- Diff matches the plan's Task 2 Step 3 point-for-point (require, accessor + call in `record_token`, `@metrics = Metrics.new` in initialize, defensive `metrics` reader, `generate` proc wiring with exact record fields and ordering: `end_generation` before `record`, `record` before returning `[reason, usage, stats]`).
- Nil-safety constraint respected: tests allocate `Server` without `initialize`; `metrics` lazily builds via `@metrics ||= Metrics.new`.
- Test output: the `citron ... prefill ... decode ...` warn lines are pre-existing intentional server logging (not test noise); with `capture_io` in the live test it is suppressed there.
- Pre-existing `scripts/` untracked directory left untouched (not part of this task).
- `duration_s` uses the monotonic clock delta rounded to 3 decimals, matching `Metrics#token`'s elapsed convention.
- No blocking issues.

## Blocking questions

None.