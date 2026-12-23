defmodule Kadex.MaintenanceTest do
  use ExUnit.Case, async: true

  alias Kadex.Maintenance

  test "a maintenance lookup gets ten seconds, or two request timeouts if that is longer" do
    assert Maintenance.lookup_timeout(1_000) == 10_000
    assert Maintenance.lookup_timeout(5_001) == 10_002
  end

  test "a maintenance lookup's timeout never exceeds what a timer can hold" do
    longest = 0xFFFF_FFFF - 1_000
    assert Maintenance.lookup_timeout(longest) == longest
  end
end
