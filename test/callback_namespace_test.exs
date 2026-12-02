defmodule Genswarms.Telegram.CallbackNamespaceTest do
  use ExUnit.Case, async: false

  alias Genswarms.Telegram.CallbackNamespace
  alias Genswarms.Telegram.Client.Fake
  alias Genswarms.Telegram.Objects.Ingress

  @sink :callback_namespace_test_sink
  @ns %{prefix: "gsns", key: "ws-a"}

  defmodule Router do
    def handle_command(_event, _state), do: :ok

    def handle_callback(event, _state) do
      send(:callback_namespace_test_sink, {:routed, event.data})
      :ok
    end

    def command_menu(_scope, _state), do: []
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "gst-cbns-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    Application.put_env(:genswarms_telegram, :state_dir, dir)

    on_exit(fn ->
      Application.delete_env(:genswarms_telegram, :state_dir)
      File.rm_rf(dir)
    end)

    {:ok, fake} = Fake.start_link()
    Process.register(self(), @sink)
    on_exit(fn -> if Process.whereis(@sink) == self(), do: Process.unregister(@sink) end)
    {:ok, fake: fake}
  end

  defp ingress(fake, extra) do
    Ingress.new(
      Map.merge(
        %{
          client: Fake,
          client_opts: [fake: fake],
          bot_ref: "bot-cbns-#{System.unique_integer([:positive])}",
          fail_open_without_username?: true,
          command_router: Router,
          inject_sources: [:tester],
          memory_policy: :none
        },
        extra
      )
    )
  end

  defp press(state, data) do
    update = %{
      "update_id" => System.unique_integer([:positive]),
      "callback_query" => %{
        "id" => "cb-1",
        "data" => data,
        "from" => %{"id" => 7, "username" => "u7"},
        "message" => %{"message_id" => 3, "chat" => %{"id" => 7, "type" => "private"}}
      }
    }

    msg = Jason.encode!(%{action: "inject_update", update: update})

    case Ingress.handle_message(:tester, msg, state) do
      {:reply, json, _state} -> Jason.decode!(json)
      other -> other
    end
  end

  # host hook that forwards every callback it sees elsewhere
  defmodule ForwardingEffects do
    def before_route(%{type: :callback} = event, _meta, st),
      do: {:send, :elsewhere, %{data: event.data}, st}

    def before_route(event, _meta, st), do: {:cont, event, st}
  end

  defp acked?(fake), do: Enum.any?(Fake.calls(fake), &(&1.method == :answer_callback_query))

  test "matching namespaced callback is routed with the namespace stripped", %{fake: fake} do
    reply = press(ingress(fake, %{callback_namespace: @ns}), "gsns:ws-a:approve:42")
    assert reply["ok"] == true
    assert_receive {:routed, "approve:42"}
    assert acked?(fake)
  end

  test "foreign namespaced callback is acked but never routed", %{fake: fake} do
    reply = press(ingress(fake, %{callback_namespace: @ns}), "gsns:ws-b:approve:42")
    assert reply["skipped"] == "foreign_callback_namespace"
    refute_receive {:routed, _}, 50
    assert acked?(fake)
  end

  test "malformed namespaced callback fails safe: acked, skipped, no crash", %{fake: fake} do
    state = ingress(fake, %{callback_namespace: @ns})

    for data <- ["gsns:", "gsns:ws-a", "gsns::x"] do
      assert press(state, data)["skipped"] == "malformed_callback_namespace"
    end

    refute_receive {:routed, _}, 50
    assert acked?(fake)
  end

  test "foreign/malformed callbacks are skipped before before_route can forward them",
       %{fake: fake} do
    state = ingress(fake, %{callback_namespace: @ns, inbound_effects: ForwardingEffects})

    assert press(state, "gsns:ws-b:approve:42")["skipped"] == "foreign_callback_namespace"
    assert press(state, "gsns:")["skipped"] == "malformed_callback_namespace"
    assert acked?(fake)

    # matching callbacks reach the hook already stripped
    assert {:send, :elsewhere, json, _} = press(state, "gsns:ws-a:approve:42")
    assert Jason.decode!(json) == %{"data" => "approve:42"}
  end

  test "non-namespaced callbacks keep current behavior", %{fake: fake} do
    press(ingress(fake, %{callback_namespace: @ns}), "approve:42")
    assert_receive {:routed, "approve:42"}

    # bare prefix (no colon) is not under `<prefix>:` — legacy data, unchanged
    press(ingress(fake, %{callback_namespace: @ns}), "gsns")
    assert_receive {:routed, "gsns"}

    # guard off (default): namespaced-looking data passes through untouched
    press(ingress(fake, %{}), "gsns:ws-b:approve:42")
    assert_receive {:routed, "gsns:ws-b:approve:42"}
  end

  test "string-keyed config (wire JSON) works and wrap/2 round-trips" do
    ns = %{"prefix" => "gsns", "key" => "ws-a"}
    data = CallbackNamespace.wrap("approve:42", ns)
    assert data == "gsns:ws-a:approve:42"
    assert CallbackNamespace.classify(data, ns) == {:ok, "approve:42"}
    assert CallbackNamespace.classify(nil, ns) == {:ok, nil}
    assert CallbackNamespace.classify("x", nil) == {:ok, "x"}
  end
end
