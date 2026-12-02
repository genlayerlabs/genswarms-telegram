defmodule Genswarms.Telegram.ParserThreadModeTest do
  use ExUnit.Case, async: true

  alias Genswarms.Telegram.{Parser, Webhook}
  alias Genswarms.Telegram.Objects.Ingress

  @chat -1_003_762_806_404

  defp message(extra) do
    %{
      "update_id" => 1,
      "message" =>
        Map.merge(
          %{
            "message_id" => 6001,
            "chat" => %{"id" => @chat, "type" => "supergroup"},
            "from" => %{"id" => 5, "username" => "alice"},
            "text" => "hello"
          },
          extra
        )
    }
  end

  defp callback(extra) do
    %{
      "callback_query" => %{
        "id" => "cb1",
        "from" => %{"id" => 5},
        "data" => "x",
        "message" =>
          Map.merge(
            %{"message_id" => 10, "chat" => %{"id" => @chat, "type" => "supergroup"}},
            extra
          )
      }
    }
  end

  @main %{}
  @reply %{"message_thread_id" => 5123}
  @topic %{"message_thread_id" => 42, "is_topic_message" => true}

  defp cid(update, opts) do
    {:ok, event} = Parser.parse_update(update, opts)
    event.conversation_id
  end

  test "default and :forum_topics_only collapse ordinary replies, keep real topics" do
    for opts <- [[], [thread_mode: :forum_topics_only]] do
      assert cid(message(@main), opts) == "tg:-1003762806404:0"
      assert cid(message(@reply), opts) == "tg:-1003762806404:0"
      assert cid(message(@topic), opts) == "tg:-1003762806404:42"
      assert cid(callback(@reply), opts) == "tg:-1003762806404:0"
      assert cid(callback(@topic), opts) == "tg:-1003762806404:42"
    end
  end

  test ":telegram_strict uses message_thread_id whenever present" do
    opts = [thread_mode: :telegram_strict]
    assert cid(message(@main), opts) == "tg:-1003762806404:0"
    assert cid(message(@reply), opts) == "tg:-1003762806404:5123"
    assert cid(message(@topic), opts) == "tg:-1003762806404:42"
    assert cid(callback(@reply), opts) == "tg:-1003762806404:5123"
    assert cid(callback(@topic), opts) == "tg:-1003762806404:42"
  end

  test "a host callback normalizes messages and callbacks alike" do
    opts = [
      thread_mode: fn msg -> if msg["message_thread_id"] == 42, do: "support", else: "0" end
    ]

    assert cid(message(@reply), opts) == "tg:-1003762806404:0"
    assert cid(message(@topic), opts) == "tg:-1003762806404:support"
    assert cid(callback(@topic), opts) == "tg:-1003762806404:support"
  end

  test "an unknown mode is rejected instead of silently falling back" do
    assert_raise ArgumentError, fn ->
      Parser.parse_update(message(@reply), thread_mode: :bogus)
    end
  end

  test "webhook passes thread_mode through" do
    body = Jason.encode!(message(@reply))

    assert {:ok, %{conversation_id: "tg:-1003762806404:5123"}} =
             Webhook.parse(body, %{}, thread_mode: :telegram_strict)
  end

  defmodule DropEffects do
    @behaviour Genswarms.Telegram.InboundEffects

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def before_route(event, _meta, state) do
      send(state.parent, {:cid, event.conversation_id})
      {:drop, :test, state}
    end
  end

  defmodule NullStore do
    def update_seen?(_bot_ref, _update_id), do: false
    def mark_update_seen(_bot_ref, _update_id), do: :new
  end

  test "ingress config :thread_mode reaches the parser (default stays forum topics only)" do
    for {mode, expected} <- [
          {nil, "tg:-1003762806404:0"},
          {:telegram_strict, "tg:-1003762806404:5123"}
        ] do
      config =
        %{
          bot_token: "1:x",
          bot_ref: "bot-thread-mode",
          store: NullStore,
          inbound_effects: {DropEffects, %{parent: self()}},
          fail_open_without_username?: true,
          inject_sources: [:tester]
        }
        |> then(&if mode, do: Map.put(&1, :thread_mode, mode), else: &1)

      Ingress.handle_message(
        :tester,
        %{"action" => "inject_update", "update" => message(@reply)},
        Ingress.new(config)
      )

      assert_receive {:cid, ^expected}
    end
  end
end
