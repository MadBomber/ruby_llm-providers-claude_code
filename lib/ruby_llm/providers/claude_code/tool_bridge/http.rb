# frozen_string_literal: true

module RubyLLM
  module Providers
    class ClaudeCode < Provider
      class ToolBridge
        # The little HTTP/1.1 the bridge needs: one request per connection,
        # read whole, answered, then closed.
        module Http
          MAX_BODY = 8 * 1024 * 1024
          REASONS  = { 200 => 'OK', 202 => 'Accepted', 400 => 'Bad Request', 401 => 'Unauthorized',
                       404 => 'Not Found', 405 => 'Method Not Allowed' }.freeze

          Request = Data.define(:verb, :path, :headers, :body) do
            # @return [String, nil] the token of an "Authorization: Bearer ..." header
            def bearer = headers['authorization'].to_s[/\ABearer (\S+)\z/, 1]
          end

          Response = Data.define(:status, :body, :headers) do
            def initialize(status:, body:, headers: {}) = super

            # @return [String] the response as sent on the wire
            def to_s
              lines = ["HTTP/1.1 #{status} #{REASONS.fetch(status, 'Error')}",
                       "Content-Length: #{body.to_s.bytesize}", 'Connection: close']
              lines << 'Content-Type: application/json' if body
              lines.concat(headers.map { |name, value| "#{name}: #{value}" })
              "#{lines.join("\r\n")}\r\n\r\n#{body}"
            end
          end

          module_function

          # Reads one request, writes the block's response (400 for a
          # malformed request) and closes the connection.
          #
          # @param socket [IO]
          # @yield [Request]
          # @yieldreturn [Response]
          def exchange(socket)
            request = read(socket)
            write(socket, request ? yield(request) : Response.new(400, nil))
          rescue IOError, SystemCallError
            nil
          ensure
            socket.close unless socket.closed?
          end

          # @param io [IO] a connected socket
          # @return [Request, nil] nil when the request is malformed or too large
          def read(io)
            verb, path = io.gets.to_s.split
            return nil unless path

            headers = read_headers(io)
            length  = headers['content-length'].to_i
            return nil if length.negative? || length > MAX_BODY

            Request.new(verb:, path:, headers:, body: length.zero? ? '' : io.read(length).to_s)
          end

          # @return [Hash{String => String}] header names downcased
          def read_headers(io)
            headers = {}
            while (line = io.gets) && !(line = line.chomp).empty?
              name, value = line.split(':', 2)
              headers[name.strip.downcase] = value.to_s.strip if value
            end
            headers
          end

          # @param io [IO]
          # @param response [Response]
          def write(io, response)
            io.write(response.to_s)
            io.flush
          end
        end
      end
    end
  end
end
