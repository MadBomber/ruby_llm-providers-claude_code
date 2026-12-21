## [0.1.0] - 2026-12-21

### Added

- **MCP tool bridge.** RubyLLM tools (`chat.with_tools`) now work with this
  provider. Each completion that has tools starts a `ToolBridge`: a small MCP
  server (Streamable HTTP, JSON-RPC 2.0) running inside the Ruby process.
  The CLI connects to it as the `tools` MCP server and can use those tools as
  `mcp__tools__*`. Each call the agent makes runs on the real tool object in
  your process, so anything the tool carries (guards, counters, callbacks)
  still works. `accepts_tools?` now returns `true`.
  - Private to one run: it listens only on `127.0.0.1` on a port the OS
    assigns, under a random URL path, and every request needs a random bearer
    token. Anything else gets a `401`. Its config is passed to the CLI inline
    with `--mcp-config` and is never written to a file.
  - Parallel completions (threads or fibers) each get their own bridge. Calls
    on one bridge run one at a time, as RubyLLM runs a chat's tools.
  - Supports the MCP `initialize`, `ping`, `tools/list` and `tools/call`
    methods, and negotiates protocol versions `2025-06-18`, `2025-03-26` and
    `2024-11-05`.
  - When a tool raises or returns a Hash with an `error` key, the agent
    receives an MCP result with `isError` instead of the run crashing. A
    `RubyLLM::Tool::Halt` (ruby_llm 2.2+) is sent back as its content.
  - The bridge is stopped when the completion ends, even if it raised.
- `isolate_tools` option (per chat, or `config.claude_code_isolate_tools`;
  default `true`). A run given RubyLLM tools gets only those tools:
  `--strict-mcp-config --tools ""` turns off the agent's built-in tools and
  every other MCP server. With `false`, the tools are added alongside the
  agent's own.
- `on_event` per-chat option: a callable handed every parsed stream-json
  event, so a host can watch the agent's tool calls and results. Setting it
  forces streaming.

### Changed

- The agent runs its own tool loop, so RubyLLM's `before_tool_call` and
  `after_tool_result` chat callbacks do not fire for bridged tools. Hooks
  wrapped around the tool instance itself still run.

### Removed

- The `UnsupportedFeatureError` that `with_tools` used to raise. The class
  still exists.

### Fixed

- An exception raised from the streaming block (or `on_event`) now kills the
  CLI's process group before it propagates. Before, the `claude` process kept
  running until it exited on its own.

## [0.0.1] - 2026-11-06

- Initial release: `claude -p` as a RubyLLM provider with resumable sessions,
  streaming, structured output, effort levels and attachment notes.
