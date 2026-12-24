defmodule Kadex.OperationTest do
  use ExUnit.Case, async: true

  alias Kadex.Operation

  test "a lookup gets ten seconds, or two request timeouts if that is longer" do
    assert Operation.lookup_timeout(1_000) == 10_000
    assert Operation.lookup_timeout(5_001) == 10_002
  end

  test "a write gets ten seconds, or three request timeouts if that is longer" do
    assert Operation.write_timeout(1_000) == 10_000
    assert Operation.write_timeout(5_000) == 15_000
  end

  test "a default timeout never exceeds what a timer can hold" do
    longest = 0xFFFF_FFFF - 1_000
    assert Operation.lookup_timeout(longest) == longest
    assert Operation.write_timeout(longest) == longest
  end
end
