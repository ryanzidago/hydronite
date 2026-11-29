defmodule Hydronite.TestRepo do
  @moduledoc false

  use Ecto.Repo,
    otp_app: :hydronite,
    adapter: Ecto.Adapters.Postgres

  @impl Ecto.Repo
  @spec init(context :: atom(), config :: Keyword.t()) :: {:ok, Keyword.t()}
  def init(_context, config) do
    node_name = Atom.to_string(Node.self())

    case Regex.run(~r/^muta_\d+_worker_(\d+)@/, node_name) do
      [_full, worker_index] ->
        database = Keyword.get(config, :database)
        {:ok, Keyword.put(config, :database, "#{database}_muta#{worker_index}")}

      nil ->
        {:ok, config}
    end
  end
end
