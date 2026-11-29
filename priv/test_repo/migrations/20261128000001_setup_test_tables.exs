defmodule Hydronite.TestRepo.Migrations.SetupTestTables do
  use Ecto.Migration

  @spec up() :: :ok
  def up do
    Hydronite.Migrations.up()

    execute("CREATE SCHEMA IF NOT EXISTS custom_app")

    create table(:items) do
      add(:name, :string, null: false)
      add(:label, :string)
      add(:secret, :string)
      add(:ignored_note, :string)
      add(:count, :integer, null: false, default: 0)
      add(:tags, {:array, :string}, null: false, default: [])
      add(:metadata, :map, null: false, default: %{})
    end

    create table(:composite_items, primary_key: false, prefix: "custom_app") do
      add(:tenant_key, :string, primary_key: true, null: false)
      add(:code, :integer, primary_key: true, null: false)
      add(:label, :string, null: false)
    end

    create table(:no_pk_items, primary_key: false) do
      add(:label, :string, null: false)
    end

    create table(:ignored_items) do
      add(:label, :string, null: false)
    end

    Hydronite.Migrations.create_trigger(:items,
      excluded_columns: ["ignored_note"],
      filtered_columns: ["secret"]
    )

    Hydronite.Migrations.create_trigger(:composite_items,
      table_prefix: "custom_app",
      primary_key_columns: ["tenant_key", "code"]
    )

    Hydronite.Migrations.create_trigger(:no_pk_items, primary_key_columns: [])
    Hydronite.Migrations.create_trigger(:ignored_items, mode: :ignore)

    :ok
  end

  @spec down() :: :ok
  def down do
    Hydronite.Migrations.drop_trigger(:ignored_items)
    Hydronite.Migrations.drop_trigger(:no_pk_items)
    Hydronite.Migrations.drop_trigger(:composite_items, table_prefix: "custom_app")
    Hydronite.Migrations.drop_trigger(:items)

    drop(table(:ignored_items))
    drop(table(:no_pk_items))
    drop(table(:composite_items, prefix: "custom_app"))
    drop(table(:items))

    execute("DROP SCHEMA IF EXISTS custom_app")
    Hydronite.Migrations.down()

    :ok
  end
end
