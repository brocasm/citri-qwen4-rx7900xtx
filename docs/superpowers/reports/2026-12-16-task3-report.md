# Task 3 Report — Exception-safe generation recording (errors, disconnects, rejected requests)

**Status:** DONE
**Branch:** `metrics`
**Commit:** `2a8e091` — "Record failed and disconnected generations as error metrics"

## What was implemented

### `lib/citron/server.rb`

1. **Replaced the `generate` proc in `completion`** with the full `begin`/`rescue`/`ensure` version from the plan (Task 2 code had no `ensure`, so this is a replacement, not an augmentation):
   - `usage = stats = nil` and `finish = 'error'` initialized before `@slot.synchronize`.
   - `begin`: unchanged success path (`started_at`, monotonic `started`, `metrics.begin_generation`, `on_token` hook, `run_completion`, `timings.to_h`, `warn`), then `finish = reason` and `[reason, usage, stats]`.
   - `rescue Errno::EPIPE, Errno::ECONNRESET, IOError`: sets the shared `disconnect_flag[:disconnected] = true` and re-raises (see deviation note below).
   - `ensure`: `stats ||= (timings.to_h rescue nil)` (covers failure before `start_prompt`; the inline `rescue nil` never masks the original error), `metrics.end_generation`, then `metrics.record` with all fields defensive:
     - `finish: disconnect_flag[:disconnected] ? 'disconnect' : finish`
     - `prompt_tokens: usage ? usage[:prompt_tokens] : ids.size`
     - `cached_tokens: usage ? (usage.dig(:prompt_tokens_details, :cached_tokens) || 0) : (stats ? stats[:cache_n] : 0)` — defensive `|| 0` per the Task 2 review note.
     - `output_tokens`, `prompt_ms`, `decode_ms`, `decode_tok_s`, `drafts_offered`, `drafts_accepted` all `stats ? ... : 0/0.0` guarded.
   - Live state always returns to `idle` because `end_generation` runs in `ensure`.
2. **Disconnect detection**: a shared flag `disconnect_flag = {disconnected: false}` in `completion`, passed to `stream_response` (new optional trailing parameter, `nil` default so the method stays backward-compatible) and closed over by the `generate` proc.
3. **Nothing added before the `generate` proc**: all pre-generation validations (`ArgumentError`, 404, 415, 405) still fail in `handle`'s rescues and record nothing.

### `test/server_test.rb`

Added the three plan tests verbatim before the final `end` of `ServerTest`:
- `test_rejected_request_is_not_recorded` (400 on empty messages; totals/history/requests_kept all zero)
- `test_failed_generation_is_recorded_as_error` (500; `finish: 'error'`; live `idle`, not busy)
- `test_stream_disconnect_is_recorded` (`finish: 'disconnect'`; live `idle`)

## Deviation from the plan (with reason)

The plan's Step 3 said to set the disconnect flag "in `stream_response`'s rescue" (or use a shared closure). Instrumentation showed that with a stub socket raising `Errno::EPIPE` from `write`, the EPIPE unwinds **inside** `generate` (through `run_completion` → emit → `chunk` → `socket.write`), so `stream_response`'s method-level rescue never runs and `finish` stayed `'error'`.

Fix: the `generate` proc itself rescues `Errno::EPIPE, Errno::ECONNRESET, IOError`, sets the shared flag, and re-raises. `stream_response`'s rescue additionally sets the flag as a fallback (`disconnect_flag&.merge!`) for disconnects that surface outside `generate` (e.g. on the final `socket.write("data: [DONE]")`). This matches the plan's intent ("shared closure") and the Review Focus ("le handler ne plante pas, live idle"); the observable behavior is exactly what the plan's tests assert.

Also note: a plain local `disconnected = false` in `completion` cannot be mutated from the nested `res.body` proc (Ruby method parameters / nested scope semantics), so the shared-mutable-object form (`{disconnected: false}` hash) is required — this is the "shared closure" option the plan explicitly allows.

## TDD Evidence

**RED** — `ruby -rminitest/mock test/server_test.rb -n '/rejected_request|failed_generation|stream_disconnect/'`:
```
F.F
1) Failure: ServerTest#test_stream_disconnect_is_recorded [test/server_test.rb:317]: Expected: 1, Actual: 0
2) Failure: ServerTest#test_failed_generation_is_recorded_as_error [test/server_test.rb:290]: Expected: 1, Actual: 0
3 runs, 8 assertions, 2 failures, 0 errors, 0 skips
```
Expected: `test_rejected_request_is_not_recorded` passed already (no recording path existed); the error and disconnect generations were not recorded — exactly the gap Task 3 fills.

**GREEN** — `ruby -rminitest/mock test/server_test.rb -n '/rejected_request|failed_generation|stream_disconnect|completion_records|live_tracks/'`:
```
5 runs, 31 assertions, 0 failures, 0 errors, 0 skips
```

**Full suites** (before commit):
- `ruby -rminitest/mock test/server_test.rb` → `17 runs, 96 assertions, 0 failures, 0 errors, 0 skips`
- `ruby test/metrics_test.rb` → `8 runs, 95 assertions, 0 failures, 0 errors, 0 skips`

## Environment caveat (confirmed)

Minitest 6.1.0 is installed and `Object#stub` is unavailable without `-rminitest/mock`; all server test runs used `ruby -rminitest/mock test/server_test.rb` per the plan's Global Constraints note. No server-side dependency added.

## Files changed

- `lib/citron/server.rb` (generate proc `begin`/`rescue`/`ensure`, shared `disconnect_flag`, `stream_response` trailing parameter + fallback flag set)
- `test/server_test.rb` (3 new tests, verbatim from plan)

## Self-review findings

- Completeness: all three Review Focus items for Task 3 covered by tests; rejected requests record nothing; live state always returns to `idle` via `ensure`.
- Quality: `disconnect_flag&.merge!` in `stream_response` is defensive/redundant with the proc's rescue but harmless and covers post-generation disconnects; kept intentionally with a comment.
- Discipline: no changes outside the task scope; `stream_response`'s new parameter defaults to `nil` so no other caller breaks (only one caller exists, in `completion`).
- Test output is pristine except the pre-existing `citron ... prefill/decode` warn lines from the success path (same as Task 2, expected).

## Issues / concerns

None blocking. One note for future tasks: the `warn` format line runs only on the success path; on error/disconnect no per-request log line is emitted — acceptable per the plan (metrics are the record).