# frozen_string_literal: true

require 'json'

module RubyLLM
  module Providers
    class ClaudeCode < Provider
      class ToolBridge
        # MCP over JSON-RPC 2.0, for the methods a tool server needs:
        # initialize, ping, tools/list and tools/call. Transport-free, so it
        # can be tested with plain Hashes.
        class Rpc
          PROTOCOLS     = %w[2025-06-18 2025-03-26 2024-11-05].freeze
          PARSE_ERROR   = -32_700
          INVALID       = -32_600
          NO_METHOD     = -32_601
          INVALID_PARAM = -32_602

          # Raised for a JSON-RPC method the bridge does not serve.
          class UnknownMethod < StandardError; end

          # @param tools [Hash{String => RubyLLM::Tool}]
          def initialize(tools)
            @tools = tools
          end

          # @param body [String] a JSON-RPC message or batch
          # @return [Hash, Array, nil] the reply; nil when nothing needs one
          def handle_body(body)
            message = JSON.parse(body.to_s)
            replies = message.is_a?(Array) ? message.filter_map { |item| handle(item) } : handle(message)
            replies == [] ? nil : replies
          rescue JSON::ParserError => e
            self.class.error(nil, PARSE_ERROR, "Parse error: #{e.message}")
          end

          # @param message [Hash] one JSON-RPC message
          # @return [Hash, nil] the reply; nil for notifications and responses
          def handle(message)
            case self.class.keyed(message)
            in { id:, method: String => method } => request then reply(id, method, request[:params] || {})
            in Hash then nil
            else failure(nil, INVALID, 'Invalid request')
            end
          end

          # @return [Hash] the result of one request, or its JSON-RPC error
          def reply(id, method, params)
            { jsonrpc: '2.0', id: id, result: dispatch(method, params) }
          rescue ArgumentError => e
            failure(id, INVALID_PARAM, e.message)
          rescue UnknownMethod
            failure(id, NO_METHOD, "Method not found: #{method}")
          end

          # @return [Hash] tools/list's result
          def listing
            { tools: @tools.map { |name, tool| self.class.descriptor(name, tool) } }
          end

          # Runs one tool call; a tool's own failure is a result with isError.
          #
          # @param params [Hash] name and arguments
          # @return [Hash] tools/call's result
          def call_tool(params)
            tool = @tools.fetch(params['name'].to_s) { raise ArgumentError, "Unknown tool: #{params['name']}" }
            self.class.tool_result(tool.call(**self.class.arguments(params['arguments'])))
          rescue ArgumentError
            raise
          rescue StandardError => e
            { content: [{ type: 'text', text: "#{e.class}: #{e.message}" }], isError: true }
          end

          class << self
            # @return [Hash] a tool as tools/list describes it
            def descriptor(name, tool)
              schema = tool.parameters_schema || { 'type' => 'object', 'properties' => {} }
              { name: name, description: tool.description.to_s, inputSchema: schema }
            end

            # @return [Hash{Symbol => Object}]
            def arguments(value)
              raise ArgumentError, 'arguments must be an object' unless value.nil? || value.is_a?(Hash)

              value.to_h.transform_keys(&:to_sym)
            end

            # A tool's return value as MCP content. RubyLLM tools return a
            # String, a Hash or Array (sent as JSON; a Hash with :error is a
            # failure), a Tool::Halt, or content with #text.
            #
            # @return [Hash]
            def tool_result(value)
              value = value.content if halt?(value)
              { content: [{ type: 'text', text: text(value) }], isError: failure?(value) }
            end

            # Tool::Halt exists from ruby_llm 2.2 on.
            def halt?(value) = defined?(RubyLLM::Tool::Halt) && value.is_a?(RubyLLM::Tool::Halt)

            def text(value)
              case value
              when String then value
              when Hash, Array then JSON.generate(value)
              else value.respond_to?(:text) ? value.text.to_s : value.to_s
              end
            end

            def failure?(value)
              value.is_a?(Hash) && (value.key?(:error) || value.key?('error'))
            end

            # @return [Object] a Hash with its top-level keys as symbols; anything else as given
            def keyed(message) = message.is_a?(Hash) ? message.transform_keys(&:to_sym) : message

            def error(id, code, message)
              { jsonrpc: '2.0', id: id, error: { code: code, message: message } }
            end
          end

          private

          def failure(id, code, text) = self.class.error(id, code, text)

          def dispatch(method, params)
            case method
            when 'initialize' then initialize_result(params)
            when 'ping' then {}
            when 'tools/list' then listing
            when 'tools/call' then call_tool(params)
            else raise UnknownMethod, method.to_s
            end
          end

          def initialize_result(params)
            asked = params['protocolVersion']
            { protocolVersion: PROTOCOLS.include?(asked) ? asked : PROTOCOLS.first,
              capabilities: { tools: { listChanged: false } },
              serverInfo: { name: 'ruby_llm-providers-claude_code', version: VERSION } }
          end
        end
      end
    end
  end
end
