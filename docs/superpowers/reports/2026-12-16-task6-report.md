# Task 6 Report — Page HTML /monitor

**Status:** DONE

## What was implemented

1. **`lib/citron/monitor_page.rb` (new)** — `Citron::MonitorPage.monitor_page` returns a self-contained HTML5 heredoc (inline CSS, vanilla JS, no external assets):
   - `<title>Citron Monitor</title>` and exact ids `model`, `state`, `requests-kept`, `last-wall`, `decode-speed`, `requests`, `theme`.
   - Dark/light theme via CSS variables and `data-theme` on `<html>`; `#theme` button toggles and persists under localStorage key `citron-monitor-theme`.
   - JS `poll()` fetches `/metrics?all_requests=true` and updates: `model` (from `engine.model`), `state` with busy/idle styling (from `live.state`/`live.busy`), `requests-kept`, `last-wall` (`duration_s` of newest request or `—`), `decode-speed` (weighted mean `totals.output_tokens / (totals.decode_ms / 1000)` tok/s, `—` when `decode_ms <= 0`), and the `requests` table (id, time from epoch seconds, finish, prompt/cached/generated tokens, `decode_tok_s`, click-to-expand detail with `prompt_ms`, `decode_ms`, `duration_s`).
   - `poll();` then `setInterval(poll, 2000);`. Poll failures keep the previous snapshot. No prompt/response content displayed.
2. **`lib/citron/server.rb`** — `require_relative 'monitor_page'` at top; `/monitor` branch in `case route` (GET/HEAD guard → 405, `Content-Type: text/html; charset=utf-8`, `res.body = MonitorPage.monitor_page`); `/monitor` added to the mounted prefixes in `http` (`%w[/v1 /props /slots /health /tools /metrics /monitor]`).
3. **`test/server_test.rb`** — `test_monitor_page` and `test_monitor_rejects_post` added verbatim from the plan's Task 6 Step 1, before the final `end`.

## TDD Evidence

**RED:** `RUBYOPT=-rminitest/mock ruby test/server_test.rb -n '/monitor_page|monitor_rejects/'`
→ `2 runs, 2 assertions, 2 failures, 0 errors` — `Expected: 200 Actual: 404` and `Expected: 405 Actual: 404` (Unknown endpoint, exactly the failure the plan predicted).

**GREEN:** same command after implementation
→ `2 runs, 25 assertions, 0 failures, 0 errors, 0 skips`.

## Tests run

- `RUBYOPT=-rminitest/mock ruby test/server_test.rb -n '/monitor_page|monitor_rejects/'` → **2/2 passing** (plan's Task 6 selector).
- `RUBYOPT=-rminitest/mock ruby -w test/server_test.rb` (full suite) → **26 runs, 158 assertions, 0 failures, 0 errors**; output pristine (only the pre-existing `citron ... prefill/decode` log lines from the server's own `warn`).
- `ruby -w test/metrics_test.rb` → **8 runs, 95 assertions, 0 failures, 0 errors** (regression check; passes unchanged).

## Files changed

- `lib/citron/monitor_page.rb` (new, 133 lines)
- `lib/citron/server.rb` (+8/-1: require, route branch, mount prefix)
- `test/server_test.rb` (+19, tests verbatim from plan)

## Commit

`ac4a121` — "Add standalone HTML monitor page at GET /monitor" (branch `metrics`), exactly the three files listed in the plan's Step 5.

## Self-review findings

- Completeness: all plan requirements met — exact ids, title, theme mechanism + localStorage key, poll endpoint, interval, weighted decode-speed formula, `—` fallbacks, GET/HEAD-only 405 guard, mount in `http`. No prompt/response content anywhere on the page.
- The `handle` route branch mirrors the existing `/metrics` branch style (early `return` inside `case`).
- Concerns: none. Note the `ruby -w` full-suite run emits the server's normal generation log lines (pre-existing behavior from Task 2's `warn`, not a warning from this change).

## Notes

- Untracked `docs/superpowers/reports/` and `scripts/` directories remain in the worktree (outside this task's scope; the reports directory is tracked incrementally by the controller).
- Known environment caveat respected: server tests run with `RUBYOPT=-rminitest/mock` (Minitest 6.1 lacks `Object#stub`).