defmodule Kadex.ContactTest do
  use ExUnit.Case, async: true

  alias Kadex.Contact
  alias Kadex.ID
  alias Kadex.Transport.LocalProcess

  defmodule UDPTransport do
    @moduledoc false
    def valid_endpoint?({host, port}) do
      is_binary(host) and is_integer(port) and port in 1..65_535
    end

    def valid_endpoint?(_endpoint), do: false
  end

  describe "new/3" do
    test "accepts endpoints owned by different transports" do
      id = ID.new()
      udp_endpoint = {"127.0.0.1", 4000}
      local_endpoint = self()

      udp = Contact.new(id, UDPTransport, udp_endpoint)
      local = Contact.new(id, LocalProcess, local_endpoint)

      assert %{id: ^id, transport: UDPTransport, endpoint: ^udp_endpoint} = udp
      assert %{id: ^id, transport: LocalProcess, endpoint: ^local_endpoint} = local
    end

    test "rejects an invalid identifier" do
      assert_raise ArgumentError, "expected a 20-byte identifier", fn ->
        Contact.new(<<0>>, LocalProcess, self())
      end
    end

    test "rejects a module without endpoint validation" do
      assert_raise ArgumentError, "expected a valid transport module", fn ->
        Contact.new(ID.new(), String, "localhost")
      end
    end

    test "rejects an endpoint invalid for its transport" do
      assert_raise ArgumentError, "invalid transport endpoint", fn ->
        Contact.new(ID.new(), LocalProcess, "not a pid")
      end
    end
  end
end
