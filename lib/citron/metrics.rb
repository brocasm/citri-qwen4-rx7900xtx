# lib/citron/metrics.rb
module Citron
  # In-memory metrics state: bounded history of finished requests, cumulative
  # totals, and the live generation state. All reads/writes go through @lock;
  # consumers never touch /metrics through @slot.
  class Metrics
    HISTORY_LIMIT = 500
    SNAPSHOT_LIMIT = 12

    def initialize
      @lock = Mutex.new
      @history = []
      @totals = {requests: 0, rejected: 0, prompt_tokens: 0, cached_tokens: 0, output_tokens: 0,
                 prompt_ms: 0.0, decode_ms: 0.0, drafts_offered: 0, drafts_accepted: 0}
      @live = {state: 'idle', busy: false, elapsed_s: 0.0, prompt_tokens: 0, generated: 0, tok_s: 0.0}
      @started_at = nil
    end

    def begin_generation(prompt_tokens)
      @lock.synchronize do
        @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @live = {state: 'reading', busy: true, elapsed_s: 0.0,
                 prompt_tokens: prompt_tokens, generated: 0, tok_s: 0.0}
      end
      nil
    end

    def token(predicted_n)
      @lock.synchronize do
        elapsed = if @started_at
                    Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started_at
                  else
                    0.0
                  end
        elapsed = elapsed.round(3)
        tok_s = elapsed > 0 ? (predicted_n / elapsed).round(2) : 0.0
        @live = @live.merge(state: 'generating', generated: predicted_n,
                            elapsed_s: elapsed, tok_s: tok_s)
      end
      nil
    end

    def end_generation
      @lock.synchronize do
        @started_at = nil
        @live = {state: 'idle', busy: false, elapsed_s: 0.0, prompt_tokens: 0, generated: 0, tok_s: 0.0}
      end
      nil
    end

    def record(id:, time:, duration_s:, finish:, prompt_tokens:, cached_tokens:,
               output_tokens:, prompt_ms:, decode_ms:, decode_tok_s:,
               drafts_offered: 0, drafts_accepted: 0)
      @lock.synchronize do
        @totals[:requests] += 1
        @totals[:rejected] += 1 if finish == 'rejected'
        @totals[:prompt_tokens] += prompt_tokens
        @totals[:cached_tokens] += cached_tokens
        @totals[:output_tokens] += output_tokens
        @totals[:prompt_ms] += prompt_ms.to_f
        @totals[:decode_ms] += decode_ms.to_f
        @totals[:drafts_offered] += drafts_offered
        @totals[:drafts_accepted] += drafts_accepted
        @history << {id: id, time: time, duration_s: duration_s, finish: finish,
                     prompt_tokens: prompt_tokens, cached_tokens: cached_tokens,
                     output_tokens: output_tokens, prompt_ms: prompt_ms, decode_ms: decode_ms,
                     decode_tok_s: decode_tok_s, drafts_offered: drafts_offered,
                     drafts_accepted: drafts_accepted}
        @history.shift while @history.size > HISTORY_LIMIT
      end
      nil
    end

    def snapshot(all_requests: false)
      @lock.synchronize do
        requests = @history.map(&:dup)
        requests = requests.reverse
        requests = requests.first(SNAPSHOT_LIMIT) unless all_requests
        {
          live: @live.dup,
          requests: requests,
          requests_kept: @history.size,
          totals: @totals.dup,
        }
      end
    end

    def prometheus
      @lock.synchronize do
        totals = @totals
        busy = @live[:busy]
        read = totals[:prompt_tokens] - totals[:cached_tokens]
        prompt_tok_s = totals[:prompt_ms] > 0 ? (read / (totals[:prompt_ms] / 1000.0)).round(3) : 0
        decode_tok_s = totals[:decode_ms] > 0 ? (totals[:output_tokens] / (totals[:decode_ms] / 1000.0)).round(3) : 0

        lines = []
        add_counter(lines, 'llamacpp:prompt_tokens_total', 'Prompt tokens read', read)
        add_counter(lines, 'llamacpp:prompt_tokens_cached_total', 'Prompt tokens the conversation cache already held', totals[:cached_tokens])
        add_counter(lines, 'llamacpp:tokens_predicted_total', 'Tokens generated', totals[:output_tokens])
        add_gauge(lines, 'llamacpp:prompt_tokens_seconds', 'Average prompt read throughput in tokens/s', prompt_tok_s)
        add_gauge(lines, 'llamacpp:predicted_tokens_seconds', 'Average generation throughput in tokens/s', decode_tok_s)
        add_gauge(lines, 'llamacpp:requests_processing', 'Requests running', busy ? 1 : 0)
        add_counter(lines, 'citron:requests_total', 'Requests finished', totals[:requests])
        add_counter(lines, 'citron:requests_rejected_total', 'Requests refused by the memory guard', totals[:rejected])
        add_counter(lines, 'citron:drafts_offered_total', 'Speculative draft tokens offered', totals[:drafts_offered])
        add_counter(lines, 'citron:drafts_accepted_total', 'Speculative draft tokens accepted', totals[:drafts_accepted])
        add_gauge(lines, 'citron:model_loaded', '1 while the model is loaded', 1)
        lines.join
      end
    end

    private

    def add_counter(lines, name, help, value)
      lines << "# HELP #{name} #{help}\n# TYPE #{name} counter\n#{name} #{value}\n"
    end

    def add_gauge(lines, name, help, value)
      lines << "# HELP #{name} #{help}\n# TYPE #{name} gauge\n#{name} #{value}\n"
    end
  end
end