defmodule Hydronite.Prefix do
  @moduledoc false

  @default_prefix "hydronite"
  @ident_regex ~r/^[a-z_][a-z0-9_]*$/
  @max_ident_bytes 63

  @spec default_prefix() :: String.t()
  def default_prefix do
    :hydronite
    |> Application.get_env(:default_prefix, @default_prefix)
    |> require_valid()
  end

  @spec validate(prefix :: term()) :: {:ok, String.t()} | {:error, :invalid_identifier}
  def validate(prefix) when is_binary(prefix) do
    if byte_size(prefix) in 1..@max_ident_bytes and Regex.match?(@ident_regex, prefix) do
      {:ok, prefix}
    else
      {:error, :invalid_identifier}
    end
  end

  def validate(_other), do: {:error, :invalid_identifier}

  @spec require_valid(prefix :: term()) :: String.t()
  def require_valid(prefix) do
    case validate(prefix) do
      {:ok, valid} ->
        valid

      {:error, :invalid_identifier} ->
        raise_invalid_identifier(prefix)
    end
  end

  @spec validate_ident(ident :: term()) :: {:ok, String.t()} | {:error, :invalid_identifier}
  def validate_ident(ident) when is_atom(ident) do
    if ident in [nil, true, false] do
      {:error, :invalid_identifier}
    else
      ident_str = Atom.to_string(ident)
      validate(ident_str)
    end
  end

  def validate_ident(ident), do: validate(ident)

  @spec require_valid_ident(ident :: term()) :: String.t()
  def require_valid_ident(ident) do
    case validate_ident(ident) do
      {:ok, valid} ->
        valid

      {:error, :invalid_identifier} ->
        raise_invalid_identifier(ident)
    end
  end

  @spec raise_invalid_identifier(value :: term()) :: no_return()
  defp raise_invalid_identifier(value) do
    # credo:reason Invalid schema or table identifiers are developer configuration mistakes.
    # credo:disable-for-next-line Bylaw.Credo.Check.Elixir.NoRaise
    raise ArgumentError,
          "expected a PostgreSQL identifier matching ^[a-z_][a-z0-9_]*$ (1..63 bytes), " <>
            "got: #{inspect(value)}"
  end
end
