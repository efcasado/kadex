defmodule Kadex.Contact do
  @moduledoc """
  Associates a Kadex identifier with a transport-specific endpoint.

  Contacts do not prescribe an endpoint representation. UDP transports can use
  `{host, port}`, local transports can use PIDs, and future transports can choose
  their own representation.
  """

  alias Kadex.ID
  alias Kadex.Transport

  @enforce_keys [:id, :transport, :endpoint]
  defstruct [:id, :transport, :endpoint]

  @type t :: %__MODULE__{
          id: ID.t(),
          transport: module(),
          endpoint: Transport.endpoint()
        }

  @doc """
  Creates a contact after validating its identifier and endpoint.

  Endpoint validation is delegated to the transport module's
  `c:Kadex.Transport.valid_endpoint?/1`, so contacts remain
  transport-agnostic. Contacts need no other transport callback.

  ## Examples

      alias Kadex.Transport.LocalProcess

      id = Kadex.ID.new()
      contact = Kadex.Contact.new(id, LocalProcess, self())
  """
  @spec new(ID.t(), module(), Transport.endpoint()) :: t()
  def new(id, transport, endpoint) do
    if !ID.valid?(id) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    if !valid_transport?(transport) do
      raise ArgumentError, "expected a valid transport module"
    end

    if !transport.valid_endpoint?(endpoint) do
      raise ArgumentError, "invalid transport endpoint"
    end

    %__MODULE__{id: id, transport: transport, endpoint: endpoint}
  end

  defp valid_transport?(transport) do
    is_atom(transport) and Code.ensure_loaded?(transport) and
      function_exported?(transport, :valid_endpoint?, 1)
  end
end
