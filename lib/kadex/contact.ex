defmodule Kadex.Contact do
  @moduledoc """
  Associates a Kadex identifier with the endpoint that reaches it.

  What an endpoint looks like is up to the node's `Kadex.Transport`:
  `Kadex.Transport.UDP` uses `{address, port}` tuples, for example, and
  `Kadex.Transport.LocalProcess` uses PIDs. A node has one transport, so its
  contacts don't say which.
  """

  alias Kadex.ID
  alias Kadex.Transport

  @enforce_keys [:id, :endpoint]
  defstruct [:id, :endpoint]

  @type t :: %__MODULE__{id: ID.t(), endpoint: Transport.endpoint()}

  @doc """
  Creates a contact after validating its identifier.

  Only a transport can tell whether an endpoint is valid, with
  `c:Kadex.Transport.valid_endpoint?/1`.

  ## Examples

      contact = Kadex.Contact.new(Kadex.ID.new(), self())
  """
  @spec new(ID.t(), Transport.endpoint()) :: t()
  def new(id, endpoint), do: %__MODULE__{id: ID.validate!(id), endpoint: endpoint}
end
