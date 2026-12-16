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
    assert_equal({requests: 1, rejected: 0, prompt_tokens: 10, cached_tokens: 4, output_tokens: 2,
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

  def test_snapshot_records_are_isolated_from_history
    m = Citron::Metrics.new
    record(m)
    first = m.snapshot[:requests].first
    first[:finish] = 'mutated'
    assert_equal 'stop', m.snapshot[:requests].first[:finish]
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
    assert_equal 11, text.scan(/^# TYPE /).size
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

  def test_rejected_requests_are_counted
    m = Citron::Metrics.new
    record(m, finish: 'rejected', output_tokens: 0)
    snapshot = m.snapshot
    assert_equal 1, snapshot[:totals][:requests]
    assert_equal 'rejected', snapshot[:requests].last[:finish]
    text = m.prometheus
    assert_includes text, "# TYPE citron:requests_rejected_total counter\n"
    assert_includes text, "citron:requests_rejected_total 1\n"
  end
end
