defmodule Kadex.ContactTest do
  use ExUnit.Case, async: true

  alias Kadex.Contact
  alias Kadex.ID

  describe "new/2" do
    test "accepts any endpoint, since only a transport can check it" do
      id = ID.new()

      for endpoint <- [{{127, 0, 0, 1}, 4000}, self()] do
        assert Contact.new(id, endpoint) == %Contact{id: id, endpoint: endpoint}
      end
    end

    test "rejects an invalid identifier" do
      assert_raise ArgumentError, "expected a 20-byte identifier", fn -> Contact.new(<<0>>, self()) end
    end
  end
end
