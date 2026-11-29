defmodule Hydronite.Schema do
  @moduledoc false

  defmacro __using__(_opts) do
    quote do
      use Ecto.Schema

      @primary_key {:id, :id, autogenerate: true}
      @timestamps_opts [type: :utc_datetime_usec]
    end
  end
end
