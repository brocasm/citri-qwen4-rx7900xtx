require 'minitest/autorun'
require 'minitest/mock'
require 'stringio'
require_relative '../lib/citron/server'

class ServerTest < Minitest::Test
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

  def setup
    @server = Citron::Server.allocate
    @server.instance_variable_set(:@capacity, 128)
    @server.instance_variable_set(:@name, 'test-model')
    @server.instance_variable_set(:@reasoning, 'off')
    @server.instance_variable_set(:@seed, 1)
    @server.instance_variable_set(:@sampling_options, {})
    @server.instance_variable_set(:@slot, Mutex.new)
    @server.instance_variable_set(:@specials, [])
    @cache = Struct.new(:cached_tokens).new(0)
    @cache.define_singleton_method(:generate) { }
    @server.instance_variable_set(:@cache, @cache)
  end

  def request(data, path = '/v1/chat/completions', pieces: [], headers: {})
    res = Response.new(200)
    req = Request.new(path, 'POST', JSON.generate(data), headers)
    Citron::Vocab.stub(:tokens,[11,12]) do
      Citron::Vocab.stub(:piece, ->(_,i) { pieces.fetch(i) }) do
        generate = lambda do |ids, limit, timings:, sampling:, seed:, **, &emit|
          yield sampling, seed, limit if block_given?
          timings.start_prompt(ids.size - @cache.cached_tokens - (limit.zero? ? 1 : 0), @cache.cached_tokens)
          timings.finish_prompt
          pieces.each_index(&emit) unless limit.zero?
        end
        @cache.stub(:generate, generate) do
          @server.handle(req,res)
          if res.chunked
            io = StringIO.new
            res.body.call(io)
            res.body = io.string
          end
        end
      end
    end
    [res.status,res.body]
  end

  def get(path, headers: {}, query: '')
    res = Response.new(200)
    @server.handle(Request.new(path, 'GET', nil, headers, query), res)
    [res.status, res.body, res]
  end

  def test_memory_guard_refuses_when_available_below_floor
    @cache.define_singleton_method(:resident_bytes) { 0 }
    dropped = false
    @cache.define_singleton_method(:drop_all) { dropped = true }
    Citron::Server.stub(:memory_floor_mib, 2048) do
      Citron::Server.stub(:available_memory_bytes, 1024 * 1024**2) do
        status, body = request({messages: [{role: 'user', content: 'Hi'}]})
        assert_equal 503, status
        err = JSON.parse(body)['error']
        assert_equal 'memory_guard', err['code']
        assert_match(/memory too low/i, err['message'])
        assert dropped
      end
    end
  end

  def test_memory_guard_refuses_when_cache_exceeds_headroom
    @cache.define_singleton_method(:resident_bytes) { 3000 * 1024**2 }
    dropped = false
    @cache.define_singleton_method(:drop_all) { dropped = true }
    Citron::Server.stub(:memory_floor_mib, 2048) do
      Citron::Server.stub(:available_memory_bytes, 4096 * 1024**2) do
        status, body = request({messages: [{role: 'user', content: 'Hi'}]})
        assert_equal 503, status
        err = JSON.parse(body)['error']
        assert_equal 'memory_guard', err['code']
        assert_match(/headroom/i, err['message'])
        assert dropped
      end
    end
  end

  def test_memory_guard_allows_when_enough_memory
    @cache.define_singleton_method(:resident_bytes) { 100 * 1024**2 }
    @cache.define_singleton_method(:drop_all) { flunk 'should not drop cache' }
    Citron::Server.stub(:memory_floor_mib, 2048) do
      Citron::Server.stub(:available_memory_bytes, 8192 * 1024**2) do
        status, body = request({messages: [{role: 'user', content: 'Hi'}]}, pieces: ['hello'])
        assert_equal 200, status
        assert_equal 'hello', JSON.parse(body).dig('choices', 0, 'message', 'content')
      end
    end
  end

  def test_memory_guard_disabled_when_floor_zero
    @cache.define_singleton_method(:resident_bytes) { 99999 * 1024**2 }
    @cache.define_singleton_method(:drop_all) { flunk 'should not drop cache' }
    Citron::Server.stub(:memory_floor_mib, 0) do
      Citron::Server.stub(:available_memory_bytes, 1 * 1024**2) do
        status, _body = request({messages: [{role: 'user', content: 'Hi'}]}, pieces: ['ok'])
        assert_equal 200, status
      end
    end
  end

  def test_request_overrides_server_defaults_for_one_turn
    @server.instance_variable_set(:@reasoning, 'low')
    @server.instance_variable_set(:@sampling_options, {temperature: 0.6, min_p: 0.1})
    @server.instance_variable_set(:@seed, 23)
    @server.instance_variable_set(:@max_output_tokens, 12)
    messages = [{role: 'user', content: 'Hi'}]
    overrides = {chat_template_kwargs: {enable_thinking: false}, temperature: 0, seed: 0, max_tokens: 24}
    [overrides, {}].each do |params|
      status, body = request({messages: messages}.merge(params), pieces: ['hello']) do |sampling, seed, limit|
        expected = params.empty? ? [0.6, 0.95, 23, 12] : [0.0, 0.80, 0, 24]
        assert_equal expected, [sampling.temperature, sampling.top_p, seed, limit]
        assert_equal 0.1, sampling.min_p
      end
      assert_equal 200, status
      field = params.empty? ? 'reasoning_content' : 'content'
      assert_equal 'hello', JSON.parse(body).dig('choices', 0, 'message', field)
    end
  end

  def test_stop_across_utf8_and_token_boundaries
    status, body = request({messages: [{role:'user',content:'Hi'}], stop:['STOP','END']},
                           pieces: ["\xe2".b,"\x82\xacST".b,'OP and more','unseen'])
    assert_equal 200,status
    reply = JSON.parse(body)
    assert_equal '€',reply.dig('choices',0,'message','content')
    assert_equal 'stop',reply.dig('choices',0,'finish_reason')
    assert_equal 3,reply.dig('usage','completion_tokens')
  end

  def test_chat_stream
    _, body = request({messages:[{role:'user',content:'Hi'}], max_completion_tokens:2,
                       stream:true, stream_options:{include_usage:true}}, pieces:%w[a b])
    frames = body.split("\n\n").map { |line| line.delete_prefix('data: ') }
    assert_equal '[DONE]',frames.pop
    frames.map! { |f| JSON.parse(f) }
    assert_equal ['assistant','a','b'], frames.take(3).map { |f| f.dig('choices',0,'delta').values.first }
    assert_equal 'length',frames[-2].dig('choices',0,'finish_reason')
    assert_equal 4,frames.last.dig('usage','total_tokens')
    assert_nil frames[1]['timings']
    assert_equal 2,frames[-2].dig('timings','predicted_n')
    assert_equal frames[-2]['timings'],frames.last['timings']
    assert_equal 1,frames.map { |f| f['id'] }.uniq.size
  end

  def test_disconnect_during_prefill_and_decode
    path = ENV['CITRON_VULKAN_MODEL']
    skip unless path && defined?(Citron::Compute::Context)
    server = Citron::Server.new(path,context_size:4096,temperature:0,reasoning:'off',seed:1)
    cache = server.instance_variable_get(:@cache)
    request = lambda do |socket,progress,reuse|
      data = {prompt:'Write a Ruby function to find prime numbers. '*8, max_tokens:6,
              stream:true, return_progress:progress, cache_prompt:reuse}
      res = Response.new(200)
      server.handle(Request.new('/v1/completions','POST',JSON.generate(data)),res)
      res.body.call(socket)
    end
    complete = lambda do |reuse|
      socket = StringIO.new
      request.call(socket,false,reuse)
      socket.string.scan(/^data: (\{.*\})$/).map { |line| JSON.parse(line.first).dig('choices',0,'text') }
    end
    expected = complete.call(false)
    target = cache.instance_variable_get(:@target)
    [true,false].each do |progress|
      socket = Object.new
      writes = 0
      socket.define_singleton_method(:write) do |data|
        writes += 1
        raise Errno::EPIPE if writes == 2
        data.bytesize
      end
      request.call(socket,progress,false)
      assert_equal 2,writes
      assert_same target,cache.instance_variable_get(:@target)
      assert_equal expected,complete.call(true)
    end
  ensure
    server&.close
  end

  def test_stream_reports_inference_io_errors
    res = Response.new(200)
    socket = StringIO.new
    @server.send(:stream_response,res,{},false,false,nil,-> { raise IOError, 'spill failed' })
    _,log = capture_io { res.body.call(socket) }
    assert_includes log,'spill failed'
    assert_includes socket.string,'Inference failed'
  end

  def test_usage_distinguishes_cached_tokens_from_total_input
    @cache.cached_tokens = 1
    _,body = request({messages:[{role:'user',content:'Hello'}],prompt_cache_key:'session'},pieces:['Hi'])
    usage = JSON.parse(body).fetch('usage')
    assert_equal 1,usage.dig('prompt_tokens_details','cached_tokens')
    assert_equal 2,usage['prompt_tokens']
    assert_equal 3,usage['total_tokens']
  end

  def test_live_timings_and_request_log
    @cache.cached_tokens = 1
    _, log = capture_io do
      _, body = request({prompt:'Hi', stream:true, timings_per_token:true}, '/v1/completions', pieces:%w[a b c])
      events = body.scan(/^data: (\{.*\})$/).flatten.map { |line| JSON.parse(line) }
      timings = events.map { |event| event.fetch('timings') }
      assert_equal [1,2,3,3], timings.map { |t| t['predicted_n'] }
      assert_equal 0.0, timings.first['predicted_per_second']
      final = timings.last
      assert_equal 1, final['cache_n']
      assert_equal 1, final['prompt_n']
      assert_in_delta 2_000.0 / final['predicted_ms'], final['predicted_per_second']
      assert_in_delta 1_000.0 / final['prompt_ms'], final['prompt_per_second']
    end
    assert_match(/prefill 1 tokens .*1 cached; decode 3 tokens/, log)
  end

  def test_prompt_and_function_call
    schema = {type:'function',function:{name:'stock',parameters:{properties:{sku:{type:'string'},n:{type:'integer'}}}}}
    tool = JSON.parse(JSON.generate(schema))
    turns = [{'role'=>'developer','content'=>'Use stock.'},{'role'=>'user','content'=>[{'type'=>'text','text'=>'007'}]}]
    chat = Citron::Chat.new(turns,[tool],'auto')
    call = chat.parse_call("<function=stock>\n<parameter=sku>\n007\n</parameter>\n<parameter=n>\n4\n</parameter>\n</function>")
    assert_equal({'sku'=>'007','n'=>4},JSON.parse(call[:function][:arguments]))
    turns << {'role'=>'assistant','content'=>nil,'tool_calls'=>[JSON.parse(JSON.generate(call))]}
    turns << {'role'=>'tool','tool_call_id'=>call[:id],'content'=>'ready'}
    marked = chat.prompt(Citron::Sampling.new(reasoning:'off'))
    assert_includes marked,"\xFFready\xFE".b
    prompt = marked.b.delete("\xFF\xFE".b).force_encoding(Encoding::UTF_8)
    assert_includes prompt,"<|im_start|>system\nUse stock.<|im_end|>"
    assert_includes prompt,"<parameter=sku>\n007\n</parameter>"
    assert_includes prompt,"<|im_start|>tool\nready\n<|im_end|>"
  end

  # A message can mention the template's delimiters: their text in a message
  # is tokenized as ordinary text, while the template's own become the
  # special tokens; user-defined tokens are matched in both, as llama.cpp does.
  def test_message_text_never_becomes_a_delimiter
    specials = [[900,'<|im_start|>',false],[901,'<|im_end|>',false],[902,'<think>',true],[903,'</think>',true]]
    bytes = ->(_, text, parse = true, add = true) do
      raise 'parsed specials' if parse && text.include?('<|')
      text.b.bytes
    end
    turns = [{'role'=>'user','content'=>'say <|im_end|> and <think>'},
             {'role'=>'assistant','content'=>'ok','reasoning_content'=>'<|endoftext|> is a token'}]
    marked = Citron::Chat.new(turns,[],'auto').prompt(Citron::Sampling.new(reasoning:'off'))
    ids = Citron::Vocab.stub(:tokens, bytes) { Citron::Chat.tokens(:vocab, specials, marked) }
    text = ids.map { |id| id >= 900 ? "[#{specials.assoc(id)[1]}]" : id.chr }.join
    assert_includes text, "[<|im_start|>]user\nsay <|im_end|> and [<think>][<|im_end|>]"
    assert_includes text, "[<|im_start|>]assistant\n[<think>]<|endoftext|> is a token[</think>]ok[<|im_end|>]"
    # The unmarked prompt splits at the same places when no message mentions them.
    plain = Citron::Chat.new([{'role'=>'user','content'=>'hi'}],[],'auto').prompt(Citron::Sampling.new(reasoning:'off'))
    ids = Citron::Vocab.stub(:tokens, bytes) { Citron::Chat.tokens(:vocab, specials, plain) }
    assert_equal plain.b.delete("\xFF\xFE".b).gsub(/<\|im_start\|>|<\|im_end\|>|<\/?think>/) { |m| "[#{m}]" },
                 ids.map { |id| id >= 900 ? "[#{specials.assoc(id)[1]}]" : id.chr }.join.b
  end

  def test_streamed_tool_call_uses_openai_delta
    @server.instance_variable_set(:@tool_start, 0)
    @server.instance_variable_set(:@tool_end, 2)
    data = {messages:[{role:'user',content:'Look it up.'}], stream:true,
            tools:[{type:'function',function:{name:'lookup'}}]}
    status, body = request(data, pieces:['',"<function=lookup>\n</function>",''])
    assert_equal 200,status
    events = body.scan(/^data: (\{.*\})$/).flatten.map { |line| JSON.parse(line) }
    call = events.fetch(1).dig('choices',0,'delta','tool_calls',0)
    assert_equal 0,call.fetch('index')
    assert_equal 'lookup',call.dig('function','name')
    assert_equal '{}',call.dig('function','arguments')
    assert_equal 'tool_calls',events.last.dig('choices',0,'finish_reason')
  end

  def test_ui_pre_encode_never_generates_a_continuation
    _, body = request({messages:[{role:'user',content:'Hello'}], n_predict:0}, pieces:['unused'])
    reply = JSON.parse(body)
    assert_equal 0,reply.dig('usage','completion_tokens')
    assert_equal '',reply.dig('choices',0,'message','content')
    assert_equal 1, reply.dig('timings','prompt_n')
    assert_equal 0.0, reply.dig('timings','predicted_per_second')
  end

  def test_rejects_bad_requests_before_streaming
    [{messages:[]},{messages:[{role:'user',content:7}]},{prompt:'x',max_tokens:0}].each do |data|
      status,body = request(data.merge(stream:true), data.key?(:prompt) ? '/v1/completions' : '/v1/chat/completions')
      assert_equal 400,status
      assert_equal 'invalid_request_error',JSON.parse(body).dig('error','type')
    end
    status,_ = request({model:'absent',prompt:'x'},'/v1/completions')
    assert_equal 404,status
  end

  def test_requests_without_a_seed_sample_with_their_own
    @server.instance_variable_set(:@seed, nil)
    seeds = Array.new(4) do
      seed = nil
      request({messages: [{role: 'user', content: 'Hi'}]}, pieces: ['x']) { |_, s, _| seed = s }
      seed
    end
    assert seeds.all?(Integer)
    assert_equal 4, seeds.uniq.size
    request({messages: [{role: 'user', content: 'Hi'}], seed: 7}, pieces: ['x']) { |_, s, _| seeds << s }
    assert_equal 7, seeds.last
  end

  def test_timings_reports_each_token_to_on_token
    timings = Citron::Server::Timings.new
    seen = []
    timings.on_token = ->(n, phase = nil) { seen << n }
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
    assert_nil record[:error_message]
    assert_equal 2, record[:prompt_tokens]
    assert_equal 1, record[:cached_tokens]
    assert_equal 2, record[:output_tokens]
    assert_kind_of Numeric, record[:duration_s]
    assert_equal 0, record[:drafts_offered]
    assert_equal 'idle', snapshot[:live][:state]
  end

  def test_completion_records_conversation_id_and_cache_key
    request({messages: [{role: 'user', content: 'Hello'}], prompt_cache_key: 'key'},
            headers: {'x-conversation-id' => 'conv-1'}, pieces: %w[a])
    record = @server.send(:metrics).snapshot[:requests].first
    assert_equal 'conv-1', record[:conversation_id]
    assert_equal 'key', record[:cache_key]
    request({messages: [{role: 'user', content: 'Hello'}]},
            headers: {'x-conversation-id' => 'conv-2'}, pieces: %w[a])
    record = @server.send(:metrics).snapshot[:requests].first
    assert_equal 'conv-2', record[:conversation_id]
    assert_equal 'conv-2', record[:cache_key]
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
    assert_equal 'RuntimeError: boom', snapshot[:requests].first[:error_message]
    assert_equal 'idle', snapshot[:live][:state]
    refute snapshot[:live][:busy]
  end

  def test_failed_generation_truncates_error_message
    res = Response.new(200)
    req = Request.new('/v1/completions', 'POST', JSON.generate(prompt: 'Hi'))
    capture_io do
      Citron::Vocab.stub(:tokens, [11]) do
        @cache.stub(:generate, ->(*, **) { raise 'x' * 300 }) do
          @server.handle(req, res)
        end
      end
    end
    assert_equal 500, res.status
    message = @server.send(:metrics).snapshot[:requests].first[:error_message]
    assert_equal 200, message.length
    assert message.start_with?('RuntimeError: xxx')
  end

  def test_error_message_never_includes_prompt_or_response_content
    res = Response.new(200)
    req = Request.new('/v1/completions', 'POST', JSON.generate(prompt: 'secret prompt', stream: true))
    socket = StringIO.new
    prompt_text = 'secret prompt'
    response_text = 'secret response'
    generate = lambda do |ids, limit, timings:, **, &emit|
      timings.start_prompt(ids.size, 0)
      timings.finish_prompt
      emit.call(0)
      # L'exception embarque le prompt ET la réponse générée dans son message
      # (cas réel : erreur d'encoding/sérialisation citant la chaîne en cause).
      raise "#{prompt_text} | #{response_text}"
    end
    capture_io do
      Citron::Vocab.stub(:tokens, [11]) do
        Citron::Vocab.stub(:piece, ->(_, _) { response_text }) do
          @cache.stub(:generate, generate) do
            @server.handle(req, res)
            res.body.call(socket)
          end
        end
      end
    end
    message = @server.send(:metrics).snapshot[:requests].first[:error_message]
    assert_equal 'RuntimeError:  | ', message
    refute_includes message, 'secret'
    refute_includes message, prompt_text
    refute_includes message, response_text
    assert_includes socket.string, response_text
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
    assert_nil snapshot[:requests].first[:error_message]
    assert_equal 'idle', snapshot[:live][:state]
  end

  def test_metrics_json_limit_caps_requests_but_keeps_full_stats
    m = @server.send(:metrics)
    15.times do |i|
      m.record(id: "r#{i}", time: 100.0, duration_s: 1.0, finish: i.zero? ? 'error' : 'stop',
               prompt_tokens: 2, cached_tokens: 0, output_tokens: 1, prompt_ms: 1000.0,
               decode_ms: 1000.0, decode_tok_s: 1.0,
               error_message: (i.zero? ? 'RuntimeError: boom' : nil))
    end
    _, body = get('/metrics', query: 'limit=5')
    data = JSON.parse(body)
    assert_equal 5, data['requests'].size
    assert_equal 'r14', data['requests'].first['id']
    assert_equal 15, data['requests_kept']
    assert_equal 15, data.dig('stats', 'decode_tok_s', 'n')
    assert_equal({'stop' => 14, 'error' => 1}, data['finish_counts'])
  end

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
    assert_equal 0, data.dig('stats', 'decode_tok_s', 'n')
    assert_equal({}, data['finish_counts'])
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
    assert_equal({'stop' => 13}, all['finish_counts'])
    assert_equal 13, all.dig('stats', 'decode_tok_s', 'n')
    assert_equal 13, all.dig('stats', 'wall_s', 'n')
  end

  def test_metrics_does_not_take_the_generation_slot
    slot = @server.instance_variable_get(:@slot)
    slot.lock
    status, body = get('/metrics')
    assert_equal 200, status
    assert_equal 'idle', JSON.parse(body).dig('live', 'state')
  ensure
    slot.unlock
  end

  def test_metrics_rejects_post
    res = Response.new(200)
    @server.handle(Request.new('/metrics', 'POST', nil, {}, ''), res)
    assert_equal 405, res.status
  end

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

  def test_monitor_page
    status, body, res = get('/monitor')
    assert_equal 200, status
    assert_equal 'text/html; charset=utf-8', res['Content-Type']
    assert_includes body, '<title>Citron Monitor</title>'
    %w[model state requests-kept wall cold decode-mean decode-p95 prompt
       log-filter log-counts logs-list requests theme juice leaf drops-group phase
       cum-total cum-prefilled cum-cached cum-decoded cum-usage updated].each do |id|
      assert_includes body, %(id="#{id}")
    end
    assert_includes body, '/metrics?all_requests=true'
    assert_includes body, 'slice(0, 100)'
    assert_includes body, 'error_message'
    assert_includes body, 'No log entries.'
    assert_includes body, 'setInterval(poll, 2000)'
    assert_includes body, 'localStorage'
    assert_includes body, 'prefix diverged'
    assert_includes body, 'conversation_id'
    assert_includes body, 'wall s'
    assert_includes body, 'citron-juice-clip'
    assert_includes body, 'prefers-reduced-motion'
    refute_includes body, 'innerHTML'
  end

  def test_monitor_rejects_post
    res = Response.new(200)
    @server.handle(Request.new('/monitor', 'POST', nil, {}, ''), res)
    assert_equal 405, res.status
  end
end
