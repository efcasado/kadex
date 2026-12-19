defmodule Kadex.Transport.LocalProcessTest do
  use ExUnit.Case, async: true

  alias Kadex.Transport.LocalProcess

  test "accepts local PIDs as endpoints and nothing else" do
    assert LocalProcess.valid_endpoint?(self())
    refute LocalProcess.valid_endpoint?("not a pid")
  end

  describe "open/1" do
    test "makes the calling process the endpoint" do
      assert {:ok, _state, endpoint} = LocalProcess.open([])
      assert endpoint == self()
    end

    test "rejects options" do
      assert_raise ArgumentError, fn -> LocalProcess.open(port: 4000) end
    end
  end

  describe "deliver/3 and handle_message/2" do
    test "deliver a message along with the sender's endpoint" do
      {:ok, state, _endpoint} = LocalProcess.open([])
      recipient = self()

      sender =
        spawn(fn ->
          {:ok, sender_state, _endpoint} = LocalProcess.open([])
          :ok = LocalProcess.deliver(sender_state, recipient, {:ping, 42})
        end)

      assert_receive info
      assert LocalProcess.handle_message(info, state) == {:ok, sender, {:ping, 42}, state}
    end

    test "name the process that opened the transport as the sender" do
      {:ok, state, endpoint} = LocalProcess.open([])
      recipient = self()

      spawn(fn -> LocalProcess.deliver(state, recipient, :ping) end)

      assert_receive info
      assert {:ok, ^endpoint, :ping, _state} = LocalProcess.handle_message(info, state)
    end

    test "ignore messages in other shapes" do
      {:ok, state, _endpoint} = LocalProcess.open([])

      assert LocalProcess.handle_message({:timeout, 1}, state) == {:ignore, state}

      assert LocalProcess.handle_message({LocalProcess, :not_a_pid, :ping}, state) ==
               {:ignore, state}
    end
  end

  describe "deliver/3" do
    test "accepts a message for a process that has exited" do
      {:ok, state, _endpoint} = LocalProcess.open([])
      {pid, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

      assert LocalProcess.deliver(state, pid, :ping) == :ok
    end

    test "rejects an invalid endpoint" do
      {:ok, state, _endpoint} = LocalProcess.open([])

      assert LocalProcess.deliver(state, "not a pid", :ping) == {:error, :invalid_endpoint}
    end
  end
end
