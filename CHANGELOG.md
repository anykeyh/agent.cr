# Changelog

## [0.3.0] - 2026-12-10

### Changed (breaking)

- `Agent#close` stops a request in flight at the next stream line, retry or
  tool call; the response ends with `Agent::ClosedError`.
- A stream that fails after the 200 (dropped connection, unreadable stream,
  no finish reason or `[DONE]`) is an `Agent::StreamError`, not a
  `ConnectionError` or a success.
- `ApiError#message` includes the provider's message; `IdleTimeoutError`
  and `ToolLoopError` lost their doubled "Agent error:" prefix.
- Retries are on by default (`max_retries: 2`).
- `stream_options.include_usage` is sent by default
  (`Config.new(include_usage: false)` turns it off).
- `ChunkContext` handlers now run, and can raise, for callers that only use
  `#message` or `#join`. Chunks wait for a late `#stream`; after `#message`
  they are dropped.
- A call to an unregistered or disabled tool gets an error result instead
  of the message going back to the caller.
- A message mixing registered and `ask(tools:)` tools runs the registered
  ones and hands back only the per-request calls.
- `max_history` counts user turns.
- A failure after the first call of a tool loop no longer rolls the turn
  back.

### Fixed

- Tool-argument failures now run through the handler chain like normal tool
  executions: calls whose arguments are invalid JSON or fail parameter-schema
  validation dispatch a `ToolCallContext` to registered handlers (the chain
  leaf returns the pre-built error message). Previously these two paths built
  the error message directly, bypassing `ChainHandler#decorate`, so
  handler-based tracing never observed the failed call. Results for
  unavailable tools and skipped calls go through the chain too.
- An API error with a body (429, 400, 500) no longer breaks the next
  request on the agent. The unread body stayed on the kept-alive connection
  and was read as the next response (`Unsupported HTTP version: {...`). The
  connection is now closed after every failure.
- A consumer that leaves `Response#stream` early (`break`, or an exception
  such as a disconnected client) no longer blocks the agent fiber forever
  once 256 chunks are queued.
- Tool calls left without a result (no `ask(tool_results)` follow-up, or a
  turn that failed midway) are answered with an error result at the start
  of the next turn instead of making every later request fail.
- The response's `metadata` reports the usage of the calls that succeeded, on
  every error and on cancel, instead of nothing.
- A cancelled turn drops the tool calls it streamed instead of keeping them
  in history without results.
- An exception from a `Handler` or the provider finishes the response with
  that error. Before, it killed the agent fiber, and every later `#ask` hung.
- A `null` token count or tool-call `index` in the stream no longer fails
  the request.
- An `Agent::Error` raised by a chunk handler reaches the response as is,
  instead of being wrapped in a `ConnectionError`.
- A cancel now stops a tool loop before its next tool call, not only before
  the next model call. Each skipped call gets an error result.
- A 200 whose body is a JSON error is a `StreamError` with the provider's
  message, detected from the body rather than `Content-Type`.
- A final chunk with a `finish_reason` but no `delta` is read.

### Added

- `Agent#close(force: true)`: shuts down the in-flight TCP socket, so a call
  waiting for its first byte stops at once.
- Retries: a model call that fails transiently before it streamed any
  output is retried up to `Config#max_retries` times (default 2) with
  jittered exponential backoff (`retry_base_delay`, default 1 s), honouring
  `Retry-After` (seconds or a date) and `retry-after-ms` up to
  `retry_max_delay` (default 30 s). Transient means a connection error or
  connect timeout, a TLS session cut off, a 408/409/429/5xx (or what the
  provider's `x-should-retry` header says), or a stream error with such a
  code, cut off, or ended by an error before its first chunk. Once a call
  has streamed output, nothing is retried, as in the OpenAI and Anthropic
  SDKs.
- `ApiError#body`, `#headers`, `#request_id`, `#retry_after` and
  `#retryable?`. Its message now includes the provider's error message
  (`"429 Too Many Requests: Rate limit reached"`).
- `Agent::StreamError` (with `#code`, `#retryable?` and the original
  exception as `#cause`), for a request accepted with a 200 whose stream
  then failed.
- `Response#partial?`: the response failed after output had streamed, so
  what the caller showed is an incomplete reply. `#output_started?` says
  whether any chunk was produced.
- `Agent::ToolError`: raise it for an expected failure; unlike other
  exceptions it isn't logged.
- `ToolCallContext#error`: the exception a tool callback raised, set when
  `next_proc` returns. A handler can record it, or match on a `ToolError`
  subclass carrying its own fields and return a different result for the
  model.
- `ToolCallContext#skipped`: why a call won't run (`Cancelled`, `Closed`,
  `NotAvailable`, `InvalidArguments`), so handlers that act before
  `next_proc` can pass it through.
- `Usage#cached_tokens` and `Usage#cache_creation_tokens`: the prompt
  tokens served from the provider's prompt cache and written to it. The
  OpenAI parser fills `cached_tokens` from `prompt_tokens_details`; both
  sum with `+` like the other fields.
- `Message#is_error` on tool results (`Message.tool_result(tc, text,
  is_error: true)`, `Message#error?`). The agent loop sets it on the
  results it builds for a tool that raised, had no callback, or whose
  arguments failed to parse or validate. The OpenAI wire format has no such
  flag and ignores it; a custom provider whose format does (Anthropic's
  `tool_result` block) can send it.
- `Message#provider_data : JSON::Any?`: an opaque slot for what a custom
  provider needs to replay a message exactly (signed reasoning blocks,
  citations). Kept through `dump`/`load`, compared by `==`, never sent by
  the OpenAI provider.
- `Provider::Base.json_error`, for custom parsers to report a JSON error
  body.

## [0.2.0] - 2026-10-19

### Fixed

- Tool-argument validation no longer skips the type check for JSON `null`.
  A `null` argument against a property that declares a `type` (e.g.
  `{"type": "array"}`) is now rejected with
  `Field '<name>' expected type '<type>', got 'null'`, giving the model a
  structured signal to self-correct. `null` still passes for properties that
  declare no `type` and for arguments absent from `properties`.
- `validate_tool_args` no longer raises (and kills the agent fiber) on schemas
  that declare `type` as an array of alternatives, e.g. `"type": ["string",
  "null"]`.

### Added

- Tool-argument validation honours `items` on array properties: elements of
  the wrong type are rejected with `Field '<name>' expected array items of
  type '<type>', got '<actual>' at index <i>`.

## [0.1.1] - 2026-09-30

First stable release. This patch release hardens the tool auto-resolve loop
and the background agent fiber, and replaces string-prefix error detection
with structured exception types.

### Fixed

- **Critical: Duplicate tool results in auto-resolve loop** (#1). Tool-result
  messages were being appended to history twice, causing malformed API requests.
- **Critical: Raising tool callbacks kill the agent fiber** (#2). A tool callback
  that raised an exception would silently terminate the background fiber,
  blocking all future `#ask` calls. Callback errors are now captured and returned
  as tool-result messages.
- **Critical: `#reset` races with in-flight requests** (#3). `#reset` now routes
  through the request channel, serializing with any pending request and waiting
  for it to complete before clearing history.
- String-prefix error detection replaced with structured error types (#4/#5).
  Added `Agent::Error`, `Agent::ConnectionError`, `Agent::ApiError`,
  `Agent::ToolError` exception classes and `Response#error?` / `Response#error`.
- SSE parser now handles `data:` (without trailing space) per the SSE spec (#24).
- `ToolCallDelta.id` and `name` use assignment (`=`) instead of `+=` (#17).
- `max_history` trimming now correctly counts user/assistant roles, avoiding
  orphaned tool messages in agentic flows (#7).

### Changed

- Removed misleading `tags: "remote"` from all spec tests (#35). Tests use a
  local mock server and don't require a remote API.

### Added

- Tests for the auto-resolve tool loop, raising callbacks, `register_tool`
  without auto_execute, `max_history` trimming, and structured error responses
  (#32, #33, #34).
- `CHANGELOG.md` (#39).
- Updated `shard.yml` author (#38).

## [0.1.0] - Initial release