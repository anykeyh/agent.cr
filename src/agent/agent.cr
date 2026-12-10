require "json"
require "http/client"
require "sync"
require "sync/exclusive"

class Agent
  # Raised when trying to use an Agent that has been closed.
  class ClosedError < Error
    def initialize
      super("Agent has been closed")
    end
  end

  # Internal request types sent to the processing fiber.
  private record AskRequest, new_messages : Array(Message), tools : Array(Tool)?, response : Response

  private alias Request = AskRequest

  getter config : Config
  getter session_id : String
  getter cache_key : String

  # Return a snapshot of the conversation history.
  # Thread-safe; acquires @history internally.
  def history : Array(Message)
    @history.lock(&.dup)
  end

  @request_channel : Channel(Request)
  @fiber : Fiber
  @state_mutex : Sync::Mutex # protects @closed and @connection
  @closed = false

  # Protected shared state via Sync::Exclusive.
  # Each value is bundled with its own Mutex — the lock relationship is
  # encoded in the type.
  @history : Sync::Exclusive(Array(Message))
  @registered_tools : Sync::Exclusive(Hash(String, NamedTuple(tool: Tool, callback: (Hash(String, JSON::Any) -> String)?, enabled: Bool)))

  @connection : Connection?
  @idle : {Connection, Time::Instant}?
  @tls : OpenSSL::SSL::Context::Client?
  # The provider handles all wire-format concerns.
  @provider : Provider::Base
  # Chain of handler decorators.
  @handlers : ChainHandler

  def initialize(@config : Config, provider : Provider::Base? = nil)
    @session_id = Random::Secure.hex(16)
    @cache_key = @config.prompt_cache_key || "agent-cr:#{@session_id}"
    @history = Sync::Exclusive(Array(Message)).new([] of Message)
    @request_channel = Channel(Request).new
    @registered_tools = Sync::Exclusive(Hash(String, NamedTuple(tool: Tool, callback: (Hash(String, JSON::Any) -> String)?, enabled: Bool))).new(
      {} of String => NamedTuple(tool: Tool, callback: (Hash(String, JSON::Any) -> String)?, enabled: Bool)
    )
    @state_mutex = Sync::Mutex.new
    @provider = provider || Provider::OpenAI.new(@config, @cache_key)
    @handlers = ChainHandler.new
    @fiber = spawn { run_loop }
  end

  # Append a `Handler` to the chain. Handlers run left-to-right in the order
  # they were added, wrapping each stage of the request pipeline (turn,
  # chunk, tool call, error). See `Agent::Handler`.
  def use(handler : Handler) : self
    @handlers << handler
    self
  end

  # Register a tool with a callback that will be called automatically when the
  # model requests this tool (when `auto_execute_tools` is true in config).
  #
  # The callback receives the parsed JSON arguments and returns a string result.
  # The tool definition is automatically included in all subsequent #ask calls.
  #
  # Safe to call from any fiber, including the agent fiber itself.
  #
  # ```
  # agent.register_tool("get_weather", "Get the weather for a city",
  #   parameters: {
  #     "type"       => JSON::Any.new("object"),
  #     "properties" => JSON::Any.new({
  #       "city" => JSON::Any.new({"type" => JSON::Any.new("string")}),
  #     }),
  #     "required" => JSON::Any.new([] of JSON::Any),
  #   }
  # ) do |args|
  #   city = args["city"]?.try(&.as_s) || "unknown"
  #   "The weather in #{city} is sunny."
  # end
  # ```
  def register_tool(name : String, description : String? = nil, parameters : Hash(String, JSON::Any)? = nil, enabled : Bool = true, &block : Hash(String, JSON::Any) -> String) : Nil
    @state_mutex.synchronize { raise ClosedError.new if @closed }
    raise ArgumentError.new("Tool name must not be empty") if name.empty?

    tool = Tool.new(Tool::FunctionDef.new(name: name, description: description, parameters: parameters))
    entry = {tool: tool, callback: block, enabled: enabled}

    @registered_tools.lock { |t| t[name] = entry }
  end

  # Enable a previously registered tool, making it available to the model.
  # Returns `false` if no tool with that name is registered.
  # Safe to call from any fiber.
  def enable_tool(name : String) : Bool
    @state_mutex.synchronize { raise ClosedError.new if @closed }

    @registered_tools.lock do |t|
      return false unless t.has_key?(name)
      t[name] = t[name].merge({enabled: true})
      true
    end
  end

  # Disable a registered tool, hiding it from the model without unregistering it.
  # Returns `false` if no tool with that name is registered.
  # Safe to call from any fiber.
  def disable_tool(name : String) : Bool
    @state_mutex.synchronize { raise ClosedError.new if @closed }

    @registered_tools.lock do |t|
      return false unless t.has_key?(name)
      t[name] = t[name].merge({enabled: false})
      true
    end
  end

  # Returns the names of all currently enabled tools.
  # Thread-safe; acquires @registered_tools internally.
  def enabled_tools : Array(String)
    @registered_tools.lock(&.select { |_, v| v[:enabled] }.keys)
  end

  # Close the agent, shutting down the background fiber.
  # Any pending or future #ask calls will get a closed-error response.
  # Safe to call multiple times.
  #
  # A request in flight stops at its next SSE line, retry or tool call, with
  # `ClosedError`. One still waiting for its first byte waits for the read
  # timeout unless `force: true` shuts its TCP socket down. A running tool
  # callback is not interrupted.
  def close(force : Bool = false) : Nil
    # Under the lock: once the agent fiber has closed the socket, its fd may
    # belong to another one. Never close it from here: on TLS that re-enters
    # OpenSSL mid-read.
    already = @state_mutex.synchronize do
      @connection.try(&.shutdown) if force
      @closed.tap { @closed = true }
    end
    @request_channel.close unless already
  end

  # Send a user message and return a Response immediately.
  # The actual HTTP call happens in a background fiber.
  #
  # If `auto_execute_tools` is true (default) and the model requests registered
  # tools, the agent will automatically execute them and re-ask the model in
  # the background. The final Response (after all tool loops) is returned.
  #
  # Pass `attachments` as an array of file paths, URLs, or data URIs.
  # Local files are read and auto-typed by MIME (image → image_url,
  # text → inline text, audio → input_audio, other → file).
  #
  # ```
  # resp = agent.ask("What is in this image?", attachments: ["photo.jpg"])
  # resp.stream { |chunk| print chunk }
  # puts resp.message.content
  # ```
  #
  # Raises Agent::ClosedError if the agent has been closed via #close.
  def ask(content : String, attachments : Array(String)? = nil, tools : Array(Tool)? = nil) : Response
    @state_mutex.synchronize { raise ClosedError.new if @closed }

    msg = if atts = attachments
            parts = [ContentPart.new(type: :text, text: content)] + atts.map { |path| ContentPart.from_path(path) }
            Message.new(role: Role::User, content_parts: parts)
          else
            Message.new(role: Role::User, content: content)
          end

    response = Response.new
    @request_channel.send(AskRequest.new([msg], tools, response))
    response
  rescue Channel::ClosedError
    raise ClosedError.new
  end

  # Send tool result messages and return a Response immediately.
  # Used to feed tool call results back to the model after it requests them.
  #
  # Raises Agent::ClosedError if the agent has been closed via #close.
  def ask(tool_results : Array(Message), tools : Array(Tool)? = nil) : Response
    @state_mutex.synchronize { raise ClosedError.new if @closed }

    response = Response.new
    @request_channel.send(AskRequest.new(tool_results, tools, response))
    response
  rescue Channel::ClosedError
    raise ClosedError.new
  end

  # Restore session state from previously dumped session data.
  #
  # This restores session_id, cache_key, conversation history, and enabled-tool
  # state — everything except the system prompt and tool definitions (those
  # come from Config and from register_tool calls). Call this after creating
  # a fresh Agent and registering all tools.
  #
  # Accepts a raw JSON string (shorthand) or a pre-parsed `JSON::Any` hash
  # (useful when the agent data lives inside a larger document).
  #
  # Raises `Agent::SessionLoadError` if the session data is corrupt or
  # malformed.
  #
  # NOTE: Calling #load while an #ask is in-flight is undefined behavior.
  # Wait for any in-flight Response to complete (via #join) first.
  #
  # ```
  # agent = Agent.new(config)
  # agent.register_tool(...)
  # agent.load(File.read("session.json"))
  # agent.ask("Continue where we left off")
  # ```
  def load(data : String | JSON::Any) : Nil
    parsed = parse_session_data(data)

    id = parse_str_field(parsed, "session_id")
    key = parse_str_field(parsed, "cache_key")

    history_raw = parsed["history"]?
    raise SessionLoadError.new("'history' field missing") if history_raw.nil?
    history = begin
      Array(Message).from_json(history_raw.to_json)
    rescue ex
      raise SessionLoadError.new("'history' field is malformed", cause: ex)
    end

    enabled_names = parse_enabled_tools(parsed)

    @session_id = id
    @cache_key = key

    load_history(history)

    @registered_tools.lock do |tools|
      enabled_names.each do |name|
        if tools.has_key?(name)
          tools[name] = tools[name].merge({enabled: true})
        else
          Log.warn { "Agent#load: tool '#{name}' was enabled in saved session but is not registered — skipping" }
        end
      end
    end
  end

  private def parse_session_data(data : String | JSON::Any) : Hash(String, JSON::Any)
    h = begin
      data.is_a?(String) ? JSON.parse(data) : data
    rescue ex
      raise SessionLoadError.new("not a valid JSON object", cause: ex)
    end
    parsed = h.as_h?
    raise SessionLoadError.new("not a valid JSON object") if parsed.nil?
    parsed
  end

  private def parse_str_field(parsed : Hash(String, JSON::Any), field : String) : String
    val = begin
      parsed[field]?.try(&.as_s)
    rescue ex
      raise SessionLoadError.new("'#{field}' field missing or not a string", cause: ex)
    end
    raise SessionLoadError.new("'#{field}' field missing or not a string") if val.nil?
    val
  end

  private def parse_enabled_tools(parsed : Hash(String, JSON::Any)) : Array(String)
    if names = parsed["enabled_tools"]?
      names.as_a.map(&.as_s)
    else
      [] of String
    end
  rescue ex
    raise SessionLoadError.new("'enabled_tools' field is not an array of strings", cause: ex)
  end

  # Reset the conversation history back to the system prompt only.
  #
  # NOTE: Calling #reset while an #ask is in-flight is undefined behavior.
  # Wait for any in-flight Response to complete (via #join) first.
  #
  # Raises Agent::ClosedError if the agent has been closed.
  def reset : Nil
    @state_mutex.synchronize { raise ClosedError.new if @closed }
    @history.lock(&.clear)
  end

  # Restore the full conversation history.
  # This replaces the current history with the given messages (e.g. from a
  # previous `#dump`). The system prompt is NOT included — `build_messages`
  # prepends it from Config as usual.
  #
  # NOTE: Calling #load_history while an #ask is in-flight is undefined behavior.
  # Wait for any in-flight Response to complete (via #join) first.
  #
  # Raises Agent::ClosedError if the agent has been closed.
  def load_history(messages : Array(Message)) : Nil
    @state_mutex.synchronize { raise ClosedError.new if @closed }
    @history.lock { |h| h.clear; h.concat(messages) }
  end

  # Serialise the current session fields into an open JSON object.
  # Call this inside a `json.object` block managed by the caller.
  #
  # Thread-safe; acquires @history and @registered_tools internally.
  #
  # ```
  # JSON.build do |json|
  #   json.object do
  #     json.field "hero", hero
  #     agent.dump(json)
  #   end
  # end
  # ```
  def dump(json : JSON::Builder) : Nil
    result = snapshot_session

    json.field "version", 1
    json.field "session_id", result.session_id
    json.field "cache_key", result.cache_key
    json.field "history", result.history

    # Persist only the names of enabled tools.
    # The actual tool definitions (with callbacks) are application code
    # and must be re-registered before load.
    tools = result.enabled_tools
    unless tools.empty?
      json.field "enabled_tools", tools
    end
  end

  # Serialise the current session to a JSON string.
  # Includes session_id, cache_key, and the full message history.
  # The output is suitable for later use with `Agent.load`.
  #
  # ```
  # File.write("session.json", agent.dump)
  # ```
  def dump : String
    JSON.build do |json|
      json.object do
        dump(json)
      end
    end
  end

  # Internal: fetch session snapshot.
  # Replaces the earlier channel-based DumpRequest round-trip.
  private def snapshot_session : DumpResult
    history_dup = @history.lock(&.dup)
    enabled_names = @registered_tools.lock(&.select { |_, v| v[:enabled] }.keys)
    DumpResult.new(
      session_id: @session_id,
      cache_key: @cache_key,
      history: history_dup,
      enabled_tools: enabled_names,
    )
  end

  # Result carrier for session snapshot.
  private record DumpResult,
    session_id : String,
    cache_key : String,
    history : Array(Message),
    enabled_tools : Array(String)

  # Create an Agent and restore session state from previously dumped data.
  #
  # Convenience shorthand equivalent to:
  # ```
  # agent = Agent.new(config, provider: provider)
  # agent.register_tool(...)
  # agent.load(data)
  # ```
  #
  # Accepts a raw JSON string (shorthand) or a pre-parsed `JSON::Any` hash.
  # Raises `Agent::SessionLoadError` if the session data is corrupt.
  def self.load(config : Config, data : String | JSON::Any, provider : Provider::Base? = nil) : Agent
    agent = new(config, provider: provider)
    agent.load(data)
    agent
  end

  # ---------------------------------------------------------------------------
  # Internal
  # ---------------------------------------------------------------------------

  private def build_messages(history : Array(Message), msgs_to_append : Array(Message)) : Array(Message)
    msgs = [] of Message

    if (sys = @config.system_prompt) && !sys.empty?
      msgs << Message.new(role: Role::System, content: sys)
    end

    msgs.concat(history)
    msgs.concat(msgs_to_append)
    msgs
  end

  private def run_loop : Nil
    loop do
      request = @request_channel.receive
      case request
      in AskRequest
        process_request_loop(request)
      end
    end
  rescue Channel::ClosedError
    # agent fiber exits on close — any fiber blocked in a send to the
    # request channel will also see ClosedError and raise to its caller.
  ensure
    discard_connection
    @idle.try(&.[0].close)
    @provider.close
  end

  # Process a request with automatic tool resolution.
  # When the model returns tool calls and auto_execute_tools is enabled,
  # registered tools are executed inline and the result is sent back to the
  # model — all within this fiber, without returning to the caller.
  #
  # @history and @registered_tools are accessed through Sync::Exclusive.
  # The long HTTP call (http_post_stream) happens outside any lock.
  private def process_request_loop(request : AskRequest) : Nil
    response = request.response
    tools = request.tools
    max_iter = @config.max_tool_iterations
    iteration = 0
    start_size : Int32? = nil

    total_usage = Usage.new

    begin
      # Append new messages to history under the lock, then snapshot for the HTTP call.
      history_snapshot = @history.lock do |h|
        close_dangling_tool_calls(h, request.new_messages)
        start_size = h.size
        h.concat(request.new_messages)
        h.dup
      end
      messages = build_messages(history_snapshot, [] of Message)

      loop do
        iteration += 1

        # Pre-flight bail-out checks (closed / cancelled / iteration limit).
        # Returns true if the loop should break.
        if preflight_bailout?(response, iteration, max_iter, total_usage)
          break
        end

        response.chunk_handler = ->(chunk : Response::Chunk) {
          @handlers.decorate(ChunkContext.new(chunk), &.chunk)
        }
        msg, usage, finish_reason = http_post_stream(messages, tools, response, total_usage)
        total_usage = total_usage + usage

        if stopped?(response)
          handle_cancellation(msg, response, total_usage)
          break
        end

        # On a genuine error (network/API/JSON), http_post_stream already called
        # response.finish_with_error.
        if response.error?
          rollback_failed_turn(start_size, request.new_messages.size)
          break
        end

        # Append the assistant message to history under the lock.
        @history.lock { |h| h << msg }

        tool_calls, hand_back = auto_tool_calls(msg, tools)
        if tool_calls.empty?
          trim_history!
          response.finish(msg, total_usage, finish_reason: finish_reason)
          break
        end

        results = execute_registered_tools(tool_calls, response)
        @history.lock(&.concat(results))

        # History keeps the whole message; the caller's #ask(tool_results) completes it.
        unless hand_back.empty?
          handed = Message.new(
            role: msg.role, content: msg.content, content_parts: msg.content_parts, tool_calls: hand_back,
            reasoning: msg.reasoning, provider_data: msg.provider_data,
          )
          response.finish(handed, total_usage, finish_reason: finish_reason)
          break
        end

        history_snapshot = @history.lock(&.dup)
        messages = build_messages(history_snapshot, [] of Message)
      end
    rescue ex
      # An exception escaping here would kill the fiber and hang every caller.
      Log.error(exception: ex) { "Agent: request failed" } unless ex.is_a?(Agent::Error)
      err = ex.is_a?(Agent::Error) ? ex : Agent::Error.new(ex.message || ex.class.name, cause: ex)
      rollback_failed_turn(start_size, request.new_messages.size) unless response.finished?
      response.finish_with_error(err, total_usage)
    end
  end

  # Only a turn with no reply yet is rolled back: after one, tools may have run.
  private def rollback_failed_turn(start_size : Int32?, added : Int32) : Nil
    return unless start_size
    @history.lock { |h| h.pop(h.size - start_size) if start_size < h.size <= start_size + added }
  end

  # Answers unanswered tool calls so the next request is valid (the caller
  # skipped #ask(tool_results), or a turn failed midway).
  private def close_dangling_tool_calls(history : Array(Message), incoming : Array(Message)) : Nil
    idx = history.rindex { |m| m.role == Role::Assistant } || return
    calls = history[idx].tool_calls || return

    pos = idx + 1
    answered = Set(String).new
    while pos < history.size && history[pos].role == Role::Tool
      history[pos].tool_call_id.try { |id| answered << id }
      pos += 1
    end
    incoming.each { |m| m.tool_call_id.try { |id| answered << id } if m.role == Role::Tool }

    calls.each do |tc|
      next if answered.includes?(tc.id)
      history.insert(pos, Message.tool_result(tc, "Error: this tool call was not completed", is_error: true))
      pos += 1
    end
  end

  # {run, hand back}. Calls to an unknown tool run, to get an error result.
  private def auto_tool_calls(msg : Message, tools : Array(Tool)?) : {Array(ToolCall), Array(ToolCall)}
    none = {[] of ToolCall, [] of ToolCall}
    tool_calls = msg.tool_calls
    return none if tool_calls.nil? || tool_calls.empty? || !@config.auto_execute_tools?

    enabled = @registered_tools.lock do |t|
      next if t.empty?
      t.select { |_, v| v[:enabled] }.keys.to_set
    end
    return none unless enabled

    request_names = tools.try(&.map(&.function.name).to_set) || Set(String).new
    tool_calls.partition { |tc| enabled.includes?(tc.name) || !request_names.includes?(tc.name) }
  end

  # Preserve the canceled turn in history.
  #
  # Cancellation is a user-initiated abort, not a failure: whatever assistant
  # content was streamed before the cancel is real conversation context and is
  # appended to history so the next #ask has continuity (the user's question
  # was already appended at the start of #process_request_loop and is kept).
  # Tool calls are dropped: they never ran, and their arguments may be cut off.
  private def handle_cancellation(partial_msg : Message, response : Response, usage : Usage) : Nil
    kept = if partial_msg.has_tool_calls?
             Message.new(role: Role::Assistant, content: partial_msg.content, reasoning: partial_msg.reasoning)
           else
             partial_msg
           end
    @history.lock { |h| h << kept } unless kept.content.nil?
    trim_history!
    response.finish_with_error(stop_error(response), usage)
  end

  private def closed? : Bool
    @state_mutex.synchronize { @closed }
  end

  private def stopped?(response : Response) : Bool
    response.cancelled? || closed?
  end

  private def stop_error(response : Response) : Agent::Error
    response.cancelled? ? CancelledError.new : ClosedError.new
  end

  # Checks performed at the top of each tool-resolution iteration.
  # Returns true (and finishes the response) if the loop should break.
  private def preflight_bailout?(response : Response, iteration : Int32, max_iter : Int32?, usage : Usage) : Bool
    if stopped?(response)
      response.finish_with_error(stop_error(response), usage)
      return true
    end

    if max_iter && iteration > max_iter
      err_msg = "tool call iteration limit (#{max_iter}) exceeded"
      response.finish_with_error(ToolLoopError.new(max_iter, err_msg), usage)
      return true
    end

    false
  end

  # Trim history to respect max_history config, applied only after a
  # complete user->assistant turn (not during intermediate tool-call steps).
  #
  # Whole turns (a user message up to the next) are dropped, so no tool
  # result loses the assistant message that called it.
  private def trim_history! : Nil
    @history.replace do |h|
      max = @config.max_history
      next h unless max && max > 0

      starts = [] of Int32
      h.each_with_index { |m, idx| starts << idx if m.role == Role::User }
      next h if starts.size <= max

      first_kept = starts[starts.size - max]
      h[first_kept..]
    end
  end

  private def execute_registered_tools(tool_calls : Array(ToolCall), response : Response) : Array(Message)
    tool_calls.map { |tc| execute_tool_call(tc, response) }
  end

  private def execute_tool_call(tc : ToolCall, response : Response) : Message
    if response.cancelled?
      return skipped_tool_call(tc, response, :cancelled, "Error: cancelled before this tool ran")
    elsif closed?
      return skipped_tool_call(tc, response, :closed, "Error: the agent was closed before this tool ran")
    end

    entry = @registered_tools.lock { |t| t[tc.name]? }
    if entry.nil? || !entry[:enabled]
      return skipped_tool_call(tc, response, :not_available, "Error: tool '#{tc.name}' is not available")
    end

    # Parse the JSON arguments string into a hash for the callback.
    args_hash = begin
      JSON.parse(tc.arguments).as_h? || {} of String => JSON::Any
    rescue JSON::ParseException
      return skipped_tool_call(tc, response, :invalid_arguments, "Error parsing arguments for tool '#{tc.name}': invalid JSON")
    end

    # Validate arguments against the tool's parameter schema.
    if params_schema = entry[:tool].function.parameters
      errors = validate_tool_args(tc.name, args_hash, params_schema)
      unless errors.empty?
        return skipped_tool_call(tc, response, :invalid_arguments, "Error validating arguments for tool '#{tc.name}': #{errors.join("; ")}")
      end
    end

    @handlers.decorate(ToolCallContext.new(tc, response)) do |ctx|
      run_tool(entry, ctx, args_hash)
    end
  end

  private def skipped_tool_call(tc : ToolCall, response : Response, skip : ToolCallContext::Skip, text : String) : Message
    @handlers.decorate(ToolCallContext.new(tc, response, skip)) do |ctx|
      Message.tool_result(ctx.tool_call, text, is_error: true)
    end
  end

  private def run_tool(entry, ctx : ToolCallContext, args_hash : Hash(String, JSON::Any)) : Message
    tc = ctx.tool_call
    cb = entry[:callback]
    return Message.tool_result(tc, "Error executing tool '#{tc.name}': no callback registered", is_error: true) unless cb

    begin
      Message.tool_result(tc, cb.call(args_hash))
    rescue ex
      ctx.error = ex
      Log.error(exception: ex) { "Agent: tool '#{tc.name}' raised" } unless ex.is_a?(ToolError)
      Message.tool_result(tc, "Error executing tool '#{tc.name}': #{ex.message.presence || ex.class.name}", is_error: true)
    end
  end

  # Validate tool call arguments against the tool's parameter JSON Schema.
  # Returns an array of error messages (empty = valid).
  private def validate_tool_args(tool_name : String, args : Hash(String, JSON::Any), schema : Hash(String, JSON::Any)) : Array(String)
    errors = [] of String

    props = schema["properties"]?.try(&.as_h?) || {} of String => JSON::Any
    required = schema["required"]?.try(&.as_a?.try(&.map(&.as_s))) || [] of String

    # Check required fields are present.
    required.each do |field|
      unless args.has_key?(field)
        errors << "Missing required field '#{field}'"
      end
    end

    # Check that all provided arguments have known types.
    args.each do |key, value|
      next unless prop = props[key]?

      # `as_s?` (not `as_s`): a schema may declare `type` as an array of
      # alternatives (e.g. ["string", "null"]); casting that to String would
      # raise here and kill the agent fiber.
      expected = prop["type"]?.try(&.as_s?)
      next unless expected

      actual = type_name(value)
      if actual && !type_matches?(actual, expected)
        errors << "Field '#{key}' expected type '#{expected}', got '#{actual}'"
      end

      errors.concat(array_item_errors(key, value, prop)) if actual == "array"
    end

    errors
  end

  # Validate array element types against a property schema's `items` type.
  private def array_item_errors(key : String, value : JSON::Any, prop : JSON::Any) : Array(String)
    errors = [] of String
    return errors unless elements = value.as_a?

    items = prop["items"]?.try(&.as_h?)
    item_type = items.try { |h| h["type"]?.try(&.as_s?) }
    return errors unless item_type

    elements.each_with_index do |item, index|
      item_actual = type_name(item)
      if item_actual && !type_matches?(item_actual, item_type)
        errors << "Field '#{key}' expected array items of type '#{item_type}', got '#{item_actual}' at index #{index}"
      end
    end

    errors
  end

  private def type_matches?(actual_type : String, expected_type : String) : Bool
    case expected_type
    when "integer"
      actual_type == "integer" || actual_type == "number"
    when "number"
      actual_type == "integer" || actual_type == "number"
    when "array"
      actual_type == "array"
    when "object"
      actual_type == "object"
    when "string"
      actual_type == "string"
    when "boolean"
      actual_type == "boolean"
    when "null"
      actual_type == "null"
    else
      true
    end
  end

  # Return the JSON type name of a JSON::Any value.
  private def type_name(value : JSON::Any) : String?
    case value.raw
    when String
      "string"
    when Int64, Int32, Int16, Int8
      "number"
    when Float64, Float32
      "number"
    when Bool
      "boolean"
    when Array
      "array"
    when Hash
      "object"
    when Nil
      # JSON null is a real type: a property declaring `type` never accepts
      # null (JSON Schema), so it must be reported and fail the type check
      # like any other mismatch instead of passing validation silently.
      "null"
    end
  end

  # Returns the combined tool list: per-request tools merged with registered tools.
  # Registered tools take precedence over per-request tools with the same name.
  private def combined_tools(tools : Array(Tool)?) : Array(Tool)?
    enabled_reg = @registered_tools.lock { |t| t.select { |_, v| v[:enabled] } }

    if enabled_reg.empty?
      tools
    else
      reg = enabled_reg.values.map(&.[:tool])

      if tools
        # Filter out per-request tools whose name collides with enabled registered tools
        filtered = tools.reject { |t| enabled_reg.has_key?(t.function.name) }
        filtered + reg
      else
        reg
      end
    end
  end

  # Perform the HTTP POST to the provider and parse the streaming response.
  # This is a thin shim that delegates to the provider for wire-format concerns.
  #
  # Per-read SSE timeouts (first-byte vs idle) come from `Agent::Config` and
  # are applied both to the HTTP client (so the underlying socket honours them)
  # and threaded through to `Provider#parse_stream` (which can re-apply per
  # read). `IO::TimeoutError` and `IdleTimeoutError` are caught here and surface
  # as `Agent::IdleTimeoutError` via the response's error path, mirroring the
  # `CancelledError` recovery (rebuild the connection, keep the partial msg).
  private def http_post_stream(
    messages : Array(Message),
    tools : Array(Tool)?,
    response : Response,
    turn_usage : Usage,
  ) : {Message, Usage, String?}
    @handlers.decorate(TurnContext.new(messages, tools)) do |ctx|
      all_tools = combined_tools(ctx.tools)
      req = @provider.build_request(ctx.messages, all_tools)
      post_with_retries(req, response, turn_usage)
    end
  end

  # Nothing is retried once output has streamed.
  private def post_with_retries(
    req : NamedTuple(path: String, headers: HTTP::Headers, body: String),
    response : Response,
    turn_usage : Usage,
  ) : {Message, Usage, String?}
    first_byte_timeout, idle_timeout = request_timeouts(req[:body].bytesize)
    read_timeout = socket_read_timeout(req[:body].bytesize)
    attempt = 0

    loop do
      partial_msg = nil
      accepted = false
      chunks_before = response.chunks_pushed

      begin
        raise stop_error(response) if stopped?(response)

        result = connection(read_timeout, fresh: attempt > 0).post(req[:path], req[:headers], req[:body]) do |http_resp|
          raise api_error(http_resp) unless http_resp.status.ok?
          accepted = true

          msg, usage, finish_reason = @provider.parse_stream(
            http_resp.body_io,
            response,
            -> { stopped?(response) },
            first_byte_timeout: first_byte_timeout,
            idle_timeout: idle_timeout,
          )

          # The partial message is kept for history.
          if stopped?(response)
            partial_msg = msg
            raise stop_error(response)
          end

          {msg, usage, finish_reason}
        end
        release_connection
        return result
      rescue ex
        ex = stream_failure(ex) if accepted
        # This call's chunks only: an earlier call of the tool loop may have streamed.
        output = response.chunks_pushed != chunks_before
        delay = retry_delay(ex, attempt) unless output || stopped?(response)
        return handle_post_error(ex, response, partial_msg, first_byte_timeout, idle_timeout, turn_usage) unless delay

        attempt += 1
        discard_connection
        wait_unless_stopped(delay, response)
      end
    end
  end

  private def stream_failure(ex : Exception) : Exception
    case ex
    when Agent::Error, IO::TimeoutError
      ex
    when IO::Error, OpenSSL::Error
      StreamError.new("connection lost during the stream: #{ex.message}", cause: ex, retryable: true)
    else
      StreamError.new("could not read the stream: #{ex.message || ex.class.name}", cause: ex)
    end
  end

  private def retry_delay(ex : Exception, attempt : Int32) : Time::Span?
    return if attempt >= @config.max_retries
    return unless retryable?(ex)

    if ex.is_a?(ApiError) && (wait = ex.retry_after)
      return wait <= @config.retry_max_delay ? wait : nil
    end
    backoff = @config.retry_base_delay * (2 ** attempt) * Random.rand(0.5..1.0)
    backoff < @config.retry_max_delay ? backoff : @config.retry_max_delay
  end

  # A slow provider isn't retried (it doubles a long wait), nor a bad
  # certificate; a TLS session the peer cut off is.
  private def retryable?(ex : Exception) : Bool
    case ex
    when ApiError, StreamError then ex.retryable?
    when IO::TimeoutError      then ex.message.try(&.downcase.starts_with?("connect timed out")) || false
    when IO::Error             then true
    when OpenSSL::SSL::Error   then ex.underlying_eof?
    else                            false
    end
  end

  private def wait_unless_stopped(delay : Time::Span, response : Response) : Nil
    deadline = Time.instant + delay
    while !stopped?(response) && (left = deadline - Time.instant) > Time::Span.zero
      sleep(left < 50.milliseconds ? left : 50.milliseconds)
    end
  end

  private def api_error(http_resp : HTTP::Client::Response) : ApiError
    body = IO::Memory.new
    if io = http_resp.body_io?
      begin
        IO.copy(io, body, ApiError::BODY_LIMIT)
      rescue IO::Error
        # keep what was read
      end
    end
    text = body.to_s

    message = "#{http_resp.status_code} #{http_resp.status_message}"
    if detail = provider_error_message(text)
      message += ": #{detail}"
    end
    ApiError.new(http_resp.status_code, message, body: text.presence, headers: http_resp.headers)
  end

  private def provider_error_message(text : String) : String?
    error = JSON.parse(text).as_h?.try(&.["error"]?) || return
    error.as_s? || error.as_h?.try(&.["message"]?).try(&.as_s?)
  rescue JSON::ParseException
    nil
  end

  # Centralised error handler for #http_post_stream. Dispatches on the
  # exception type, decorates it through the handler chain, calls
  # `response.finish_with_error`, and returns the canonical error tuple to the
  # caller (preserving any partial assistant message captured before the
  # failure).
  private def handle_post_error(
    ex : Exception,
    response : Response,
    partial_msg : Message?,
    first_byte_timeout : Time::Span?,
    idle_timeout : Time::Span,
    turn_usage : Usage,
  ) : {Message, Usage, String?}
    # An unread body would be read as the next reply ("Unsupported HTTP version").
    discard_connection

    # A forced close makes the read fail; report it as the close.
    if stopped?(response) && !ex.is_a?(CancelledError | ClosedError)
      ex = stop_error(response)
      partial_msg ||= Message.new(role: Role::Assistant)
    end

    case ex
    when CancelledError, ClosedError, IdleTimeoutError
      err = @handlers.decorate(ErrorContext.new(ex)) { |c| c.error.as(Agent::Error) }
      response.finish_with_error(err, turn_usage)
      error_tuple(err, partial_msg)
    when IO::TimeoutError
      # Defensive fallback: the parser wraps its IO reads and raises
      # IdleTimeoutError directly, but other IO operations in this shim (eg.
      # request body upload) might still raise IO::TimeoutError. Recover the
      # same way as IdleTimeoutError with phase inferred from partial_msg.
      phase = partial_msg.nil? ? :first_byte : :idle
      err = @handlers.decorate(ErrorContext.new(ex)) do |c|
        IdleTimeoutError.new(phase, first_byte_timeout || idle_timeout, cause: c.error)
      end
      response.finish_with_error(err, turn_usage)
      error_tuple(err, partial_msg)
    when Agent::Error
      err = @handlers.decorate(ErrorContext.new(ex)) { |c| c.error.as(Agent::Error) }
      response.finish_with_error(err, turn_usage)
      error_tuple(err)
    else
      err = @handlers.decorate(ErrorContext.new(ex)) do |c|
        ConnectionError.new(c.error.message || c.error.class.name, cause: c.error)
      end
      response.finish_with_error(err, turn_usage)
      error_tuple(err)
    end
  end

  private def request_timeouts(prompt_bytes : Int) : {Time::Span?, Time::Span}
    {@config.compute_first_byte_timeout(prompt_bytes), @config.idle_byte_timeout}
  end

  # Set on the socket for the whole call: a chunked body IO has no setter.
  private def socket_read_timeout(prompt_bytes : Int) : Time::Span?
    positive = ->(t : Time::Span?) { t if t && t > Time::Span.zero }
    positive.call(@config.effective_read_timeout(prompt_bytes)) || positive.call(@config.read_timeout)
  end

  # Build the canonical error return tuple for #http_post_stream: an assistant
  # message whose content is the prefix-decorated error message, plus empty
  # usage and nil finish_reason. If `partial` is provided (e.g. a partial
  # assistant message captured before cancellation / timeout), it is
  # preserved so the caller can keep any streamed tokens in history.
  private def error_tuple(err : Agent::Error, partial : Message? = nil) : {Message, Usage, String?}
    msg = partial || Message.new(role: Role::Assistant, content: "Agent error: #{err.message || err.class.name}")
    {msg, Usage.new, nil}
  end

  # Providers and proxies drop idle connections after a minute or so.
  private IDLE_TIMEOUT = 45.seconds

  # A retry opens a new one: the kept one may be as dead as the one that failed.
  private def connection(read_timeout : Time::Span?, fresh : Bool = false) : Connection
    discard_connection
    kept, @idle = @idle, nil
    if kept
      conn, since = kept
      if !fresh && Time.instant - since <= IDLE_TIMEOUT && conn.usable?
        conn.read_timeout = read_timeout
        return in_flight(conn)
      end
      conn.close
    end
    connect_timeout = @config.connect_timeout.try { |t| t if t > Time::Span.zero }
    in_flight(Connection.open(@provider.base_uri, tls, read_timeout, connect_timeout))
  end

  # A close while connecting found no socket to shut down: don't send.
  private def in_flight(conn : Connection) : Connection
    closed = @state_mutex.synchronize { @closed.tap { @connection = conn unless @closed } }
    return conn unless closed
    conn.close
    raise ClosedError.new
  end

  private def release_connection : Nil
    conn = @state_mutex.synchronize { @connection.tap { @connection = nil } } || return
    if conn.closed?
      conn.close
    else
      @idle = {conn, Time.instant}
    end
  end

  private def discard_connection : Nil
    @state_mutex.synchronize { @connection.tap { @connection = nil } }.try(&.close)
  end

  # Built once: it loads the system's certificates.
  private def tls : OpenSSL::SSL::Context::Client
    @tls ||= OpenSSL::SSL::Context::Client.new
  end
end
