# frozen_string_literal: true

require 'test_helper'
require 'stringio'

class TestToolBridge < Minitest::Test
  Bridge = RubyLLM::Providers::ClaudeCode::ToolBridge
  Rpc    = Bridge::Rpc
  Http   = Bridge::Http

  class Echo < RubyLLM::Tool
    description 'Echoes its text'
    parameter :text, description: 'what to echo'

    def name = 'echo'
    def execute(text:) = "echo: #{text}"
  end

  # Records the thread and timing of each call, to check calls never overlap.
  class Slow < RubyLLM::Tool
    description 'Sleeps briefly'

    def initialize(log)
      super()
      @log = log
    end

    def name = 'slow'

    def execute
      @log << [:start, Time.now.to_f]
      sleep 0.05
      @log << [:finish, Time.now.to_f]
      'slept'
    end
  end

  class Failing < RubyLLM::Tool
    description 'Fails'
    def name = 'failing'
    def execute = raise('broken')
  end

  def rpc(tools = { 'echo' => Echo.new }) = Rpc.new(tools)

  def call_message(name, arguments = {}, id: 1)
    { 'jsonrpc' => '2.0', 'id' => id, 'method' => 'tools/call',
      'params' => { 'name' => name, 'arguments' => arguments } }
  end

  def with_bridge(tools = [Echo.new])
    bridge = Bridge.start(tools, isolate: true)
    yield bridge, server_of(bridge)
  ensure
    bridge&.stop
  end

  # The mcpServers entry as the CLI reads it (string keys).
  def server_of(bridge) = JSON.parse(JSON.generate(bridge.mcp_config))['mcpServers']['tools']

  def echoed(reply) = reply.dig('result', 'content', 0, 'text')

  # --- JSON-RPC -------------------------------------------------------------------

  def test_initialize_answers_the_asked_protocol_or_the_newest
    reply = rpc.handle({ 'jsonrpc' => '2.0', 'id' => 1, 'method' => 'initialize',
                         'params' => { 'protocolVersion' => '2025-03-26' } })

    assert_equal '2025-03-26', reply.dig(:result, :protocolVersion)
    assert_equal({ listChanged: false }, reply.dig(:result, :capabilities, :tools))
    newest = rpc.handle({ 'jsonrpc' => '2.0', 'id' => 2, 'method' => 'initialize', 'params' => {} })

    assert_equal Rpc::PROTOCOLS.first, newest.dig(:result, :protocolVersion)
  end

  def test_tools_list_describes_each_tool_with_its_schema
    tool = rpc.listing[:tools].first

    assert_equal 'echo', tool[:name]
    assert_equal 'Echoes its text', tool[:description]
    assert_includes tool[:inputSchema].to_s, 'text'
  end

  def test_tools_call_runs_the_tool
    result = rpc.handle(call_message('echo', { 'text' => 'hi' }))[:result]

    assert_equal [{ type: 'text', text: 'echo: hi' }], result[:content]
    refute result[:isError]
  end

  def test_a_failing_tool_is_a_result_with_is_error
    result = rpc({ 'failing' => Failing.new }).handle(call_message('failing'))[:result]

    assert result[:isError]
    assert_equal 'RuntimeError: broken', result[:content].first[:text]
  end

  def test_invalid_arguments_come_back_as_a_tool_error
    result = rpc.handle(call_message('echo', {}))[:result]

    assert result[:isError]
    assert_match(/Invalid tool arguments/, result[:content].first[:text])
  end

  def test_unknown_tool_and_method_are_json_rpc_errors
    assert_equal Rpc::INVALID_PARAM, rpc.handle(call_message('nope')).dig(:error, :code)
    assert_equal Rpc::NO_METHOD, rpc.handle({ 'jsonrpc' => '2.0', 'id' => 3, 'method' => 'resources/list' })
                                    .dig(:error, :code)
  end

  def test_notifications_get_no_reply_and_batches_a_list
    assert_nil rpc.handle_body(JSON.generate({ jsonrpc: '2.0', method: 'notifications/initialized' }))
    batch = rpc.handle_body(JSON.generate([{ jsonrpc: '2.0', id: 1, method: 'ping' },
                                           { jsonrpc: '2.0', method: 'notifications/initialized' }]))

    assert_equal [{ jsonrpc: '2.0', id: 1, result: {} }], batch
    assert_equal Rpc::PARSE_ERROR, rpc.handle_body('{nope').dig(:error, :code)
    assert_equal Rpc::INVALID, rpc.handle(42).dig(:error, :code)
  end

  def test_tool_result_shapes
    assert_equal '{"a":1}', Rpc.tool_result({ a: 1 })[:content].first[:text]
    assert Rpc.tool_result({ error: 'x' })[:isError]
    halt = defined?(RubyLLM::Tool::Halt) ? RubyLLM::Tool::Halt.new('stop') : 'stop'

    assert_equal 'stop', Rpc.tool_result(halt)[:content].first[:text]
    assert_equal '42', Rpc.tool_result(42)[:content].first[:text]
  end

  # --- HTTP -------------------------------------------------------------------------

  def test_http_reads_a_request_and_writes_a_response
    io = StringIO.new("POST /mcp/x HTTP/1.1\r\nAuthorization: Bearer abc\r\nContent-Length: 2\r\n\r\n{}")
    request = Http.read(io)

    assert_equal %w[POST /mcp/x {}], [request.verb, request.path, request.body]
    assert_equal 'abc', request.bearer
    wire = Http::Response.new(200, '{}').to_s

    assert wire.start_with?("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close")
    assert wire.end_with?("\r\n\r\n{}")
  end

  def test_http_refuses_an_oversized_or_empty_request
    assert_nil Http.read(StringIO.new(''))
    assert_nil Http.read(StringIO.new("POST / HTTP/1.1\r\nContent-Length: #{Http::MAX_BODY + 1}\r\n\r\n"))
  end

  def test_same_compares_secrets
    assert Bridge.same?('abc', 'abc')
    refute Bridge.same?('xyz', 'abc')
    refute Bridge.same?('ab', 'abc')
    refute Bridge.same?(nil, 'abc')
  end

  # --- the bridge over a real socket ------------------------------------------------

  def test_a_call_over_http_reaches_the_tool
    with_bridge do |bridge, server|
      reply = ToolBridgeClient.post(server, call_message('echo', { 'text' => 'over http' }))

      assert_equal 'echo: over http', echoed(reply)
      assert_equal '127.0.0.1', URI(bridge.url).host
    end
  end

  def test_requests_without_the_token_or_off_the_path_are_refused
    with_bridge do |bridge, server|
      body = JSON.generate(call_message('echo', { 'text' => 'x' }))

      assert_equal '401', ToolBridgeClient.raw(server['url'], body, {}).code
      assert_equal '401', ToolBridgeClient.raw(server['url'], body, { 'Authorization' => 'Bearer wrong' }).code
      other = "http://127.0.0.1:#{bridge.port}/mcp/other"

      assert_equal '404', ToolBridgeClient.raw(other, body, server['headers']).code
      assert_equal '405', ToolBridgeClient.raw(server['url'], '', server['headers'], verb: Net::HTTP::Get).code
    end
  end

  def test_notifications_are_accepted_without_a_body
    with_bridge do |_bridge, server|
      body  = JSON.generate({ jsonrpc: '2.0', method: 'notifications/initialized' })
      reply = ToolBridgeClient.raw(server['url'], body, server['headers'])

      assert_equal '202', reply.code
    end
  end

  def test_parallel_bridges_get_their_own_port_and_token
    bridges = Array.new(4) { Bridge.start([Echo.new], isolate: true) }

    assert_equal 4, bridges.map(&:port).uniq.size
    assert_equal 4, bridges.map { |bridge| server_of(bridge)['headers']['Authorization'] }.uniq.size
  ensure
    bridges&.each(&:stop)
  end

  def test_parallel_bridges_answer_only_their_own_callers
    servers = (bridges = Array.new(4) { Bridge.start([Echo.new], isolate: true) }).map { |bridge| server_of(bridge) }
    threads = servers.each_with_index.map do |server, i|
      Thread.new { echoed(ToolBridgeClient.post(server, call_message('echo', { 'text' => "bridge #{i}" }))) }
    end

    assert_equal(Array.new(4) { |i| "echo: bridge #{i}" }, threads.map(&:value))
    assert_equal '401', ToolBridgeClient.raw(servers[0]['url'], '{}', servers[1]['headers']).code
  ensure
    bridges&.each(&:stop)
  end

  def test_one_bridges_calls_run_one_at_a_time
    log = Queue.new
    with_bridge([Slow.new(log)]) do |_bridge, server|
      3.times.map { |i| Thread.new { ToolBridgeClient.post(server, call_message('slow', {}, id: i)) } }.each(&:join)
    end
    events = Array.new(log.size) { log.pop }.sort_by(&:last).map(&:first)

    assert_equal %i[start finish] * 3, events
  end

  def test_cli_args_name_the_bridge_and_isolate_by_default
    with_bridge do |bridge|
      args = bridge.cli_args

      assert_equal '--mcp-config', args[0]
      assert_equal bridge.url, JSON.parse(args[1]).dig('mcpServers', 'tools', 'url')
      assert_equal ['--allowedTools', 'mcp__tools', *Bridge::ISOLATION_ARGS], args[2..]
    end
  end

  def test_without_isolation_the_agent_keeps_its_own_tools
    bridge = Bridge.new([Echo.new], isolate: false).start

    assert_equal 4, bridge.cli_args.size
  ensure
    bridge&.stop
  end

  def test_stop_closes_the_port
    bridge = Bridge.start([Echo.new], isolate: true)
    port   = bridge.port
    bridge.stop

    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new('127.0.0.1', port) }
  end
end
