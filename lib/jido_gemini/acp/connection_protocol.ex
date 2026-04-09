defmodule Jido.Gemini.ACP.ConnectionProtocol do
  @moduledoc """
  `Jido.Harness.Connection.Protocol` implementation for Gemini ACP.

  Delegates wire framing to NDJSON and implements Gemini-specific JSON-RPC
  response/notification/request handling.
  """

  @behaviour Jido.Harness.Connection.Protocol

  alias Jido.Harness.Connection.Framing.NDJSON

  # -- Wire framing (delegated to NDJSON) --

  @impl true
  def cli_command(opts) do
    path = Keyword.get(opts, :cli_path) || resolve_gemini_path()
    {path, ["--acp"]}
  end

  @impl true
  defdelegate encode(json), to: NDJSON

  @impl true
  defdelegate decode_buffer(buffer), to: NDJSON

  @impl true
  def port_opts, do: NDJSON.port_opts()

  # -- Initialization --

  @impl true
  def initialize_request(_opts), do: nil

  @doc "Parameters for the ACP initialize handshake (used by adapter via call_rpc)."
  def init_params do
    %{
      "protocolVersion" => 1,
      "clientCapabilities" => %{
        "fs" => %{"readTextFile" => false, "writeTextFile" => false}
      },
      "clientInfo" => %{"name" => "jido_gemini", "version" => "0.1.0"}
    }
  end

  # -- Response handling --

  @impl true
  def handle_response(%{"result" => result}, :initialize), do: {:reply, result}

  def handle_response(%{"result" => %{"sessionId" => sid}}, :new_session), do: {:reply, sid}

  def handle_response(%{"result" => result}, {:prompt, sid}) do
    {:broadcast, sid, {:prompt_result, {:ok, result}}}
  end

  def handle_response(%{"result" => _}, :cancel), do: {:reply, :ok}

  def handle_response(_, _), do: :ignore

  # -- Notification handling --

  @impl true
  def handle_notification(%{"method" => "session/update", "params" => params}) do
    sid = params["sessionId"] || "unknown"
    {:broadcast, sid, {:session_update, params["update"] || params}}
  end

  def handle_notification(_), do: :ignore

  # -- Server request handling (permissions) --

  @impl true
  def handle_server_request(
        %{"method" => "session/request_permission", "id" => id, "params" => params},
        handler
      ) do
    response = resolve_permission(handler, params)
    {:reply_json, %{"jsonrpc" => "2.0", "id" => id, "result" => response}}
  end

  def handle_server_request(_, _), do: :ignore

  # -- Permission resolution --

  defp resolve_permission(:auto_approve, params) do
    options = params["options"] || []
    option = Enum.find(options, fn o -> o["kind"] == "allow" end)
    option_id = (option && option["optionId"]) || (hd(options ++ [%{}])["optionId"])
    %{"outcome" => %{"outcome" => "selected", "optionId" => option_id}}
  end

  defp resolve_permission(:deny, params) do
    options = params["options"] || []
    option = Enum.find(options, fn o -> o["kind"] == "deny" end)
    option_id = (option && option["optionId"]) || "deny"
    %{"outcome" => %{"outcome" => "selected", "optionId" => option_id}}
  end

  defp resolve_permission({:callback, fun}, params), do: fun.(params)

  defp resolve_permission(_, _params) do
    %{"outcome" => %{"outcome" => "denied"}}
  end

  defp resolve_gemini_path do
    System.find_executable("gemini") || raise "gemini CLI not found in PATH"
  end
end
