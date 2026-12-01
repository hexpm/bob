defmodule Bob.Repo.Migrations.AddAgentToJobs do
  use Ecto.Migration

  def change do
    alter table(:jobs) do
      add(:agent, :string)
    end
  end
end
