defmodule Hydronite.PrefixTest do
  # async: false because tests toggle :hydronite :default_prefix application env
  use ExUnit.Case, async: false

  alias Hydronite.Prefix

  test "validate/1 accepts valid PostgreSQL identifiers up to 63 bytes" do
    assert Prefix.validate("hydronite") == {:ok, "hydronite"}
    assert Prefix.validate("_a0_b9") == {:ok, "_a0_b9"}
    max_ident = String.duplicate("a", 63)
    assert Prefix.validate(max_ident) == {:ok, max_ident}
  end

  test "validate/1 rejects invalid identifiers and non-binaries" do
    assert Prefix.validate("") == {:error, :invalid_identifier}
    assert Prefix.validate("Bad") == {:error, :invalid_identifier}
    assert Prefix.validate("1abc") == {:error, :invalid_identifier}
    assert Prefix.validate("a-b") == {:error, :invalid_identifier}
    assert Prefix.validate(String.duplicate("a", 64)) == {:error, :invalid_identifier}
    assert Prefix.validate(123) == {:error, :invalid_identifier}
    assert Prefix.validate(:atom) == {:error, :invalid_identifier}
  end

  test "validate_ident/1 accepts valid atoms and strings but rejects nil and booleans" do
    assert Prefix.validate_ident(:orders) == {:ok, "orders"}
    assert Prefix.validate_ident("orders") == {:ok, "orders"}
    assert Prefix.validate_ident(nil) == {:error, :invalid_identifier}
    assert Prefix.validate_ident(true) == {:error, :invalid_identifier}
    assert Prefix.validate_ident(false) == {:error, :invalid_identifier}
    assert Prefix.validate_ident(:BadAtom) == {:error, :invalid_identifier}
  end

  test "require_valid/1 and require_valid_ident/1 return valid identifiers or raise ArgumentError" do
    assert Prefix.require_valid("hydronite") == "hydronite"
    assert Prefix.require_valid_ident(:items) == "items"

    assert_raise ArgumentError, fn -> Prefix.require_valid("bad;sql") end
    assert_raise ArgumentError, fn -> Prefix.require_valid_ident(nil) end
  end

  test "default_prefix/0 reads :hydronite :default_prefix config and validates it" do
    on_exit(fn ->
      # credo:reason Restores :default_prefix application env after testing custom default configuration.
      # credo:disable-for-next-line Bylaw.Credo.Check.Testing.NoGlobalStateInTests
      Application.delete_env(:hydronite, :default_prefix)
    end)

    assert Prefix.default_prefix() == "hydronite"

    # credo:reason Testing :default_prefix requires setting app env in async: false test.
    # credo:disable-for-next-line Bylaw.Credo.Check.Testing.NoGlobalStateInTests
    Application.put_env(:hydronite, :default_prefix, "audit_log")
    assert Prefix.default_prefix() == "audit_log"

    # credo:reason Verifies invalid configured :default_prefix fails loudly.
    # credo:disable-for-next-line Bylaw.Credo.Check.Testing.NoGlobalStateInTests
    Application.put_env(:hydronite, :default_prefix, "Invalid;Prefix")

    assert_raise ArgumentError, ~r/expected a PostgreSQL identifier/, fn ->
      Prefix.default_prefix()
    end
  end
end
