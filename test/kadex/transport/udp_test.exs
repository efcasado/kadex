defmodule Kadex.Transport.UDPTest do
  use ExUnit.Case, async: true

  alias Kadex.Transport.UDP
  alias Kadex.Transport.UDP.Codec

  @request_id <<1::64>>
  @from <<0::160>>

  describe "valid_endpoint?/1" do
    test "accepts numeric IPv4 and IPv6 endpoints with nonzero ports" do
      assert UDP.valid_endpoint?({{127, 0, 0, 1}, 4000})
      assert UDP.valid_endpoint?({{0, 0, 0, 0, 0, 0, 0, 1}, 65_535})
    end

    test "rejects hostnames, malformed addresses, and invalid ports" do
      for endpoint <- [
            {"localhost", 4000},
            {{256, 0, 0, 1}, 4000},
            {{127, 0, 0}, 4000},
            {{0, 0, 0, 0, 0, 0, 0, 65_536}, 4000},
            {{127, 0, 0, 1}, 0},
            {{127, 0, 0, 1}, 65_536},
            {{127, 0, 0, 1}, "4000"},
            {{0, 0, 0, 0}, 4000},
            {{255, 255, 255, 255}, 4000},
            {{224, 0, 0, 1}, 4000},
            {{0, 0, 0, 0, 0, 0, 0, 0}, 4000},
            {{0xFF02, 0, 0, 0, 0, 0, 0, 1}, 4000}
          ] do
        refute UDP.valid_endpoint?(endpoint)
      end
    end
  end

  describe "open/1" do
    test "binds to loopback and an ephemeral port by default" do
      assert {:ok, %{socket: socket}, {{127, 0, 0, 1}, port}} = UDP.open([])
      assert is_integer(port) and port > 0
      assert {:ok, [active: 100]} = :inet.getopts(socket, [:active])
    end

    test "sizes its buffers for the largest datagram" do
      {:ok, %{socket: socket}, _endpoint} = UDP.open([])
      {:ok, sizes} = :inet.getopts(socket, [:buffer, :sndbuf, :recbuf])
      assert Enum.all?(sizes, fn {_name, size} -> size >= 65_536 end)
    end

    test "rejects invalid options" do
      for opts <- [
            [host: "localhost"],
            [host: {256, 0, 0, 1}],
            [host: {224, 0, 0, 1}],
            [host: {224, 0, 0, 1}, advertised_host: {127, 0, 0, 1}],
            [port: -1],
            [port: 65_536],
            [port: "4000"],
            [unknown: true]
          ] do
        assert_raise ArgumentError, fn -> UDP.open(opts) end
      end
    end

    test "advertises another address than the one it binds to" do
      for {host, advertised_host} <- [
            {{0, 0, 0, 0}, {192, 168, 1, 10}},
            {{127, 0, 0, 1}, {192, 168, 1, 10}},
            {{0, 0, 0, 0, 0, 0, 0, 0}, {0xFD00, 0, 0, 0, 0, 0, 0, 1}}
          ] do
        assert {:ok, %{socket: socket}, {^advertised_host, port}} =
                 UDP.open(host: host, advertised_host: advertised_host)

        assert {:ok, {^host, ^port}} = :inet.sockname(socket)
      end
    end

    test "rejects an advertised address peers cannot send to" do
      for opts <- [
            [host: {0, 0, 0, 0}],
            [host: {0, 0, 0, 0, 0, 0, 0, 0}],
            [host: {0, 0, 0, 0}, advertised_host: {0, 0, 0, 0}],
            [host: {0, 0, 0, 0}, advertised_host: "localhost"],
            [host: {0, 0, 0, 0}, advertised_host: {0, 0, 0, 0, 0, 0, 0, 1}]
          ] do
        assert_raise ArgumentError, ~r/:advertised_host/, fn -> UDP.open(opts) end
      end
    end

    test "returns a runtime error when the port is already in use" do
      assert {:ok, %{socket: socket}, {{127, 0, 0, 1}, port}} = UDP.open([])
      assert UDP.open(port: port) == {:error, :eaddrinuse}
      :gen_udp.close(socket)
    end
  end

  describe "deliver/3 and handle_message/2" do
    test "delivers a message with the sender's endpoint" do
      {:ok, sender_state, sender_endpoint} = UDP.open([])
      {:ok, %{socket: receiver_socket} = receiver_state, receiver_endpoint} = UDP.open([])
      message = {@request_id, @from, :ping}

      assert UDP.deliver(sender_state, receiver_endpoint, message) == :ok

      assert_receive {:udp, ^receiver_socket, host, port, packet} = info, 1_000
      assert {host, port} == sender_endpoint
      assert Codec.decode(packet) == {:ok, message}

      assert UDP.handle_message(info, receiver_state) ==
               {:ok, sender_endpoint, message, receiver_state}
    end

    test "ignores malformed datagrams, other sockets, and foreign messages" do
      {:ok, sender_state, _sender_endpoint} = UDP.open([])
      {:ok, %{socket: receiver_socket} = receiver_state, receiver_endpoint} = UDP.open([])
      {host, port} = receiver_endpoint

      :ok = :gen_udp.send(sender_state.socket, host, port, <<1, 99>>)
      assert_receive {:udp, ^receiver_socket, _, _, _} = info, 1_000
      assert UDP.handle_message(info, receiver_state) == {:ignore, receiver_state}

      assert UDP.handle_message(
               {:udp, :another_socket, host, port, <<>>},
               receiver_state
             ) == {:ignore, receiver_state}

      assert UDP.handle_message(:not_a_datagram, receiver_state) == {:ignore, receiver_state}
    end

    test "delivers the largest datagram whole" do
      {:ok, sender_state, _sender_endpoint} = UDP.open([])
      {:ok, %{socket: receiver_socket} = receiver_state, receiver_endpoint} = UDP.open([])
      message = {@request_id, @from, {:value, :binary.copy(<<7>>, 65_507 - 34)}}

      assert UDP.deliver(sender_state, receiver_endpoint, message) == :ok
      assert_receive {:udp, ^receiver_socket, _host, _port, packet} = info, 1_000
      assert byte_size(packet) == 65_507
      assert {:ok, _endpoint, ^message, _state} = UDP.handle_message(info, receiver_state)

      too_large = {@request_id, @from, {:value, :binary.copy(<<7>>, 65_507 - 33)}}

      assert UDP.deliver(sender_state, receiver_endpoint, too_large) ==
               {:error, :message_too_large}
    end

    test "drops contacts of the other address family from nodes replies" do
      {:ok, sender_state, sender_endpoint} = UDP.open([])
      {:ok, %{socket: receiver_socket} = receiver_state, receiver_endpoint} = UDP.open([])
      ipv4 = {<<1::160>>, {{127, 0, 0, 1}, 4000}}
      ipv6 = {<<2::160>>, {{0, 0, 0, 0, 0, 0, 0, 1}, 4001}}

      :ok =
        UDP.deliver(sender_state, receiver_endpoint, {@request_id, @from, {:nodes, [ipv4, ipv6]}})

      assert_receive {:udp, ^receiver_socket, _host, _port, _packet} = info, 1_000

      assert UDP.handle_message(info, receiver_state) ==
               {:ok, sender_endpoint, {@request_id, @from, {:nodes, [ipv4]}}, receiver_state}
    end

    test "refuses endpoints of the other address family" do
      {:ok, state, _endpoint} = UDP.open([])

      assert UDP.deliver(state, {{0, 0, 0, 0, 0, 0, 0, 1}, 4000}, {@request_id, @from, :ping}) ==
               {:error, :invalid_endpoint}
    end

    test "delivers over IPv6" do
      loopback = {0, 0, 0, 0, 0, 0, 0, 1}
      {:ok, sender_state, sender_endpoint} = UDP.open(host: loopback)

      {:ok, %{socket: receiver_socket} = receiver_state, receiver_endpoint} =
        UDP.open(host: loopback)

      assert {^loopback, _port} = receiver_endpoint
      assert {:ok, [ipv6_v6only: true]} = :inet.getopts(receiver_socket, [:ipv6_v6only])
      message = {@request_id, @from, :ping}

      assert UDP.deliver(sender_state, receiver_endpoint, message) == :ok
      assert_receive {:udp, ^receiver_socket, _host, _port, _packet} = info, 1_000

      assert UDP.handle_message(info, receiver_state) ==
               {:ok, sender_endpoint, message, receiver_state}
    end

    test "re-arms a passive socket" do
      {:ok, %{socket: socket} = state, _endpoint} = UDP.open([])
      :ok = :inet.setopts(socket, active: false)

      assert UDP.handle_message({:udp_passive, socket}, state) == {:ignore, state}
      assert {:ok, [active: 100]} = :inet.getopts(socket, [:active])
    end

    test "rejects invalid endpoints and messages" do
      {:ok, state, endpoint} = UDP.open([])

      assert UDP.deliver(state, {"localhost", 4000}, {@request_id, @from, :ping}) ==
               {:error, :invalid_endpoint}

      assert UDP.deliver(state, endpoint, {:invalid, @from, :ping}) ==
               {:error, :invalid_message}
    end
  end
end
