defmodule Kadex.Transport.UDP do
  @moduledoc """
  Exchanges Kadex messages in UDP datagrams over IPv4 or IPv6.

  Endpoints are `{address, port}` tuples, where `address` is an IP address
  tuple such as `{127, 0, 0, 1}` or `{0, 0, 0, 0, 0, 0, 0, 1}`. Hostnames are
  not accepted, so contacts always carry a numeric address that can be encoded
  without a DNS lookup, and neither are unspecified, broadcast or multicast
  addresses, so a peer cannot point a node at them.

  `open/1` binds to loopback and an ephemeral port by default. The calling
  process owns the socket. Bind to an address your peers can reach, or bind to
  a wildcard address and advertise the one they can reach:

      transport:
        {Kadex.Transport.UDP, host: {0, 0, 0, 0}, port: 4040, advertised_host: {192, 168, 1, 10}}

  The advertised address is the one in `Kadex.contact/1`. It must also be the one
  the node's datagrams come from: peers learn that address when they hear from
  the node, and drop a reply that comes from another address than the one they
  asked. On a machine with several addresses, bind to the one your peers use.

  A socket speaks one address family, so a network is either IPv4 or IPv6:
  the transport drops contacts of the other family from `nodes` replies, and
  an IPv6 socket bound to `::` does not take IPv4 traffic.

  ## Wire format

  Version 1 datagrams contain a version byte, a type byte, an 8-byte request
  identifier and the sender's 20-byte identifier, followed by the payload.
  Integers are unsigned big-endian. Each `deadline` is a positive 64-bit
  Unix timestamp in milliseconds.

  | Tag | Message | Payload |
  | --- | --- | --- |
  | 1 | `ping` | none |
  | 2 | `pong` | none |
  | 3 | `find_value` | 20-byte key |
  | 4 | `find_node` | 20-byte target identifier |
  | 5 | `value` | 32-bit value size, then the value |
  | 6 | `nodes` | 16-bit contact count, then contacts |
  | 7 | `store` | 20-byte key, `deadline`, 32-bit value size, then the value |
  | 8 | `delete` | 20-byte key, `deadline` |
  | 9 | `accepted` | effective `deadline` |
  | 10 | `exists` | none |
  | 11 | `deleted` | none |
  | 12 | `refused` | none |

  Each contact in `nodes` contains its 20-byte identifier, a family byte (`4`
  or `6`), the 4- or 16-byte address, and a 16-bit port.

  Every datagram ends exactly where its last field does, and the value size
  makes a value cut short or followed by extra bytes malformed rather than
  a different value, whatever the receiver's buffer.

  Datagrams are limited to 65,507 bytes. A `store` carries 62 bytes besides
  its value, so a `:max_value_size` above 65,445 bytes lets a node take
  values it cannot store on its peers, and a `nodes` reply carries 32 bytes
  plus up to 39 for each of its `k` contacts. Datagrams larger than the
  path's MTU, around 1,400 bytes on most networks, are fragmented, and a
  lost fragment loses the whole datagram, so keep `:max_value_size` well
  under that when peers are not local. Decoding is total: unsupported
  versions, unknown types and malformed packets, a `nodes` reply with an
  invalid contact included, are ignored.

  Datagrams are neither authenticated nor encrypted, and their source
  address can be spoofed: a node learns a sender's endpoint from the
  datagram, as Kademlia does, so run it where that is acceptable.
  """

  @behaviour Kadex.Transport

  alias Kadex.Transport.UDP.Codec

  @active_count 100
  # Room for the largest datagram, so none is cut short or refused locally.
  @buffer_size 65_536
  @default_host {127, 0, 0, 1}
  @wildcard_hosts [{0, 0, 0, 0}, {0, 0, 0, 0, 0, 0, 0, 0}]

  @impl true
  def valid_endpoint?(endpoint), do: Codec.valid_endpoint?(endpoint)

  @doc """
  Opens a UDP socket owned by the calling process.

  ## Options

    * `:host` - the address to bind to: one that peers can send to, or a
      wildcard address. Defaults to `{127, 0, 0, 1}`.
    * `:port` - the port to bind to. Defaults to 0, an ephemeral port.
    * `:advertised_host` - the address in the endpoint returned, of the same
      family as `:host`. The port is always the one bound. Defaults to `:host`,
      and is required when `:host` is a wildcard address.

  Invalid options raise `ArgumentError`. Runtime failures, such as a port
  already being in use, return `{:error, reason}`.
  """
  @impl true
  def open(opts) do
    opts = Keyword.validate!(opts, [:host, :port, :advertised_host])
    host = Keyword.get(opts, :host, @default_host)
    port = Keyword.get(opts, :port, 0)
    advertised_host = Keyword.get(opts, :advertised_host, host)
    validate_open!(host, port, advertised_host)

    family = if tuple_size(host) == 4, do: :inet, else: :inet6

    options =
      [:binary, family, {:ip, host}, {:active, @active_count}, {:buffer, @buffer_size}] ++
        if family == :inet6, do: [{:ipv6_v6only, true}], else: []

    with {:ok, socket} <- :gen_udp.open(port, options) do
      case prepare(socket) do
        {:ok, {_host, port}} ->
          {:ok, %{socket: socket, family: family}, {advertised_host, port}}

        {:error, reason} ->
          :gen_udp.close(socket)
          {:error, reason}
      end
    end
  end

  @doc """
  Encodes and sends a message without waiting for delivery.

  An endpoint of the other address family is invalid for this socket.
  Returns `{:error, :invalid_endpoint}`, `{:error, :invalid_message}` or
  `{:error, :message_too_large}` for inputs the transport cannot send.
  Socket errors are returned unchanged.
  """
  @impl true
  def deliver(state, endpoint, message) do
    if valid_endpoint?(endpoint) and family?(elem(endpoint, 0), state) do
      {host, port} = endpoint

      with {:ok, packet} <- Codec.encode(message) do
        :gen_udp.send(state.socket, host, port, packet)
      end
    else
      {:error, :invalid_endpoint}
    end
  end

  @doc """
  Decodes a datagram from this transport's socket and re-arms a passive socket.

  Foreign mailbox messages, datagrams from other sockets, and packets that do
  not decode are ignored. Contacts of the other address family are dropped
  from `nodes` replies, since this socket cannot reach them.
  """
  @impl true
  def handle_message({:udp, socket, host, port, packet}, %{socket: socket} = state) do
    endpoint = {host, port}

    with true <- valid_endpoint?(endpoint),
         {:ok, message} <- Codec.decode(packet) do
      {:ok, endpoint, reachable(message, state), state}
    else
      _ignored -> {:ignore, state}
    end
  end

  def handle_message({:udp_passive, socket}, %{socket: socket} = state) do
    _ = :inet.setopts(socket, active: @active_count)
    {:ignore, state}
  end

  def handle_message(_info, state), do: {:ignore, state}

  defp prepare(socket) do
    with {:ok, sizes} <- :inet.getopts(socket, [:sndbuf, :recbuf]),
         :ok <-
           :inet.setopts(socket, for({name, size} <- sizes, do: {name, max(size, @buffer_size)})) do
      :inet.sockname(socket)
    end
  end

  defp reachable({request_id, from, {:nodes, pairs}}, state) do
    pairs = Enum.filter(pairs, fn {_id, {address, _port}} -> family?(address, state) end)
    {request_id, from, {:nodes, pairs}}
  end

  defp reachable(message, _state), do: message

  defp family?(address, %{family: :inet}), do: tuple_size(address) == 4
  defp family?(address, %{family: :inet6}), do: tuple_size(address) == 8

  defp validate_open!(host, port, advertised_host) do
    if !(host in @wildcard_hosts or unicast?(host)) do
      raise ArgumentError, "expected :host to be a unicast or wildcard address tuple"
    end

    if !(is_integer(port) and port in 0..65_535) do
      raise ArgumentError, "expected :port to be an integer from 0 to 65535"
    end

    if !(unicast?(advertised_host) and tuple_size(advertised_host) == tuple_size(host)) do
      raise ArgumentError,
            "expected :advertised_host to be a unicast address of the same family as :host; " <>
              "it is required when :host is a wildcard address"
    end
  end

  defp unicast?(host), do: valid_endpoint?({host, 1})
end
