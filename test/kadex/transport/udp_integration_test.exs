defmodule Kadex.Transport.UDPIntegrationTest do
  use ExUnit.Case, async: true

  alias Kadex.Contact
  alias Kadex.Transport.UDP

  @first_id <<0::160>>
  @second_id <<1::1, 0::159>>

  setup do
    first =
      start_supervised!(%{
        id: :first_udp_node,
        start: {Kadex, :start_link, [[transport: UDP, id: @first_id, k: 2, request_timeout: 200]]}
      })

    second =
      start_supervised!(%{
        id: :second_udp_node,
        start:
          {Kadex, :start_link, [[transport: UDP, id: @second_id, k: 2, request_timeout: 200]]}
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
    assert Kadex.join(second, first_endpoint, timeout: 2_000) == :ok

    assert Kadex.ping(second, first_endpoint, timeout: 2_000) ==
             {:ok, %Contact{id: @first_id, transport: UDP, endpoint: first_endpoint}}

    assert Kadex.find_node(second, @first_id, timeout: 2_000) == [
             %Contact{id: @first_id, transport: UDP, endpoint: first_endpoint}
           ]

    assert Kadex.find_node(first, @second_id, timeout: 2_000) == [
             %Contact{id: @second_id, transport: UDP, endpoint: second_endpoint}
           ]
  end
end
