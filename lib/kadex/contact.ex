defmodule Kadex.Contact do
  @moduledoc """
  Associates a Kadex identifier with a transport-specific endpoint.

  Contacts do not prescribe an endpoint representation. UDP transports can use
  `{host, port}`, local transports can use PIDs, and future transports can choose
  their own representation.
  """

  alias Kadex.{ID, Transport}

  @enforce_keys [:id, :transport, :endpoint]
  defstruct [:id, :transport, :endpoint]

  @type t :: %__MODULE__{
          id: ID.t(),
          transport: module(),
          endpoint: Transport.endpoint()
        }

  @doc """
  Creates a contact after validating its identifier and endpoint.

  The transport must implement `Kadex.Transport`. Endpoint validation is
  delegated to that transport so contacts remain transport-agnostic.

  ## Examples

      defmodule MyApp.LocalTransport do
        @behaviour Kadex.Transport

        @impl true
        def valid_endpoint?(endpoint), do: is_pid(endpoint)
      end

      id = Kadex.ID.new()
      contact = Kadex.Contact.new(id, MyApp.LocalTransport, self())
  """
  @spec new(ID.t(), module(), Transport.endpoint()) :: t()
  def new(id, transport, endpoint) do
    unless ID.valid?(id) do
      raise ArgumentError, "expected a 20-byte identifier"
    end

    unless valid_transport?(transport) do
      raise ArgumentError, "expected a valid transport module"
    end

    unless transport.valid_endpoint?(endpoint) do
      raise ArgumentError, "invalid transport endpoint"
    end

    %__MODULE__{id: id, transport: transport, endpoint: endpoint}
  end

  defp valid_transport?(transport) do
    is_atom(transport) and Code.ensure_loaded?(transport) and
      function_exported?(transport, :valid_endpoint?, 1)
  end
end
