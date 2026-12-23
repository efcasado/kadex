defmodule Kadex.BootstrapTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Kadex.ID
  alias Kadex.LossyTransport
  alias Kadex.Maintenance
  alias Kadex.Transport.LocalProcess
  alias Kadex.Transport.UDP

  # Crashed runs and killed nodes log errors.
  @moduletag :capture_log

  # Stands in for a discovery service, such as DNS.
  setup do
    %{peers: start_supervised!({Agent, fn -> [] end})}
  end

  test "joins peers that appear after the node starts", %{peers: peers} do
    node = start_node(bootstrap: fn -> list(peers) end)
    peer = start_node()
    assert Kadex.find_node(node, ID.new()) == []

    register(peers, [peer])
    eventually(fn -> knows?(node, peer) and knows?(peer, node) end)
  end

  test "takes a module, function and arguments", %{peers: peers} do
    node = start_node(bootstrap: {__MODULE__, :list, [peers]})
    peer = start_node()

    register(peers, [peer])
    eventually(fn -> knows?(node, peer) end)
  end

  test "rejoins after its supervisor restarts it", %{peers: peers} do
    peer = start_node()
    register(peers, [peer])
    name = __MODULE__.Restarted

    start_supervised!({Kadex, name: name, transport: LocalProcess, bootstrap: fn -> list(peers) end})

    eventually(fn -> knows?(name, peer) end)

    crashed = Process.whereis(name)
    Process.exit(crashed, :kill)

    eventually(fn ->
      Process.whereis(name) not in [nil, crashed] and knows?(name, peer)
    end)
  end

  test "joins every endpoint, past its own and dead ones", %{peers: peers} do
    dead = start_node()
    GenServer.stop(dead)
    [first, second] = [start_node(), start_node()]
    node = start_node(bootstrap: fn -> list(peers) end)

    register(peers, [node, dead, first, second])
    eventually(fn -> knows?(node, first) and knows?(node, second) end)
  end

  test "two networks find each other once the callback returns both", %{peers: peers} do
    [left, right] =
      for side <- [:left, :right] do
        for _ <- 1..5 do
          start_node(
            bootstrap: fn ->
              peers |> Agent.get(&Keyword.take(&1, [side, :all])) |> Keyword.values() |> pick()
            end
          )
        end
      end

    Agent.update(peers, fn _ -> [left: left, right: right] end)
    eventually(fn -> Enum.all?(tl(left), &knows?(hd(left), &1)) end)
    refute Enum.any?(right, &knows?(hd(left), &1))

    Agent.update(peers, fn _ -> [all: left ++ right] end)
    eventually(fn -> Enum.all?(left, fn a -> Enum.all?(right, &knows?(a, &1)) end) end)
  end

  test "a node finds new peers after all the ones it knew are replaced", %{peers: peers} do
    opts = [k: 3, bootstrap: fn -> pick([list(peers)]) end]
    survivor = start_node(opts)
    old = for _ <- 1..15, do: start_node(opts)
    register(peers, [survivor | old])
    eventually(fn -> length(contacts(survivor)) > 3 end)

    Enum.each(old, &GenServer.stop/1)
    new = for _ <- 1..15, do: start_node(opts)
    register(peers, new)

    eventually(fn ->
      Enum.all?(new, fn peer ->
        contact = Kadex.contact(peer)
        match?([^contact | _], Kadex.find_node(survivor, contact.id))
      end)
    end)
  end

  test "survives a callback that fails, and tries again" do
    peer = start_node()
    {:ok, runs} = Agent.start_link(fn -> 0 end)

    node =
      start_node(
        bootstrap: fn ->
          case Agent.get_and_update(runs, &{&1, &1 + 1}) do
            0 -> raise "no answer"
            1 -> exit(:no_answer)
            2 -> {:error, :no_answer}
            3 -> [:not_an_endpoint]
            _run -> [peer]
          end
        end
      )

    eventually(fn -> knows?(node, peer) end)
    assert Process.alive?(node)
  end

  test "answers peers while a callback hangs" do
    {node, _run} = start_hanging_node()
    assert {:ok, _contact} = Kadex.ping(start_node(), node)
  end

  test "runs again after a run is killed" do
    {node, run} = start_hanging_node()
    Process.exit(run, :kill)
    assert_receive {:run, next_run} when next_run != run, 1_000
    assert Process.alive?(node)
  end

  test "stops a callback that hangs at the limit, even if it traps exits" do
    node = start_node()

    hang = fn ->
      Process.flag(:trap_exit, true)
      Process.sleep(:infinity)
    end

    log =
      capture_log(fn ->
        {run, monitor} = spawn_monitor(fn -> Maintenance.bootstrap(node, hang, 20) end)
        assert_receive {:DOWN, ^monitor, :process, ^run, :killed}, 1_000
      end)

    assert log =~ "stopped a bootstrap run after 20 ms"
  end

  test "ignores a stray bootstrap message without a callback" do
    node = start_node(bootstrap: nil)
    send(node, :bootstrap)
    assert :sys.get_state(node).jobs == %{}
  end

  test "waits for the interval, give or take a quarter, between runs" do
    test = self()

    start_node(
      bootstrap_interval: 400,
      bootstrap: fn ->
        send(test, {:run, System.monotonic_time(:millisecond)})
        []
      end
    )

    times =
      for _run <- 1..5 do
        assert_receive {:run, time}, 2_000
        time
      end

    waits = Enum.zip_with(tl(times), times, &(&1 - &2))
    # 300 to 500 ms, with some slack for a busy machine.
    assert Enum.min(waits) >= 250
    assert Enum.sum(waits) / length(waits) < 600
  end

  test "tries again sooner while it knows nobody", %{peers: peers} do
    test = self()

    node =
      start_node(
        bootstrap_interval: 60_000,
        bootstrap: fn ->
          send(test, :run)
          list(peers)
        end
      )

    for _run <- 1..2, do: assert_receive(:run, 2_000)

    register(peers, [start_node()])
    eventually(fn -> contacts(node) != [] and :sys.get_state(node).jobs == %{} end)

    # Back to the interval, 45 to 75 seconds, once the run has ended.
    flush_runs()
    refute_receive :run, 1_500
  end

  test "a run ends with its node" do
    for stop <- [&GenServer.stop/1, &Process.exit(&1, :kill)] do
      {node, run} = start_hanging_node()
      monitor = Process.monitor(run)
      stop.(node)
      assert_receive {:DOWN, ^monitor, :process, ^run, _reason}, 1_000
    end
  end

  test "finds peers over UDP", %{peers: peers} do
    opts = [transport: UDP, bootstrap: fn -> list(peers) end]
    nodes = for _ <- 1..3, do: start_node(opts)

    register(peers, Enum.map(nodes, &Kadex.contact(&1).endpoint))
    eventually(fn -> Enum.all?(nodes, &(length(contacts(&1)) == 2)) end)
  end

  test "finds peers when messages are lost", %{peers: peers} do
    nodes =
      for seed <- 1..6 do
        start_node(
          transport: LossyTransport,
          transport_opts: [loss: 0.1, seed: seed],
          bootstrap: fn -> pick([list(peers)]) end
        )
      end

    register(peers, nodes)
    eventually(fn -> Enum.all?(nodes, &(length(contacts(&1)) == 5)) end)
  end

  test "rejects invalid options" do
    for opts <- [
          [bootstrap: []],
          [bootstrap: fn _node -> [] end],
          [bootstrap: {__MODULE__, :list}],
          [bootstrap_interval: 0],
          [bootstrap_interval: :infinity]
        ] do
      assert_raise ArgumentError, ~r/:bootstrap/, fn ->
        Kadex.start_link([transport: LocalProcess] ++ opts)
      end
    end
  end

  def list(peers), do: Agent.get(peers, & &1)

  defp register(peers, endpoints), do: Agent.update(peers, fn _ -> endpoints end)

  defp pick(lists), do: lists |> Enum.concat() |> Enum.take_random(1)

  defp start_node(opts \\ []) do
    opts =
      Keyword.merge([transport: LocalProcess, request_timeout: 50, bootstrap_interval: 50], opts)

    start_supervised!({Kadex, opts}, id: make_ref(), restart: :temporary)
  end

  defp start_hanging_node do
    test = self()

    node =
      start_node(
        bootstrap: fn ->
          Process.flag(:trap_exit, true)
          send(test, {:run, self()})
          Process.sleep(:infinity)
        end
      )

    assert_receive {:run, run}, 1_000
    {node, run}
  end

  defp flush_runs do
    receive do
      :run -> flush_runs()
    after
      0 -> :ok
    end
  end

  defp contacts(node) do
    for {_index, contacts, _waiting} <- Kadex.RoutingTable.buckets(Kadex.routing_table(node)),
        contact <- contacts,
        do: contact
  end

  defp knows?(node, peer), do: Kadex.contact(peer) in contacts(node)

  defp eventually(fun, tries \\ 500) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("the nodes never got there")

      true ->
        Process.sleep(20)
        eventually(fun, tries - 1)
    end
  end
end
