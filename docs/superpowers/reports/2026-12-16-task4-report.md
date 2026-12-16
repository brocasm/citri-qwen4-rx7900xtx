# Task 4 Report: Route `GET /metrics` JSON et montage WEBrick

## Status: DONE

## What I implemented

- `test/server_test.rb`:
  - Extended the test harness per the plan: `Request` struct gained `headers` and `query_string` fields (with a `[]` reader defaulting `content-type` to `application/json`); `Response` struct gained a `[]` reader for headers alongside the existing `[]=` writer.
  - Added a `get(path, headers: {}, query: '')` helper after the `request` helper.
  - Added the four tests verbatim from the plan: `test_metrics_json_defaults`, `test_metrics_json_all_requests`, `test_metrics_does_not_take_the_generation_slot`, `test_metrics_rejects_post`.
- `lib/citron/server.rb`:
  - `handle` now parses query params: `params = WEBrick::HTTPUtils.parse_query(req.query_string.to_s)`.
  - New `/metrics` branch in the `case route`: 405 for non-GET/HEAD, then `metrics_json(all_requests: params['all_requests'] == 'true')`.
  - New private `metrics_json(all_requests:)` merging engine info, snapshot, totals (with `created: @created`), and `time: Time.now.to_f`.
  - `http` mounts `/metrics` in addition to the existing prefixes.

## TDD Evidence

- RED: `RUBYOPT=-rminitest/mock ruby test/server_test.rb -n '/metrics_json|metrics_does_not_take|metrics_rejects/'` → `4 runs, 3 assertions, 3 failures, 1 errors` (404 Unknown endpoint for `/metrics`, as the plan expected).
- GREEN: same selector → `4 runs, 20 assertions, 0 failures, 0 errors, 0 skips`.
- Also: `RUBYOPT=-rminitest/mock ruby test/metrics_test.rb` → `8 runs, 95 assertions, 0 failures, 0 errors, 0 skips`.
- Full server suite: `RUBYOPT=-rminitest/mock ruby test/server_test.rb` → `21 runs, 116 assertions, 0 failures, 0 errors, 0 skips`. Output pristine, no warnings.

## Files changed

- `lib/citron/server.rb` (+13/-1)
- `test/server_test.rb` (+62/-2)

## Commit

- `6a816ae` Serve JSON metrics at GET /metrics

## Self-review findings / deviation from plan text

- The plan's Task 4 test `test_metrics_does_not_take_the_generation_slot` uses `@slot.lock` / `@slot.unlock` directly, but the test class stores the mutex on the server (`@server.instance_variable_set(:@slot, Mutex.new)`), not on the test instance — `@slot` is nil in `ServerTest`. I kept the plan's code but resolved the slot via `@server.instance_variable_get(:@slot)`, preserving the test's intent (lock the generation slot, verify `/metrics` still answers 200 with idle state). This is the only deviation from the verbatim plan text; without it the plan's own code raises `NoMethodError: undefined method 'unlock' for nil` in the RED run.
- `@images` and `@created` are nil in the allocated test server; `metrics_json` handles both nil-safely (`!@images.nil?`, `created: @created`), per the Global Constraints.