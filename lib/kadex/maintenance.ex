defmodule Kadex.Maintenance do
  @moduledoc false

  # What a node does on its own timers. Each function runs in a task the node
  # starts, and returns when its round is over.

  alias Kadex.Node
  alias Kadex.Operation

  # A lookup that reaches a dead node waits for a request timeout, so
  # repairing one entry at a time would crawl just when nodes leave.
  @concurrent_repairs 10
  @min_timeout 10_000
  @max_timeout 0xFFFF_FFFF - 1_000

  # Joins through each endpoint the callback returns.
  def bootstrap(pid, callback) do
    timeout = lookup_timeout(Node.info(pid).request_timeout)
    Enum.each(call(callback), &Kadex.join(pid, &1, timeout: timeout))
  end

  defp call({module, fun, args}), do: apply(module, fun, args)
  defp call(callback), do: callback.()

  # Looks up a random identifier in every bucket that no lookup has used for
  # a refresh interval, one at a time, farthest first.
  def refresh(pid) do
    if target = Node.refresh_target(pid) do
      local = Node.info(pid)
      Operation.find_node(local, target, lookup_timeout(local.request_timeout), :refresh)
      refresh(pid)
    end
  end

  # Sends every entry the node holds to the nodes closest to its key. Entries
  # keep their own deadlines.
  def repair(pid) do
    local = Node.info(pid)
    timeout = min(lookup_timeout(local.request_timeout) + local.request_timeout, @max_timeout)

    pid
    |> Node.keys()
    |> Task.async_stream(&repair(local, &1, timeout),
      max_concurrency: @concurrent_repairs,
      timeout: :infinity
    )
    |> Stream.run()
  end

  defp repair(local, key, timeout) do
    if write = Node.entry(local.pid, key), do: Operation.repair(local, key, write, timeout)
  end

  # Ten seconds, or two request timeouts if that is longer.
  def lookup_timeout(request_timeout), do: (2 * request_timeout) |> max(@min_timeout) |> min(@max_timeout)
end
