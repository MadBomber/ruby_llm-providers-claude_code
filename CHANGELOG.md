## [Unreleased]

### Added

- RubyLLM tools (`with_tools`) work: each completion lends them to the agent
  through a `ToolBridge`, a private MCP server (Streamable HTTP) in the Ruby
  process on an OS-assigned `127.0.0.1` port with a random path and bearer
  token, passed to the CLI inline with `--mcp-config` and
  `--allowedTools mcp__tools`. Parallel completions each get their own bridge.
  `accepts_tools?` now answers `true`.
- `isolate_tools` option (default `true`): a run given RubyLLM tools gets only
  those (`--strict-mcp-config --tools ""`).

### Removed

- The `UnsupportedFeatureError` raised for `with_tools` (the class remains).

## [0.0.2] - 2026-11-21

### Added

- `on_event` per-chat option: a callable handed every parsed stream-json
  event, so a host can watch the agent's tool calls and results. Setting it
  forces streaming.

### Fixed

- An exception raised from the streaming block (or `on_event`) now kills the
  CLI's process group before it propagates. Before, the `claude` process kept
  running until it exited on its own.

## [0.0.1] - 2026-11-06

- Initial release: `claude -p` as a RubyLLM provider with resumable sessions,
  streaming, structured output, effort levels and attachment notes.
