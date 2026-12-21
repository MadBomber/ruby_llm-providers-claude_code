# frozen_string_literal: true

require 'ruby_llm'
require 'ruby_llm/providers/claude_code/version'
require 'ruby_llm/providers/claude_code/errors'
require 'ruby_llm/providers/claude_code/settings'
require 'ruby_llm/providers/claude_code/command'
require 'ruby_llm/providers/claude_code/transcript'
require 'ruby_llm/providers/claude_code/session'
require 'ruby_llm/providers/claude_code/runner'
require 'ruby_llm/providers/claude_code/response'
require 'ruby_llm/providers/claude_code/tool_bridge'

module RubyLLM
  module Providers
    # ClaudeCode: the Claude Code agent (`claude -p`) as a RubyLLM provider.
    #
    # Each completion spawns the claude CLI in batch mode, writes the prompt
    # to its stdin and reads its JSON result from stdout. The agent keeps its
    # own tools, settings and MCP servers and works in the current directory
    # (or config.claude_code_cwd), so the "model" can read and edit files and
    # run commands. Multi-turn chats resume the same CLI session (--resume)
    # as long as the RubyLLM transcript still matches what that session has
    # seen; otherwise a fresh session is started from the whole transcript.
    #
    #   require 'ruby_llm/providers/claude_code'
    #   chat = RubyLLM.chat(model: 'sonnet', provider: :claude_code)
    #   chat.ask('Summarise the README in this directory')
    #
    # RubyLLM tools (chat.with_tools) are lent to the agent for the run: a
    # ToolBridge serves them as an MCP server on a private localhost port,
    # and each call the agent makes runs on the tool object in this process.
    # Such a run gets only those tools (no built-in tools, no other MCP
    # servers) unless isolate_tools: false. The agent runs its own tool
    # loop, so RubyLLM's before_tool_call/after_tool_result callbacks do not
    # fire; anything wrapped around the tool instance itself does.
    #
    # The agent's own tool calls never reach RubyLLM's tool callbacks. To
    # watch them, pass on_event: a callable handed every parsed stream-json
    # event (assistant messages with tool_use blocks, user messages with
    # tool_result blocks, and so on). It forces streaming. If it raises, the
    # CLI process is killed and the error propagates to the caller.
    #
    #   chat.with_provider_options(claude_code: { on_event: ->(event) { log(event) } })
    class ClaudeCode < Provider
      DEFAULT_MODEL = 'default'
      MODELS = %w[default opus sonnet haiku].freeze
      CAPABILITIES = %w[streaming structured_output].freeze

      # Satisfies RubyLLM's protocol lookups; every request goes through
      # #complete below, never through a wire protocol.
      protocol :claude_code, RubyLLM::Protocol

      class << self
        # Anything responding to #run like Runner; tests inject fakes here.
        attr_accessor :runner

        def configuration_options
          %i[
            claude_code_command
            claude_code_cwd
            claude_code_timeout
            claude_code_permission_mode
            claude_code_args
            claude_code_system_prompt_mode
            claude_code_env
            claude_code_resume
            claude_code_isolate_tools
          ]
        end

        def configuration_requirements
          []
        end

        def local?
          true
        end

        # Any id goes straight to --model, so there is no catalog to check.
        def assume_models_exist?
          true
        end

        # RubyLLM tools are lent to the agent through a ToolBridge.
        # Hosts such as aia check this before attaching tools or MCP servers.
        def accepts_tools?
          true
        end

        def display_name
          'Claude Code'
        end
      end

      attr_reader :session

      def initialize(config)
        super
        @session = Session.new
      end

      # Never contacted; the transport layer only needs a base URL.
      def api_base
        'cli://claude'
      end

      # Messages go to the CLI as text, so there is nothing to upload or
      # convert beforehand.
      def preprocess_messages(messages, **)
        messages
      end

      def discard_missing_uploads(_messages, _error, **)
        []
      end

      # :reek:LongParameterList -- the keyword set is RubyLLM's Provider#complete contract
      def complete(messages, model:, tools: {}, provider_options: {}, schema: nil, thinking: nil,
                   temperature: nil, max_output_tokens: nil, before_request: [], **, &block)
        log_ignored(temperature:, max_output_tokens:)
        settings   = Settings.new(@config, provider_options)
        bridge     = ToolBridge.start(tools, isolate: settings.isolate_tools) unless tools.nil? || tools.empty?
        plan       = session.plan(messages, session_id: settings.session_id, resume: settings.resume?)
        transcript = Transcript.new(plan.messages)
        argv       = build_argv(settings, model, transcript, plan, schema, thinking, block, bridge)
        before_request.each { |hook| hook.call({ argv: argv, prompt: transcript.prompt }) }
        response   = Response.new(model: model, schema: schema)
        run        = runner.run(argv, stdin: transcript.prompt, **settings.process_options) do |line|
          event = response.ingest(line) { |chunk| block&.call(chunk) }
          settings.on_event&.call(event) if event
        end
        message = response.message(run)
        session.record(messages, message, id: response.session_id)
        message
      ensure
        bridge&.stop
      end

      # A static catalog: the CLI's aliases plus "default" for its own choice.
      def list_models
        MODELS.map { |id| static_model(id) }
      end

      private

      def runner
        self.class.runner || Runner.new
      end

      # :reek:LongParameterList -- each argument feeds one CLI option
      def build_argv(settings, model, transcript, plan, schema, thinking, block, bridge)
        Command.new(settings).build(
          model: self.class.model_id(model),
          stream: !(block.nil? && settings.on_event.nil?),
          resume_id: plan.resume_id,
          system_prompt: transcript.system_prompt,
          schema: schema,
          effort: self.class.effort_for(thinking),
          bridge: bridge
        )
      end

      def static_model(id)
        Model.new(
          id: id,
          name: "Claude Code (#{id})",
          provider: slug,
          capabilities: CAPABILITIES,
          modalities: { input: %w[text], output: %w[text] },
          metadata: { source: 'ruby_llm-providers-claude_code' }
        )
      end

      def log_ignored(**options)
        ignored = options.compact.keys
        return if ignored.empty?

        RubyLLM.logger.debug { "claude_code: ignoring #{ignored.join(', ')} (not supported by claude -p)" }
      end

      class << self
        def model_id(model)
          model.respond_to?(:id) ? model.id : model.to_s
        end

        def effort_for(thinking)
          return nil unless thinking.respond_to?(:effort) && thinking.effort

          value = thinking.effort.to_s
          Command::EFFORTS.include?(value) ? value : nil
        end
      end
    end
  end
end

RubyLLM::Provider.register :claude_code, RubyLLM::Providers::ClaudeCode unless RubyLLM::Provider.resolve(:claude_code)
