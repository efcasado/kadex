defmodule Kadex.Maintenance do
  @moduledoc false

  # What a node does on its own timers and before it stops. Each function runs
  # in a task the node starts, and returns when its round is over.

  alias Kadex.Operation
  alias Kadex.Options
  alias Kadex.Server

  # A lookup that reaches a dead node waits for a request timeout, so
  # sending one entry at a time would crawl just when nodes leave.
  @concurrent_entries 10
  @min_timeout 10_000
  @max_timeout Options.max_timeout()
  # Ends a run whose callback hangs. A join in a large network with many dead
  # nodes can take more than a minute.
  @bootstrap_limit 120_000

  # Joins through each endpoint the callback returns. A watchdog kills the
  # calling process at the limit, since the callback may trap exits.
  def bootstrap(pid, callback, limit \\ @bootstrap_limit) do
    {:ok, watchdog} = :timer.apply_after(limit, __MODULE__, :stop_bootstrap, [self(), limit])

    try do
      timeout = lookup_timeout(Server.info(pid).request_timeout)
      Enum.each(call(callback), &Kadex.join(pid, &1, timeout: timeout))
    after
      :timer.cancel(watchdog)
    end
  end

  # Does nothing for a run that was killed before the limit.
  def stop_bootstrap(run, limit) do
    if Process.alive?(run) do
      :logger.warning("Kadex stopped a bootstrap run after #{limit} ms")
      Process.exit(run, :kill)
    end
  end

  defp call({module, fun, args}), do: apply(module, fun, args)
  defp call(callback), do: callback.()

  # Looks up a random identifier in every bucket that no lookup has used for
  # a refresh interval, one at a time, farthest first.
  def refresh(pid) do
    if target = Server.refresh_target(pid) do
      local = Server.info(pid)
      Operation.find_node(local, target, lookup_timeout(local.request_timeout), :refresh)
      refresh(pid)
    end
  end

  # Sends every entry the node holds to the nodes closest to its key. Entries
  # keep their own deadlines.
  def repair(pid), do: send_entries(pid, Server.keys(pid), &Operation.repair/4)

  # The same for a node that is about to stop, which leaves itself out. Sends
  # an entry that changed meanwhile again, or a delete would be undone.
  def handoff(pid, sent \\ %{}) do
    entries =
      for key <- Server.keys(pid),
          {:ok, entry} <- [Server.entry(pid, key)],
          sent[key] != entry,
          into: %{},
          do: {key, entry}

    if entries != %{} do
      send_entries(pid, Map.keys(entries), &Operation.handoff/4)
      handoff(pid, Map.merge(sent, entries))
    end
  end

  # Reads each entry when its turn comes, since it may have changed by then.
  defp send_entries(pid, keys, send_entry) do
    local = Server.info(pid)
    timeout = min(lookup_timeout(local.request_timeout) + local.request_timeout, @max_timeout)

    keys
    |> Task.async_stream(
      fn key ->
        with {:ok, entry} <- Server.entry(pid, key), do: send_entry.(local, key, entry, timeout)
      end,
      max_concurrency: @concurrent_entries,
      timeout: :infinity
    )
    |> Stream.run()
  end

  # Ten seconds, or two request timeouts if that is longer.
  def lookup_timeout(request_timeout), do: (2 * request_timeout) |> max(@min_timeout) |> min(@max_timeout)
end
