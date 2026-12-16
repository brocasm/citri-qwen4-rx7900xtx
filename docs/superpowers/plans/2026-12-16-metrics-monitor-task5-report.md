# Task 5 Report: Route Prometheus (`/metrics/prometheus`, `Accept`, `?format=prometheus`)

**Status:** DONE

## What was implemented

- `lib/citron/server.rb`:
  - Extended the `when '/metrics'` branch to `when '/metrics', '/metrics/prometheus'`.
  - Before `result = ...`, serve Prometheus text when `route == '/metrics/prometheus'` or `prometheus?(req, params)`, setting `Content-Type: text/plain; version=0.0.4; charset=utf-8` and `res.body = metrics.prometheus` (early `return`, so no JSON body is produced).
  - Added private method `prometheus?(req, params)`: Prometheus when `params['format'] == 'prometheus'` or Accept (downcased) includes `text/plain` or `openmetrics`.
- `test/server_test.rb`: added `seed_metrics_request` helper and 3 tests verbatim from the plan's Task 5 Step 1.

Route reachability: `mount_proc('/metrics')` in `Server#http` prefix-matches, so `/metrics/prometheus` reaches `handle` without a mount change (plan deliberately does not modify `http` in this task).

## TDD Evidence

**RED** — `RUBYOPT=-rminitest/mock ruby test/server_test.rb -n '/prometheus_route|prometheus_via|accept_json/'` (before implementation):

```
3 runs, 5 assertions, 2 failures, 0 errors, 0 skips
ServerTest#test_metrics_prometheus_route: Expected 200, Actual 404  (Unknown endpoint)
ServerTest#test_metrics_prometheus_via_accept_and_format: expected Prometheus text, got JSON body
```

Exactly the failures the plan predicts (Step 2).

**GREEN** — after implementation, plan's Task 5 Step 4 selector:

```
RUBYOPT=-rminitest/mock ruby test/server_test.rb -n '/prometheus_route|prometheus_via|accept_json|metrics_json|metrics_does_not_take|metrics_rejects/'
7 runs, 37 assertions, 0 failures, 0 errors, 0 skips
```

**Full suite** (run once before committing): `RUBYOPT=-rminitest/mock ruby test/server_test.rb` → `24 runs, 133 assertions, 0 failures, 0 errors, 0 skips`. (Server `warn` lines about prefill/decode appear during the run; they come from pre-existing error-path tests, not new code.)

## Files changed

- `lib/citron/server.rb`
- `test/server_test.rb`

## Commit

- `437c701` Serve Prometheus text at /metrics/prometheus and via Accept/format (branch `metrics`)

## Self-review findings

- Implementation matches the plan's code blocks exactly; tests are verbatim.
- The 405 guard stays before the Prometheus branch, so `POST /metrics/prometheus` returns 405 (correct).
- Prometheus path reads `metrics` only (never `@slot`), satisfying the global constraint.
- No stray whitespace; formatting matches surrounding code.
- No blocking questions.