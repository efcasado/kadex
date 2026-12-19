defmodule Kadex.Transport.UDP do
  @moduledoc """
  Exchanges Kadex messages in UDP datagrams over IPv4 or IPv6.

  Endpoints are `{address, port}` tuples, where `address` is an IP address
  tuple such as `{127, 0, 0, 1}` or `{0, 0, 0, 0, 0, 0, 0, 1}`. Hostnames are
  not accepted, so contacts always carry a numeric address that can be encoded
  without a DNS lookup.

  `open/1` accepts `:host` and `:port`. It binds to loopback and an ephemeral
  port by default. The calling process owns the socket. Bind to an address your
  peers can reach; a wildcard or NAT-facing socket's local name is not
  necessarily an endpoint they can use.

  ## Wire format

  Version 1 datagrams contain a version byte, a type byte, an 8-byte request
  identifier, and the sender's 20-byte identifier, followed by the payload.
  Integers are unsigned big-endian.

  | Tag | Message | Payload |
  | --- | --- | --- |
  | 1 | `ping` | none |
  | 2 | `pong` | none |
  | 4 | `find_node` | 20-byte target identifier |
  | 6 | `nodes` | 16-bit contact count, then contacts |

  Each contact in `nodes` contains its 20-byte identifier, a family byte (`4`
  or `6`), the 4- or 16-byte address, and a 16-bit port. Datagrams are limited
  to 65_507 bytes. Decoding is total: unsupported versions, unknown types,
  malformed packets, and invalid endpoints are ignored by the transport.
  """

  @behaviour Kadex.Transport

  alias Kadex.Transport.UDP.Codec

  @active_count 100
  @default_host {127, 0, 0, 1}

  @impl true
  def valid_endpoint?(endpoint), do: Codec.valid_endpoint?(endpoint)

  @doc """
  Opens a UDP socket owned by the calling process.

  Invalid options raise `ArgumentError`. Runtime failures, such as a port
  already being in use, return `{:error, reason}`.
  """
  @impl true
  def open(opts) do
    opts = Keyword.validate!(opts, [:host, :port])
    host = Keyword.get(opts, :host, @default_host)
    port = Keyword.get(opts, :port, 0)
    validate_open!(host, port)

    options = [:binary, Codec.address_family(host), {:ip, host}, {:active, @active_count}]

    case :gen_udp.open(port, options) do
      {:ok, socket} ->
        case :inet.sockname(socket) do
          {:ok, endpoint} ->
            {:ok, %{socket: socket}, endpoint}

          {:error, reason} ->
            :gen_udp.close(socket)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Encodes and sends a message without waiting for delivery.

  Returns `{:error, :invalid_endpoint}` or `{:error, :invalid_message}` for
  inputs the transport cannot send. Socket errors are returned unchanged.
  """
  @impl true
  def deliver(state, endpoint, message) do
    if valid_endpoint?(endpoint) do
      {host, port} = endpoint

      case encode_packet(message) do
        {:ok, packet} -> :gen_udp.send(state.socket, host, port, packet)
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :invalid_endpoint}
    end
  end

  @doc """
  Decodes a datagram from this transport's socket and re-arms a passive socket.

  Foreign mailbox messages, datagrams from other sockets, and packets that do
  not decode are ignored.
  """
  @impl true
  def handle_message({:udp, socket, host, port, packet}, %{socket: socket} = state) do
    endpoint = {host, port}

    if valid_endpoint?(endpoint) do
      case Codec.decode(packet) do
        {:ok, message} -> {:ok, endpoint, message, state}
        {:error, _reason} -> {:ignore, state}
      end
    else
      {:ignore, state}
    end
  end

  def handle_message({:udp_passive, socket}, %{socket: socket} = state) do
    _ = :inet.setopts(socket, active: @active_count)
    {:ignore, state}
  end

  def handle_message(_info, state), do: {:ignore, state}

  defp encode_packet(message) do
    {:ok, Codec.encode(message)}
  rescue
    ArgumentError -> {:error, :invalid_message}
  end

  defp validate_open!(host, port) do
    unless Codec.valid_ip?(host) do
      raise ArgumentError, "expected :host to be an IPv4 or IPv6 address tuple"
    end

    unless is_integer(port) and port in 0..65_535 do
      raise ArgumentError, "expected :port to be an integer from 0 to 65535"
    end
  end
end
