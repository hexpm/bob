defmodule Bob.Autoscaler.Agent do
  @moduledoc """
  An agent instance as the autoscaler last saw it in Compute Engine.

  `running_since` and `running_until` bound the time it was seen staging or
  running, which the vCPU-hour budget counts. `deleted_at` is set when the
  master deletes it, after granting its retirement or finding it stopped, so
  it no longer counts as alive. `gone_at` is set when it leaves the instance
  list, and `preempted_at` too when it was a Spot VM the master didn't delete.
  """

  use Ecto.Schema

  schema "agents" do
    field(:name, :string)
    field(:arch, :string)
    field(:zone, :string)
    field(:machine_type, :string)
    field(:provisioning_model, :string)
    field(:status, :string)
    field(:running_since, :utc_datetime_usec)
    field(:running_until, :utc_datetime_usec)
    field(:deleted_at, :utc_datetime_usec)
    field(:gone_at, :utc_datetime_usec)
    field(:preempted_at, :utc_datetime_usec)
    timestamps(type: :utc_datetime_usec)
  end
end
