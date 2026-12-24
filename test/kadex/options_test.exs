defmodule Kadex.OptionsTest do
  use ExUnit.Case, async: true

  alias Kadex.Options
  alias Kadex.Transport.LocalProcess

  test "fills in the defaults" do
    assert Enum.sort(Options.validate!(transport: LocalProcess)) == [
             accept_deletes: true,
             alpha: 3,
             bootstrap_interval: 30_000,
             expire_interval: 60_000,
             k: 20,
             max_value_size: 1_000,
             max_values: 10_000,
             refresh_interval: 3_600_000,
             replication_factor: 20,
             replication_interval: :infinity,
             request_timeout: 1_000,
             stale_after: 5,
             store: {Kadex.Store.Map, []},
             transport: {LocalProcess, []}
           ]
  end

  test "the default transport is distributed Erlang" do
    assert Options.validate!([])[:transport] == {Kadex.Transport.DistributedErlang, []}
  end

  test "the transport and the store take their options in a tuple" do
    opts = [transport: {Kadex.Transport.UDP, port: 4040}, store: {Kadex.Store.Map, []}]
    validated = Options.validate!(opts)

    assert validated |> Keyword.take([:transport, :store]) |> Enum.sort() == Enum.sort(opts)
  end

  test "an explicit nil bootstrap is kept, to turn off the transport's own" do
    assert Keyword.fetch(Options.validate!(bootstrap: nil), :bootstrap) == {:ok, nil}
  end

  test "replication_factor follows k" do
    assert Options.validate!(transport: LocalProcess, k: 7)[:replication_factor] == 7
  end

  test "a nil id stands for a random one" do
    assert Options.validate!(transport: LocalProcess, id: nil)[:id] == nil
  end
end
