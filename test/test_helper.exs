{:ok, _apps} = Application.ensure_all_started(:hydronite)
{:ok, _pid} = Hydronite.TestRepo.start_link()
Ecto.Adapters.SQL.Sandbox.mode(Hydronite.TestRepo, :manual)
ExUnit.start()
