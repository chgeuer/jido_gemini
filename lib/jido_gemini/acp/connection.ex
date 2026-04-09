defmodule Jido.Gemini.ACP.Connection do
  @moduledoc """
  GenServer managing a long-lived ACP (Agent Client Protocol) connection
  to the Gemini CLI subprocess.

  Spawns `gemini --acp` as a Port, sends JSON-RPC 2.0 requests over stdin
  (NDJSON framing), and receives responses/notifications from stdout.

  Protocol flow:
    1. initialize — handshake, register capabilities
    2. newSession — create session, get sessionId
    3. prompt — send prompt (reuse sessionId for multi-turn)
    4. sessionUpdate notifications — streaming chunks, tool calls
    5. requestPermission — tool approval (auto-approve or callback)

  Based on the ACP spec: https://agentclientprotocol.com
  """
  use GenServer
  require Logger

  @default_timeout to_timeout(minute: 2)

  defstruct [
    :port,
    :port_pid,
    :io_socket,
    :io_reader,
    buffer: <<>>,
    next_id: 1,
    pending_requests: %{},
    subscribers: %{},
    cli_path: nil,
    cwd: nil,
    permission_handler: :auto_approve
  ]

  # ── Public API ──

  def start_link(opts \\ []) do
    socket = Keyword.get(opts, :io)

    case GenServer.start_link(__MODULE__, opts, name: opts[:name]) do
      {:ok, pid} = ok ->
        if socket do
          :gen_tcp.controlling_process(socket, pid)
          GenServer.cast(pid, :start_io_reader)
        end
        ok

      error ->
        error
    end
  end

  @doc "Initialize the ACP connection (handshake)."
  def initialize(conn, timeout \\ @default_timeout) do
    GenServer.call(conn, :initialize, timeout)
  end

  @doc "Create a new session. Returns `{:ok, session_id}`."
  def new_session(conn, opts \\ %{}, timeout \\ @default_timeout) do
    GenServer.call(conn, {:new_session, opts}, timeout)
  end

  @doc "Send a prompt to an existing session (blocking — waits for response)."
  def prompt(conn, session_id, text, timeout \\ to_timeout(minute: 10)) do
    GenServer.call(conn, {:prompt, session_id, text}, timeout)
  end

  @doc "Send a prompt (non-blocking — response arrives as {:acp_event, sid, {:prompt_result, result}})."
  def send_prompt(conn, session_id, text) do
    GenServer.cast(conn, {:send_prompt, session_id, text})
  end

  @doc "Cancel an ongoing prompt."
  def cancel(conn, session_id, timeout \\ @default_timeout) do
    GenServer.call(conn, {:cancel, session_id}, timeout)
  end

  @doc "Subscribe the calling process to session events."
  def subscribe(conn, session_id) do
    GenServer.call(conn, {:subscribe, session_id, self()})
  end

  def stop(conn) do
    GenServer.stop(conn, :normal)
  end

  # ── GenServer Callbacks ──

  @impl true
  def init(opts) do
    case Keyword.get(opts, :io) do
      nil -> init_spawn_local(opts)
      socket -> init_with_io(socket, opts)
    end
  end

  defp init_spawn_local(opts) do
    cli_path = Keyword.get(opts, :cli_path) || resolve_gemini_path()
    cwd = Keyword.get(opts, :cwd) || File.cwd!()
    permission_handler = Keyword.get(opts, :permission_handler, :auto_approve)

    state = %__MODULE__{
      cli_path: cli_path,
      cwd: cwd,
      permission_handler: permission_handler
    }

    {:ok, state, {:continue, :start_connection}}
  end

  defp init_with_io(socket, opts) do
    permission_handler = Keyword.get(opts, :permission_handler, :auto_approve)

    state = %__MODULE__{
      io_socket: socket,
      permission_handler: permission_handler
    }

    # Defer reader start — socket ownership is transferred in start_link
    # after GenServer.start_link returns, then :start_io_reader is cast.
    {:ok, state}
  end

  @impl true
  def handle_continue(:start_connection, state) do
    args = ["--acp"]

    port_opts =
      [
        :binary,
        :exit_status,
        :use_stdio,
        {:args, args},
        :stream
      ] ++ if(state.cwd, do: [{:cd, to_charlist(state.cwd)}], else: [])

    port = Port.open({:spawn_executable, to_charlist(state.cli_path)}, port_opts)

    port_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    Logger.info("[gemini-acp] Started gemini --acp (PID #{port_pid})")
    {:noreply, %{state | port: port, port_pid: port_pid}}
  end

  @impl true
  def handle_cast(:start_io_reader, %{io_socket: socket} = state) when not is_nil(socket) do
    parent = self()

    reader =
      spawn_link(fn ->
        receive do
          :socket_ready ->
            io_reader_loop(socket, parent)
        after
          10_000 -> :timeout
        end
      end)

    _result = :gen_tcp.controlling_process(socket, reader)
    Kernel.send(reader, :socket_ready)
    {:noreply, %{state | io_reader: reader}}
  end

  def handle_cast(:start_io_reader, state), do: {:noreply, state}

  @impl true
  def handle_call(:initialize, from, state) do
    {id, state} = next_id(state)

    request = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => 1,
        "clientCapabilities" => %{
          "fs" => %{"readTextFile" => false, "writeTextFile" => false}
        }
      }
    }

    send_json(state, request)
    {:noreply, %{state | pending_requests: Map.put(state.pending_requests, id, {:initialize, from})}}
  end

  def handle_call({:new_session, opts}, from, state) do
    {id, state} = next_id(state)
    cwd = Map.get(opts, :cwd, state.cwd) || File.cwd!()

    request = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "session/new",
      "params" => %{
        "cwd" => cwd,
        "mcpServers" => Map.get(opts, :mcp_servers, [])
      }
    }

    send_json(state, request)
    {:noreply, %{state | pending_requests: Map.put(state.pending_requests, id, {:new_session, from})}}
  end

  def handle_call({:prompt, session_id, text}, from, state) do
    {id, state} = next_id(state)

    request = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "session/prompt",
      "params" => %{
        "sessionId" => session_id,
        "prompt" => [%{"type" => "text", "text" => text}]
      }
    }

    send_json(state, request)
    {:noreply, %{state | pending_requests: Map.put(state.pending_requests, id, {:prompt, from, session_id})}}
  end

  @impl true
  def handle_cast({:send_prompt, session_id, text}, state) do
    {id, state} = next_id(state)

    request = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "session/prompt",
      "params" => %{
        "sessionId" => session_id,
        "prompt" => [%{"type" => "text", "text" => text}]
      }
    }

    send_json(state, request)
    {:noreply, %{state | pending_requests: Map.put(state.pending_requests, id, {:prompt_async, session_id})}}
  end

  def handle_call({:cancel, session_id}, from, state) do
    {id, state} = next_id(state)

    request = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "session/cancel",
      "params" => %{"sessionId" => session_id}
    }

    send_json(state, request)
    {:noreply, %{state | pending_requests: Map.put(state.pending_requests, id, {:cancel, from})}}
  end

  def handle_call({:subscribe, session_id, pid}, _from, state) do
    subs = Map.update(state.subscribers, session_id, [pid], fn pids -> [pid | pids] end)
    {:reply, :ok, %{state | subscribers: subs}}
  end

  # ── Data from Port ──

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    process_data(state, data)
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = state) do
    Logger.info("[gemini-acp] Process exited with code #{code}")
    broadcast_all(state, {:acp_exit, code})
    {:stop, :normal, %{state | port: nil}}
  end

  # Data from external I/O socket
  def handle_info({:io_data, data}, %{io_socket: sock} = state) when not is_nil(sock) do
    process_data(state, data)
  end

  def handle_info(:io_closed, state) do
    Logger.info("[gemini-acp] I/O connection closed")
    broadcast_all(state, {:acp_exit, 0})
    {:stop, :normal, state}
  end

  def handle_info({:io_error, reason}, state) do
    Logger.error("[gemini-acp] I/O error: #{inspect(reason)}")
    {:stop, {:io_error, reason}, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{port: port}) when not is_nil(port) do
    Port.close(port)
  end

  def terminate(_reason, %{io_socket: sock}) when not is_nil(sock) do
    :gen_tcp.close(sock)
  end

  def terminate(_reason, _state), do: :ok

  # ── Internal ──

  defp process_data(state, data) do
    buffer = state.buffer <> data

    {lines, remaining} = split_lines(buffer)

    state = %{state | buffer: remaining}

    state =
      Enum.reduce(lines, state, fn line, st ->
        line = String.trim(line)

        if line == "" do
          st
        else
          case Jason.decode(line) do
            {:ok, msg} -> handle_jsonrpc(st, msg)
            {:error, _} ->
              Logger.debug("[gemini-acp] Non-JSON: #{String.slice(line, 0, 100)}")
              st
          end
        end
      end)

    {:noreply, state}
  end

  defp handle_jsonrpc(state, %{"id" => id, "result" => result}) do
    case Map.pop(state.pending_requests, id) do
      {{:initialize, from}, pending} ->
        GenServer.reply(from, {:ok, result})
        %{state | pending_requests: pending}

      {{:new_session, from}, pending} ->
        session_id = result["sessionId"]
        GenServer.reply(from, {:ok, session_id})
        %{state | pending_requests: pending}

      {{:prompt, from, _sid}, pending} ->
        GenServer.reply(from, {:ok, result})
        %{state | pending_requests: pending}

      {{:prompt_async, sid}, pending} ->
        broadcast(state, sid, {:prompt_result, {:ok, result}})
        %{state | pending_requests: pending}

      {{:cancel, from}, pending} ->
        GenServer.reply(from, :ok)
        %{state | pending_requests: pending}

      {nil, _} ->
        Logger.debug("[gemini-acp] Unexpected response id=#{id}")
        state
    end
  end

  defp handle_jsonrpc(state, %{"id" => id, "error" => error}) do
    case Map.pop(state.pending_requests, id) do
      {{:prompt_async, sid}, pending} ->
        broadcast(state, sid, {:prompt_result, {:error, error}})
        %{state | pending_requests: pending}

      {{_type, from}, pending} ->
        GenServer.reply(from, {:error, error})
        %{state | pending_requests: pending}

      {{_type, from, _sid}, pending} ->
        GenServer.reply(from, {:error, error})
        %{state | pending_requests: pending}

      {nil, _} ->
        Logger.warning("[gemini-acp] Error for unknown id=#{id}: #{inspect(error)}")
        state
    end
  end

  # Notifications (no id) — sessionUpdate, requestPermission
  defp handle_jsonrpc(state, %{"method" => "session/update", "params" => params}) do
    session_id = params["sessionId"]
    update = params["update"]
    broadcast(state, session_id, {:session_update, update})
    state
  end

  defp handle_jsonrpc(state, %{"method" => "session/request_permission", "params" => params, "id" => id}) do
    response =
      case state.permission_handler do
        :auto_approve ->
          option = Enum.find(params["options"] || [], fn o -> o["kind"] == "allow" end)
          option_id = (option && option["optionId"]) || hd(params["options"] || [%{}])["optionId"]
          %{"outcome" => %{"outcome" => "selected", "optionId" => option_id}}

        :deny ->
          option = Enum.find(params["options"] || [], fn o -> o["kind"] == "deny" end)
          option_id = (option && option["optionId"]) || "deny"
          %{"outcome" => %{"outcome" => "selected", "optionId" => option_id}}

        {:callback, fun} ->
          fun.(params)
      end

    reply = %{"jsonrpc" => "2.0", "id" => id, "result" => response}
    send_json(state, reply)

    broadcast(state, params["sessionId"], {:permission_request, params})
    state
  end

  defp handle_jsonrpc(state, msg) do
    Logger.debug("[gemini-acp] Unhandled: #{inspect(msg, limit: 200)}")
    state
  end

  defp send_json(%{io_socket: sock}, json) when not is_nil(sock) do
    payload = Jason.encode!(json) <> "\n"
    result = :gen_tcp.send(sock, payload)
    Logger.info("[gemini-acp] send_json (#{byte_size(payload)} bytes): #{inspect(result)}")
    result
  end

  defp send_json(%{port: port}, json) when not is_nil(port) do
    Port.command(port, Jason.encode!(json) <> "\n")
  end

  defp broadcast(state, session_id, event) do
    pids = Map.get(state.subscribers, session_id, []) ++ Map.get(state.subscribers, :all, [])
    for pid <- pids, Process.alive?(pid), do: Kernel.send(pid, {:acp_event, session_id, event})
  end

  defp broadcast_all(state, event) do
    state.subscribers
    |> Map.values()
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.each(fn pid ->
      if Process.alive?(pid), do: Kernel.send(pid, {:acp_event, nil, event})
    end)
  end

  defp next_id(state) do
    {state.next_id, %{state | next_id: state.next_id + 1}}
  end

  defp split_lines(data) do
    parts = String.split(data, "\n")

    case parts do
      [single] -> {[], single}
      multiple ->
        {lines, [last]} = Enum.split(multiple, -1)
        {lines, last}
    end
  end

  defp io_reader_loop(socket, parent) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} ->
        Kernel.send(parent, {:io_data, data})
        io_reader_loop(socket, parent)

      {:error, :timeout} ->
        io_reader_loop(socket, parent)

      {:error, :closed} ->
        Kernel.send(parent, :io_closed)

      {:error, reason} ->
        Kernel.send(parent, {:io_error, reason})
    end
  end

  defp resolve_gemini_path do
    System.find_executable("gemini") || raise "gemini CLI not found in PATH"
  end
end
