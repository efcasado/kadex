defmodule Kadex.Transport do
  @moduledoc """
  Defines transport-specific contact endpoints.

  Endpoint terms are opaque to `Kadex.Contact`. A UDP transport can use
  `{host, port}`, while a local transport can use a PID.
  """

  @type endpoint :: term()

  @doc """
  Returns whether the endpoint is valid for this transport.
  """
  @callback valid_endpoint?(endpoint()) :: boolean()
end
