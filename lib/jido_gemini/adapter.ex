defmodule Jido.Gemini.Adapter do
  @moduledoc """
  `Jido.Harness.Adapter` implementation for Gemini CLI.
  """

  @behaviour Jido.Harness.Adapter

  require Logger

  alias GeminiCliSdk.Options
  alias Jido.Harness.{Capabilities, Event, RunRequest, RuntimeContract}
  alias Jido.Gemini.Mapper

  @option_keys [
    :model,
    :yolo,
    :approval_mode,
    :sandbox,
    :resume,
    :extensions,
    :include_directories,
    :allowed_tools,
    :allowed_mcp_server_names,
    :debug,
    :output_format,
    :cwd,
    :env,
    :settings,
    :system_prompt,
    :timeout_ms
  ]

  @impl true
  @spec id() :: atom()
  def id, do: :gemini

  @impl true
  @spec capabilities() :: map()
  def capabilities do
    %Capabilities{
      streaming?: true,
      tool_calls?: true,
      tool_results?: true,
      thinking?: false,
      usage?: true,
      cancellation?: false
    }
  end

  @impl true
  @spec run(RunRequest.t(), keyword()) :: {:ok, Enumerable.t()} | {:error, term()}
  def run(%RunRequest{} = request, opts \\ []) when is_list(opts) do
    mode = Keyword.get(opts, :mode, :acp)

    case mode do
      :acp -> run_acp(request, opts)
      :one_shot -> run_one_shot(request, opts)
    end
  rescue
    e in [ArgumentError] ->
      {:error, {:gemini_invalid_request, Exception.message(e)}}
  end

  defp run_one_shot(%RunRequest{} = request, opts) do
    with {:ok, options} <- build_options(request, opts) do
      stream =
        sdk_module()
        |> apply(:execute, [request.prompt, options])
        |> Stream.transform(nil, &map_event_transform/2)

      {:ok, stream}
    end
  end

  defp run_acp(%RunRequest{} = request, opts) do
    alias Jido.Harness.Connection
    alias Jido.Gemini.ACP.ConnectionProtocol

    transport = Keyword.get(opts, :transport)
    session_id = "gemini-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
    cwd = request.cwd || File.cwd!()
    prompt = request.prompt || ""
    timeout_ms = request.timeout_ms || to_timeout(minute: 10)

    conn_opts =
      case transport do
        {_mod, transport_opts} ->
          socket = Keyword.fetch!(transport_opts, :socket)
          [protocol: ConnectionProtocol, io: socket, permission_handler: :auto_approve]

        nil ->
          [protocol: ConnectionProtocol, cwd: cwd, permission_handler: :auto_approve]
      end

    stream =
      Stream.resource(
        fn ->
          {:ok, conn} = Connection.start_link(conn_opts)
          Process.monitor(conn)

          # Explicit initialize — protocol returns nil for auto-init so we control timing
          case Connection.call_rpc(conn, "initialize", ConnectionProtocol.init_params(), :initialize, to_timeout(minute: 1)) do
            {:ok, _} -> :ok
            {:error, err} -> Logger.warning("[gemini-acp] Initialize warning: #{inspect(err)}")
          end

          case Connection.call_rpc(conn, "session/new", %{"cwd" => cwd, "mcpServers" => []}, :new_session, to_timeout(minute: 1)) do
            {:ok, sid} ->
              :ok = Connection.subscribe(conn, sid)

              # Async prompt — result arrives as {:connection_event, sid, {:prompt_result, ...}}
              parent = self()

              Task.start(fn ->
                case Connection.call_rpc(conn, "session/prompt", %{
                       "sessionId" => sid,
                       "prompt" => [%{"type" => "text", "text" => prompt}]
                     }, {:prompt, sid}, timeout_ms) do
                  {:error, error} ->
                    send(parent, {:connection_event, sid, {:prompt_result, {:error, error}}})

                  _ ->
                    :ok
                end
              end)

              started = Event.new!(%{
                type: :session_started,
                provider: :gemini,
                session_id: session_id,
                timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
                payload: %{"session_id" => session_id, "acp_session_id" => sid},
                raw: nil
              })

              %{conn: conn, session_id: session_id, acp_session_id: sid,
                pending: [started], done: false}

            {:error, err} ->
              Logger.error("[gemini-acp] new_session failed: #{inspect(err)}")
              Connection.stop(conn)

              error_event = Event.new!(%{
                type: :session_failed,
                provider: :gemini,
                session_id: session_id,
                timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
                payload: %{"error" => inspect(err)},
                raw: err
              })

              %{conn: nil, session_id: session_id, acp_session_id: nil,
                pending: [error_event], done: true}
          end
        end,
        fn
          %{done: true} = state ->
            {:halt, state}

          %{pending: [e | rest]} = state ->
            {[e], %{state | pending: rest}}

          state ->
            receive do
              {:connection_event, _sid, {:session_update, update}} ->
                events = map_session_update(update, state.session_id)
                {events, state}

              {:connection_event, _sid, {:connection_exit, _code}} ->
                {:halt, %{state | done: true}}

              {:connection_event, _sid, {:prompt_result, {:ok, result}}} ->
                usage = get_in(result, ["_meta", "quota", "token_count"]) || %{}
                completed = Event.new!(%{
                  type: :session_completed,
                  provider: :gemini,
                  session_id: state.session_id,
                  timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
                  payload: %{
                    "stopReason" => result["stopReason"],
                    "inputTokens" => usage["input_tokens"],
                    "outputTokens" => usage["output_tokens"]
                  },
                  raw: result
                })
                {[completed], %{state | done: true}}

              {:connection_event, _sid, {:prompt_result, {:error, err}}} ->
                error_event = Event.new!(%{
                  type: :session_failed,
                  provider: :gemini,
                  session_id: state.session_id,
                  timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
                  payload: %{"error" => inspect(err)},
                  raw: err
                })
                {[error_event], %{state | done: true}}

              {:DOWN, _, :process, pid, _} when pid == state.conn ->
                {:halt, %{state | done: true}}
            after
              timeout_ms ->
                {:halt, %{state | done: true}}
            end
        end,
        fn state ->
          if state[:conn] && Process.alive?(state.conn) do
            Connection.stop(state.conn)
          end
        end
      )

    {:ok, stream}
  end

  defp map_event_transform(event, session_id) do
    current_session_id =
      case event do
        %{session_id: sid} when is_binary(sid) and sid != "" -> sid
        _ -> session_id
      end

    case mapper_module().map_event(event, current_session_id) do
      {:ok, events} when is_list(events) ->
        {events, current_session_id}

      {:error, reason} ->
        {[mapper_error_event(reason)], current_session_id}
    end
  end

  # Map ACP sessionUpdate notifications to Harness Events
  defp map_session_update(update, session_id) do
    ts = DateTime.utc_now() |> DateTime.to_iso8601()
    update_type = update["sessionUpdate"]

    case update_type do
      "agent_message_chunk" ->
        content = update["content"]
        text = if is_map(content) and content["type"] == "text", do: content["text"], else: ""

        if text != "" do
          [Event.new!(%{type: :output_text_delta, provider: :gemini, session_id: session_id,
            timestamp: ts, payload: %{"text" => text, "chunkContent" => text}, raw: update})]
        else
          []
        end

      "agent_thought_chunk" ->
        content = update["content"]
        text = if is_map(content), do: content["text"], else: ""

        if text != "" do
          [Event.new!(%{type: :thinking_delta, provider: :gemini, session_id: session_id,
            timestamp: ts, payload: %{"reasoningText" => text}, raw: update})]
        else
          []
        end

      "tool_call" ->
        [Event.new!(%{type: :tool_use_start, provider: :gemini, session_id: session_id,
          timestamp: ts,
          payload: %{
            "toolName" => update["title"] || update["toolCallId"],
            "toolCallId" => update["toolCallId"],
            "status" => update["status"]
          }, raw: update})]

      "tool_call_update" ->
        status = update["status"]
        if status in ["completed", "error"] do
          [Event.new!(%{type: :tool_use_end, provider: :gemini, session_id: session_id,
            timestamp: ts,
            payload: %{
              "toolCallId" => update["toolCallId"],
              "status" => status,
              "result" => update["content"]
            }, raw: update})]
        else
          []
        end

      "user_message_chunk" ->
        # Echo of user input — skip
        []

      "plan" ->
        [Event.new!(%{type: :provider_event, provider: :gemini, session_id: session_id,
          timestamp: ts, payload: Map.put(update, "event_type", "gemini_plan"), raw: update})]

      _ ->
        [Event.new!(%{type: :provider_event, provider: :gemini, session_id: session_id,
          timestamp: ts, payload: Map.put(update, "event_type", update_type || "unknown"), raw: update})]
    end
  end

  @impl true
  @spec runtime_contract() :: RuntimeContract.t()
  def runtime_contract do
    RuntimeContract.new!(%{
      provider: :gemini,
      host_env_required_any: [
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "GOOGLE_GENAI_USE_VERTEXAI",
        "GOOGLE_GENAI_USE_GCA"
      ],
      host_env_required_all: [],
      sprite_env_forward: [
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "GOOGLE_GENAI_USE_VERTEXAI",
        "GOOGLE_GENAI_USE_GCA",
        "GOOGLE_CLOUD_PROJECT",
        "GOOGLE_CLOUD_LOCATION",
        "GH_TOKEN",
        "GITHUB_TOKEN"
      ],
      sprite_env_injected: %{
        "GH_PROMPT_DISABLED" => "1",
        "GIT_TERMINAL_PROMPT" => "0"
      },
      runtime_tools_required: ["gemini"],
      compatibility_probes: [
        %{
          "name" => "gemini_help_stream_json",
          "command" => "gemini --help",
          "expect_all" => ["--output-format", "stream-json"]
        }
      ],
      install_steps: [
        %{
          "tool" => "gemini",
          "when_missing" => true,
          "command" =>
            "if command -v npm >/dev/null 2>&1; then npm install -g @google/gemini-cli; else echo 'npm not available'; exit 1; fi"
        }
      ],
      auth_bootstrap_steps: [],
      triage_command_template:
        "if command -v timeout >/dev/null 2>&1; then timeout 120 gemini --output-format stream-json \"{{prompt}}\"; else gemini --output-format stream-json \"{{prompt}}\"; fi",
      coding_command_template:
        "if command -v timeout >/dev/null 2>&1; then timeout 180 gemini --output-format stream-json --approval-mode yolo \"{{prompt}}\"; else gemini --output-format stream-json --approval-mode yolo \"{{prompt}}\"; fi",
      success_markers: [
        %{"type" => "result", "status" => "success"}
      ]
    })
  end

  defp build_options(%RunRequest{} = request, opts) do
    metadata =
      request.metadata
      |> Map.get("gemini", Map.get(request.metadata, :gemini, %{}))
      |> normalize_map_keys()

    request_attrs =
      %{
        model: request.model,
        cwd: request.cwd,
        timeout_ms: request.timeout_ms,
        system_prompt: request.system_prompt,
        allowed_tools: request.allowed_tools
      }
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Enum.into(%{})

    runtime_attrs =
      opts
      |> Keyword.take(@option_keys)
      |> Enum.into(%{})

    attrs =
      request_attrs
      |> Map.merge(metadata)
      |> Map.merge(runtime_attrs)
      |> Map.put_new(:output_format, "stream-json")

    {:ok, struct(Options, attrs)}
  rescue
    e in [KeyError, ArgumentError] ->
      {:error, {:gemini_option_error, Exception.message(e)}}
  end

  defp normalize_map_keys(map) when is_map(map) do
    Enum.reduce(map, %{}, fn
      {key, value}, acc when is_atom(key) ->
        if key in @option_keys, do: Map.put(acc, key, value), else: acc

      {key, value}, acc when is_binary(key) ->
        atom =
          @option_keys
          |> Enum.find(fn item -> Atom.to_string(item) == key end)

        if atom, do: Map.put(acc, atom, value), else: acc

      _, acc ->
        acc
    end)
  end

  defp normalize_map_keys(_), do: %{}

  defp mapper_error_event(reason) do
    Event.new!(%{
      type: :session_failed,
      provider: :gemini,
      session_id: nil,
      timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
      payload: %{"error" => inspect(reason)},
      raw: reason
    })
  end

  defp mapper_module do
    Application.get_env(:jido_gemini, :mapper_module, Mapper)
  end

  defp sdk_module do
    Application.get_env(:jido_gemini, :sdk_module, GeminiCliSdk)
  end
end
