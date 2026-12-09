defmodule Bob.Repo.Migrations.CreateAgents do
  use Ecto.Migration

  def change do
    create table(:agents) do
      add(:name, :string, null: false)
      add(:arch, :string, null: false)
      add(:zone, :string, null: false)
      add(:machine_type, :string, null: false)
      add(:provisioning_model, :string, null: false)
      add(:status, :string, null: false)
      add(:running_since, :utc_datetime_usec)
      add(:running_until, :utc_datetime_usec)
      add(:deleted_at, :utc_datetime_usec)
      add(:gone_at, :utc_datetime_usec)
      add(:preempted_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:agents, [:name]))
  end
end
