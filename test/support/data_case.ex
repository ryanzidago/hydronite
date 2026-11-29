defmodule Hydronite.DataCase do
  @moduledoc false

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox
  alias Hydronite.TestRepo

  using opts do
    sandbox = Keyword.get(opts, :sandbox, true)

    if not sandbox and opts[:async] do
      raise ArgumentError, "sandbox: false requires async: false"
    end

    moduletags =
      if sandbox do
        []
      else
        [quote(do: @moduletag(sandbox: false))]
      end

    quote do
      alias Hydronite.TestRepo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Hydronite.DataCase

      unquote_splicing(moduletags)
    end
  end

  setup tags do
    setup_sandbox(tags)
    :ok
  end

  @spec setup_sandbox(tags :: map()) :: :ok
  def setup_sandbox(%{sandbox: false}) do
    :ok = Sandbox.mode(TestRepo, :auto)
    clean_tables!()

    on_exit(fn ->
      clean_tables!()
      Sandbox.mode(TestRepo, :manual)
    end)

    :ok
  end

  def setup_sandbox(tags) do
    pid = Sandbox.start_owner!(TestRepo, shared: not tags[:async])
    on_exit(fn -> Sandbox.stop_owner(pid) end)
    :ok
  end

  @spec clean_tables!() :: :ok
  def clean_tables! do
    Hydronite.without_capture(TestRepo, fn ->
      TestRepo.query!("""
      TRUNCATE
        public.items,
        custom_app.composite_items,
        public.no_pk_items,
        public.ignored_items,
        hydronite.transactions,
        hydronite.outboxes
      RESTART IDENTITY CASCADE
      """)
    end)

    :ok
  end
end
