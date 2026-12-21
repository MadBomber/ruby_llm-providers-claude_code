# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'socket'

module RubyLLM
  module Providers
    class ClaudeCode < Provider
      # Lends RubyLLM tools to one `claude -p` run. The tools stay Ruby
      # objects in this process; the bridge serves them as an MCP server
      # (Streamable HTTP) that the CLI connects to, and runs each call the
      # agent makes on the real tool object, so whatever the tool instance
      # carries (guards, counters, callbacks) keeps working.
      #
      # Every completion starts its own bridge, so parallel completions --
      # several chats on this provider at once, in threads or fibers -- never
      # share one:
      #
      # - it listens on 127.0.0.1 only, on a port the OS assigns (port 0), so
      #   two bridges can never ask for the same port;
      # - its URL carries a random path and every request must bring its own
      #   random bearer token, so a CLI holding another bridge's config (or
      #   any other local process) is refused with 401;
      # - its MCP config goes to the CLI inline (--mcp-config JSON), never
      #   through a shared file;
      # - its tool calls run one at a time under its own lock, as RubyLLM
      #   runs a chat's tools, while separate bridges run independently.
      #
      #   bridge = ToolBridge.start(chat_tools, isolate: true)
      #   argv.concat(bridge.cli_args)
      #   ...
      #   bridge.stop
      class ToolBridge
        SERVER_NAME = 'tools'
        HOST = '127.0.0.1'

        # Turns off the agent's built-in tools and every MCP server but the bridge.
        ISOLATION_ARGS = ['--strict-mcp-config', '--tools', ''].freeze

        # @param tools [Hash{String,Symbol => RubyLLM::Tool}, Array<RubyLLM::Tool>]
        # @return [ToolBridge] listening
        def self.start(tools, **) = new(tools, **).tap(&:start)

        # @param tools [Hash, Array] the chat's tools
        # @param isolate [Boolean] whether the agent gets these tools alone
        #   (ISOLATION_ARGS: no built-in tools, no other MCP servers)
        # @param token [String] the bearer token requests must carry
        def initialize(tools, isolate:, token: SecureRandom.hex(32))
          @isolate = isolate
          @rpc     = Rpc.new(self.class.tool_table(tools))
          @token   = token
          @path    = "/mcp/#{SecureRandom.hex(16)}"
          @lock    = Mutex.new
          @server   = nil
          @acceptor = nil
          @threads  = []
        end

        attr_reader :rpc

        # Binds an OS-assigned port and starts accepting connections.
        def start
          @server   = TCPServer.new(HOST, 0)
          @acceptor = Thread.new { accept_loop }
          self
        end

        # Closes the port and waits briefly for calls in flight.
        def stop
          server = @server
          @server = nil
          server&.close
          @acceptor&.join(1)
          @threads.each { |thread| thread.join(1) }
          nil
        end

        # @return [Integer] the port the OS assigned
        def port = @server.addr[1]

        # @return [String]
        def url = "http://#{HOST}:#{port}#{@path}"

        # @return [Hash] the CLI's --mcp-config for this bridge alone
        def mcp_config
          { mcpServers: { SERVER_NAME => { type: 'http', url: url,
                                           headers: { 'Authorization' => "Bearer #{@token}" } } } }
        end

        # @return [Array<String>] the CLI arguments that hand this bridge's tools to the agent
        def cli_args
          args = ['--mcp-config', JSON.generate(mcp_config), '--allowedTools', "mcp__#{SERVER_NAME}"]
          @isolate ? args + ISOLATION_ARGS : args
        end

        # Answers one HTTP request: 404 for another path, 401 without this
        # bridge's token, 405 for anything but POST.
        #
        # @param request [Http::Request]
        # @return [Http::Response]
        def respond(request)
          return Http::Response.new(404, nil) unless request.path == @path
          return Http::Response.new(401, nil) unless self.class.same?(request.bearer, @token)
          return Http::Response.new(405, nil, { 'Allow' => 'POST' }) unless request.verb == 'POST'

          reply = @lock.synchronize { @rpc.handle_body(request.body) }
          reply ? Http::Response.new(200, JSON.generate(reply)) : Http::Response.new(202, nil)
        end

        class << self
          # @return [Hash{String => RubyLLM::Tool}] the tools by the name the agent sees
          def tool_table(tools)
            list = tools.respond_to?(:values) ? tools.values : Array(tools)
            list.to_h { |tool| [tool.name.to_s, tool] }
          end

          # Compares a secret in time independent of where the strings differ.
          def same?(given, secret)
            return false unless given.is_a?(String) && given.bytesize == secret.bytesize

            given.bytes.zip(secret.bytes).sum { |left, right| left ^ right }.zero?
          end
        end

        private

        def accept_loop
          while (server = @server)
            socket = server.accept
            @threads << Thread.new(socket) { |client| serve(client) }
            @threads.select!(&:alive?)
          end
        rescue IOError, Errno::EBADF, Errno::EINVAL
          nil # the server was closed by #stop
        end

        def serve(socket) = Http.exchange(socket) { |request| respond(request) }
      end
    end
  end
end

require 'ruby_llm/providers/claude_code/tool_bridge/http'
require 'ruby_llm/providers/claude_code/tool_bridge/rpc'
