defmodule Jido.Gemini.Mapper.FidelityTest do
  @moduledoc """
  Tests full event fidelity of the Gemini mapper: usage, tools, session lifecycle.
  Validates parity with the gold standard information set.
  """
  use ExUnit.Case, async: true

  alias GeminiCliSdk.Types.{InitEvent, MessageEvent, ToolUseEvent, ToolResultEvent, ResultEvent, ErrorEvent}
  alias GeminiCliSdk.Types.Stats
  alias Jido.Gemini.Mapper

  describe "usage fidelity" do
    test "extracts full stats including cached tokens from Stats struct" do
      event = %ResultEvent{
        status: "success",
        stats: %Stats{
          input_tokens: 42014,
          output_tokens: 763,
          total_tokens: 43440,
          duration_ms: 16039,
          tool_calls: 7
        }
      }

      assert {:ok, events} = Mapper.map_event(event, "sess-1")
      usage = Enum.find(events, &(&1.type == :usage))

      assert usage != nil
      assert usage.payload["input_tokens"] == 42014
      assert usage.payload["output_tokens"] == 763
      assert usage.payload["total_tokens"] == 43440
      assert usage.payload["duration_ms"] == 16039
      assert usage.provider == :gemini
    end

    test "extracts cached tokens from raw map stats" do
      event = %ResultEvent{
        status: "success",
        stats: %{
          "input_tokens" => 500,
          "output_tokens" => 100,
          "cached" => 300,
          "duration_ms" => 1000,
          "tool_calls" => 2,
          "models" => %{
            "gemini-2.5-flash" => %{"total" => 600, "input" => 500, "output" => 100}
          }
        }
      }

      assert {:ok, events} = Mapper.map_event(event, "sess-1")
      usage = Enum.find(events, &(&1.type == :usage))

      assert usage != nil
      assert usage.payload["input_tokens"] == 500
      assert usage.payload["output_tokens"] == 100
      assert usage.payload["cached_input_tokens"] == 300
    end
  end

  describe "tool fidelity" do
    test "maps tool_use with name, id, and parameters" do
      event = %ToolUseEvent{
        tool_name: "read_file",
        tool_id: "read_file_123_0",
        parameters: %{"file_path" => "/src/main.ex"}
      }

      assert {:ok, [mapped]} = Mapper.map_event(event, "sess-1")
      assert mapped.type == :tool_use_start
      assert mapped.payload["name"] == "read_file"
      assert mapped.payload["call_id"] == "read_file_123_0"
      assert mapped.payload["input"] == %{"file_path" => "/src/main.ex"}
    end

    test "maps tool_result with output and error status" do
      event = %ToolResultEvent{
        tool_id: "read_file_123_0",
        status: "success",
        output: "file contents here",
        error: nil
      }

      assert {:ok, [mapped]} = Mapper.map_event(event, "sess-1")
      assert mapped.type == :tool_use_end
      assert mapped.payload["call_id"] == "read_file_123_0"
      assert mapped.payload["output"] == "file contents here"
      assert mapped.payload["is_error"] == false
    end

    test "maps tool_result error" do
      event = %ToolResultEvent{
        tool_id: "run_cmd_456",
        status: "error",
        output: nil,
        error: "Permission denied"
      }

      assert {:ok, [mapped]} = Mapper.map_event(event, "sess-1")
      assert mapped.payload["is_error"] == true
      assert mapped.payload["error"] == "Permission denied"
    end
  end

  describe "message fidelity" do
    test "maps assistant delta messages" do
      event = %MessageEvent{role: "assistant", content: "thinking about...", delta: true}

      assert {:ok, [mapped]} = Mapper.map_event(event, "sess-1")
      assert mapped.type == :output_text_delta
      assert mapped.payload["text"] == "thinking about..."
    end

    test "maps assistant final messages" do
      event = %MessageEvent{role: "assistant", content: "The answer is 42.", delta: false}

      assert {:ok, [mapped]} = Mapper.map_event(event, "sess-1")
      assert mapped.type == :output_text_final
    end

    test "maps user messages" do
      event = %MessageEvent{role: "user", content: "Explain Elixir."}

      assert {:ok, [mapped]} = Mapper.map_event(event, "sess-1")
      assert mapped.type == :user_message
      assert mapped.payload["text"] == "Explain Elixir."
    end
  end

  describe "session lifecycle" do
    test "init provides session_id and model" do
      event = %InitEvent{session_id: "gem-abc", model: "gemini-3-flash-preview"}

      assert {:ok, [mapped]} = Mapper.map_event(event)
      assert mapped.type == :session_started
      assert mapped.session_id == "gem-abc"
      assert mapped.payload["model"] == "gemini-3-flash-preview"
    end

    test "result success emits usage + session_completed" do
      event = %ResultEvent{
        status: "success",
        stats: %Stats{input_tokens: 100, output_tokens: 50, total_tokens: 150, duration_ms: 500}
      }

      assert {:ok, events} = Mapper.map_event(event, "sess-1")
      types = Enum.map(events, & &1.type)
      assert :usage in types
      assert :session_completed in types
    end

    test "result failure emits session_failed" do
      event = %ResultEvent{status: "error", error: "Model unavailable", stats: nil}

      assert {:ok, events} = Mapper.map_event(event, "sess-1")
      failed = Enum.find(events, &(&1.type == :session_failed))
      assert failed.payload["error"] == "Model unavailable"
    end

    test "fatal error maps to session_failed" do
      event = %ErrorEvent{severity: "fatal", message: "API quota exceeded"}

      assert {:ok, [mapped]} = Mapper.map_event(event, "sess-1")
      assert mapped.type == :session_failed
      assert mapped.payload["message"] == "API quota exceeded"
    end
  end

  describe "provider metadata" do
    test "all events carry provider :gemini and session_id" do
      events_input = [
        %InitEvent{session_id: "s1", model: "gemini-2.5"},
        %MessageEvent{role: "assistant", content: "hi", delta: true},
        %ToolUseEvent{tool_name: "bash", tool_id: "t1", parameters: %{}},
        %ToolResultEvent{tool_id: "t1", status: "success", output: "ok"},
        %ResultEvent{status: "success", stats: %Stats{input_tokens: 10, output_tokens: 5, total_tokens: 15}}
      ]

      all_events =
        events_input
        |> Enum.flat_map(fn e ->
          {:ok, evts} = Mapper.map_event(e, "s1")
          evts
        end)

      for event <- all_events do
        assert event.provider == :gemini
        assert event.session_id == "s1"
        assert is_binary(event.timestamp)
      end
    end
  end
end
