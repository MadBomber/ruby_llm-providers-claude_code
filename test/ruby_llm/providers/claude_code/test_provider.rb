# frozen_string_literal: true

require 'test_helper'

class TestClaudeCodeProvider < Minitest::Test
  Provider = RubyLLM::Providers::ClaudeCode

  def teardown
    Provider.runner = nil
  end

  def chat(model: 'sonnet')
    RubyLLM.chat(model: model, provider: :claude_code)
  end

  def test_registration_and_class_facts
    assert_equal Provider, RubyLLM::Provider.resolve(:claude_code)
    assert_equal 'claude_code', Provider.slug
    assert_predicate Provider, :local?
    assert_predicate Provider, :assume_models_exist?
    assert_predicate Provider, :accepts_tools?
    assert_empty Provider.configuration_requirements
    assert_includes RubyLLM::Configuration.options, :claude_code_command
    refute_nil Provider::VERSION
    assert_equal %w[default opus sonnet haiku], Provider.new(RubyLLM.config).list_models.map(&:id)
  end

  def test_single_turn_through_rubyllm_chat
    Provider.runner = FakeRunner.new([ClaudeOutput.result('pong', session_id: 's1')])
    reply = chat.with_instructions('Answer briefly.').ask('ping')
    assert_equal 'pong', reply.content
    call = Provider.runner.calls.first
    expected = ['claude', '-p', '--output-format', 'json', '--model', 'sonnet', '--append-system-prompt',
                'Answer briefly.']
    assert_equal expected, call[:argv]
    assert_equal 'ping', call[:stdin]
  end

  def test_second_turn_resumes_the_session
    Provider.runner = FakeRunner.new([ClaudeOutput.result('one', session_id: 's1')],
                                     [ClaudeOutput.result('two', session_id: 's1')])
    c = chat
    c.ask('first')
    c.ask('second')
    second = Provider.runner.calls.last
    assert_includes second[:argv], '--resume'
    assert_includes second[:argv], 's1'
    assert_equal 'second', second[:stdin]
  end

  def test_rewound_history_replays_without_resume
    Provider.runner = FakeRunner.new([ClaudeOutput.result('one', session_id: 's1')],
                                     [ClaudeOutput.result('two', session_id: 's2')])
    c = chat
    c.ask('first')
    c.messages.pop # drop the assistant reply, as a checkpoint restore would
    c.ask('second')
    second = Provider.runner.calls.last
    refute_includes second[:argv], '--resume'
    assert_includes second[:stdin], '<user>'
  end

  def test_streaming_yields_chunks
    Provider.runner = FakeRunner.new(ClaudeOutput.streamed('po', 'ng'))
    pieces = []
    reply = chat.ask('ping') { |chunk| pieces << chunk.content }
    assert_equal %w[po ng], pieces
    assert_equal 'pong', reply.content
    assert_includes Provider.runner.calls.first[:argv], 'stream-json'
  end

  def test_on_event_sees_every_event_and_forces_streaming
    Provider.runner = FakeRunner.new(ClaudeOutput.streamed('ok'))
    events = []
    reply = chat.with_provider_options(claude_code: { on_event: ->(event) { events << event['type'] } }).ask('x')
    assert_equal 'ok', reply.content
    assert_equal %w[stream_event stream_event result], events
    assert_includes Provider.runner.calls.first[:argv], 'stream-json'
  end

  def test_on_event_error_propagates
    Provider.runner = FakeRunner.new(ClaudeOutput.streamed('ok'))
    hook = ->(_event) { raise ArgumentError, 'cancelled' }
    error = assert_raises(ArgumentError) { chat.with_provider_options(claude_code: { on_event: hook }).ask('x') }
    assert_equal 'cancelled', error.message
  end

  def test_default_model_sends_no_model_flag
    Provider.runner = FakeRunner.new([ClaudeOutput.result('ok')])
    chat(model: 'default').ask('x')
    refute_includes Provider.runner.calls.first[:argv], '--model'
  end

  def test_settings_reach_the_runner
    Provider.runner = FakeRunner.new([ClaudeOutput.result('ok')])
    chat.with_provider_options(claude_code: { cwd: '/tmp', timeout: 7, env: { 'A' => 'b' }, permission_mode: 'plan' })
        .ask('x')
    call = Provider.runner.calls.first
    assert_equal '/tmp', call[:cwd]
    assert_in_delta 7.0, call[:timeout]
    assert_equal({ 'A' => 'b' }, call[:env])
    assert_includes call[:argv], '--permission-mode'
  end

  # A runner that, like the CLI, connects to the bridge named in --mcp-config
  # and calls a tool before answering.
  class BridgeCallingRunner < FakeRunner
    attr_reader :tool_reply

    def run(argv, **, &)
      config = JSON.parse(argv[argv.index('--mcp-config') + 1])['mcpServers']['tools']
      @tool_reply = ToolBridgeClient.post(config, { jsonrpc: '2.0', id: 1, method: 'tools/call',
                                                    params: { name: 'echo', arguments: { text: 'hi' } } })
      super
    end
  end

  def echo_tool
    Class.new(RubyLLM::Tool) do
      description 'Echoes its text'
      parameter :text, description: 'what to echo'
      def name = 'echo'
      def execute(text:) = "echo: #{text}"
    end
  end

  def test_tools_are_lent_to_the_agent_through_a_bridge
    Provider.runner = BridgeCallingRunner.new([ClaudeOutput.result('done')])
    reply = chat.with_tools(echo_tool).ask('use echo')
    argv  = Provider.runner.calls.first[:argv]

    assert_equal 'done', reply.content
    assert_equal 'echo: hi', Provider.runner.tool_reply.dig('result', 'content', 0, 'text')
    assert_includes argv, '--strict-mcp-config'
    assert_equal ['--allowedTools', 'mcp__tools'], argv[argv.index('--allowedTools'), 2]
  end

  def test_the_bridge_is_closed_after_the_run
    Provider.runner = BridgeCallingRunner.new([ClaudeOutput.result('done')])
    chat.with_tools(echo_tool).ask('use echo')
    config = JSON.parse(Provider.runner.calls.first[:argv].then { |argv| argv[argv.index('--mcp-config') + 1] })

    assert_raises(Errno::ECONNREFUSED) do
      ToolBridgeClient.post(config['mcpServers']['tools'], { jsonrpc: '2.0', id: 2, method: 'ping' })
    end
  end

  def test_isolate_tools_false_keeps_the_agents_own_tools
    Provider.runner = BridgeCallingRunner.new([ClaudeOutput.result('done')])
    chat.with_tools(echo_tool).with_provider_options(claude_code: { isolate_tools: false }).ask('x')
    argv = Provider.runner.calls.first[:argv]

    assert_includes argv, '--mcp-config'
    refute_includes argv, '--strict-mcp-config'
    refute_includes argv, '--tools'
  end

  def test_a_run_without_tools_starts_no_bridge
    Provider.runner = FakeRunner.new([ClaudeOutput.result('ok')])
    chat.ask('x')

    refute_includes Provider.runner.calls.first[:argv], '--mcp-config'
  end

  def test_cli_error_surfaces
    Provider.runner = FakeRunner.new([ClaudeOutput.result('Invalid API key', is_error: true)])
    assert_raises(Provider::Error) { chat.ask('x') }
  end

  def test_model_and_effort_helpers
    assert_equal 'opus', Provider.model_id('opus')
    assert_equal 'sonnet', Provider.model_id(RubyLLM::Model.default('sonnet', 'claude_code'))
    assert_nil Provider.effort_for(nil)
    assert_equal 'high', Provider.effort_for(Struct.new(:effort).new(:high))
    assert_nil Provider.effort_for(Struct.new(:effort).new(:silly))
  end
end
