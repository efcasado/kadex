defmodule Kadex.Transport.UDPIntegrationTest do
  use ExUnit.Case, async: true

  alias Kadex.Contact
  alias Kadex.Store
  alias Kadex.Transport.UDP

  @first_id <<0::160>>
  @second_id <<1::1, 0::159>>

  setup context do
    opts = [transport: UDP, k: 2, request_timeout: 1_000] ++ Map.get(context, :options, [])

    first =
      start_supervised!(%{
        id: :first_udp_node,
        start: {Kadex, :start_link, [[id: @first_id] ++ opts]}
      })

    second =
      start_supervised!(%{
        id: :second_udp_node,
        start: {Kadex, :start_link, [[id: @second_id] ++ opts]}
      })

    %{first: first, second: second}
  end

  test "real nodes join, ping, and look up contacts over loopback", %{
    first: first,
    second: second
  } do
    first_endpoint = Kadex.contact(first).endpoint
    second_endpoint = Kadex.contact(second).endpoint

    assert UDP.valid_endpoint?(first_endpoint)
    assert UDP.valid_endpoint?(second_endpoint)
    assert Kadex.join(second, first_endpoint, timeout: 5_000) == :ok

    assert Kadex.ping(second, first_endpoint, timeout: 5_000) ==
             {:ok, %Contact{id: @first_id, transport: UDP, endpoint: first_endpoint}}

    assert Kadex.find_node(second, @first_id, timeout: 5_000) == [
             %Contact{id: @first_id, transport: UDP, endpoint: first_endpoint}
           ]

    assert Kadex.find_node(first, @second_id, timeout: 5_000) == [
             %Contact{id: @second_id, transport: UDP, endpoint: second_endpoint}
           ]
  end

  for {family, wildcard, loopback} <- [
        {"IPv4", {0, 0, 0, 0}, {127, 0, 0, 1}},
        {"IPv6", {0, 0, 0, 0, 0, 0, 0, 0}, {0, 0, 0, 0, 0, 0, 0, 1}}
      ] do
    @wildcard wildcard
    @loopback loopback

    test "a node bound to the #{family} wildcard address joins and can be joined" do
      start = fn name, transport_opts ->
        start_supervised!({Kadex, name: name, transport: UDP, transport_opts: transport_opts})
      end

      peer = start.(:"#{__MODULE__}.Peer", host: @loopback)
      node = start.(:"#{__MODULE__}.Wildcard", host: @wildcard, advertised_host: @loopback)
      contact = Kadex.contact(node)

      assert {@loopback, _port} = contact.endpoint
      assert Kadex.join(node, Kadex.contact(peer).endpoint) == :ok
      assert Kadex.join(peer, contact.endpoint) == :ok
      assert Kadex.find_node(peer, contact.id) == [contact]
    end
  end

  test "a UDP holder reports its deadline and refuses an expired write", %{first: first} do
    {:ok, %{socket: socket} = peer, _} = UDP.open([])
    endpoint = Kadex.contact(first).endpoint
    deadline = System.system_time(:millisecond) + 60_000
    key = Kadex.ID.from_key("deadline")

    for {time, reply} <- [
          {deadline, {:accepted, <<1::64>>, @first_id, deadline}},
          {deadline - 30_000, {:accepted, <<1::64>>, @first_id, deadline}},
          {1, {:refused, <<1::64>>, @first_id}}
        ] do
      message = {:store, <<1::64>>, @second_id, key, time, "value"}
      assert :ok = UDP.deliver(peer, endpoint, message)
      assert_receive {:udp, ^socket, _, _, _} = packet, 1_000
      assert {:ok, ^endpoint, ^reply, _} = UDP.handle_message(packet, peer)
    end

    assert Kadex.get(first, key) == {:ok, "value"}
  end

  @tag options: [replication_factor: 1]
  test "a single remote replica serves reads and deletes over loopback", %{
    first: first,
    second: second
  } do
    assert Kadex.join(second, Kadex.contact(first).endpoint) == :ok
    assert Kadex.put(second, @first_id, "value") == {:ok, 1}
    assert Kadex.get(second, @first_id) == {:ok, "value"}
    assert Kadex.delete(second, @first_id) == {:ok, 1}
    assert Kadex.get(first, @first_id) == {:error, :not_found}
  end

  @tag options: [replication_interval: 1_100]
  test "a repair copies a value and its deadline to a newcomer over loopback", %{
    first: first,
    second: second
  } do
    key = Kadex.ID.from_key("repair")
    assert Kadex.put(first, key, "value", ttl: 60_000) == {:ok, 1}
    assert entry(second, key) == :error
    assert Kadex.join(second, Kadex.contact(first).endpoint) == :ok

    eventually(fn -> entry(second, key) != :error end)
    assert {:ok, {:value, "value", %{unix_ms: deadline}}} = entry(first, key)
    assert {:ok, {:value, "value", %{unix_ms: ^deadline}}} = entry(second, key)
  end

  defp entry(node, key), do: Store.entry(:sys.get_state(node).store, key, System.monotonic_time(:millisecond))

  defp eventually(fun, tries \\ 250) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("the copy never arrived")
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  test "real nodes put, get and delete values over loopback", %{first: first, second: second} do
    assert Kadex.join(second, Kadex.contact(first).endpoint, timeout: 5_000) == :ok
    key = Kadex.ID.from_key("udp")

    assert Kadex.put(second, key, "value", ttl: 60_000, timeout: 5_000) == {:ok, 2}
    assert Kadex.get(first, key, timeout: 5_000) == {:ok, "value"}

    assert Kadex.put(first, key, "other", ttl: 60_000, timeout: 5_000) ==
             {:error, {:exists, 0}}

    assert Kadex.delete(first, key, ttl: 60_000, timeout: 5_000) == {:ok, 2}
    assert Kadex.get(second, key, timeout: 5_000) == {:error, :not_found}
  end
end
