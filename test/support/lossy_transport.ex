defmodule Kadex.LossyTransport do
  @moduledoc false
  @behaviour Kadex.Transport

  # LocalProcess, except that each message is lost with probability `:loss`,
  # drawn from the sending node's random state, which `:seed` seeds.

  alias Kadex.Transport.LocalProcess

  @impl true
  defdelegate valid_endpoint?(endpoint), to: LocalProcess

  @impl true
  def open(opts) do
    opts = Keyword.validate!(opts, [:loss, :seed])
    :rand.seed(:exsss, Keyword.fetch!(opts, :seed))
    {:ok, owner, endpoint} = LocalProcess.open([])
    {:ok, {owner, Keyword.fetch!(opts, :loss)}, endpoint}
  end

  @impl true
  def deliver({owner, loss}, endpoint, message) do
    if :rand.uniform() < loss,
      do: :ok,
      else: LocalProcess.deliver(owner, endpoint, message)
  end

  @impl true
  def handle_message(info, {owner, loss}) do
    case LocalProcess.handle_message(info, owner) do
      {:ok, sender, message, owner} -> {:ok, sender, message, {owner, loss}}
      {:ignore, owner} -> {:ignore, {owner, loss}}
    end
  end
end
