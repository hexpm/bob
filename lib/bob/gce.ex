defmodule Bob.GCE do
  @moduledoc """
  The Compute Engine calls the autoscaler makes, for the agents in project
  `hexpm-prod`.

  An instance is a map with `:name`, `:zone`, `:status`, `:machine_type`,
  `:provisioning_model`, `:arch` (its `bob-agent` label) and `:created_at`.
  """

  @type instance :: %{
          name: String.t(),
          zone: String.t(),
          status: String.t(),
          machine_type: String.t(),
          provisioning_model: String.t(),
          arch: String.t() | nil,
          created_at: DateTime.t() | nil
        }

  @doc "Lists the instances labeled `bob-agent` in every zone."
  @callback list_instances() :: {:ok, [instance()]} | {:error, term()}

  @doc "Returns the `properties` of the instance template `name` in `region`."
  @callback get_instance_template(region :: String.t(), name :: String.t()) ::
              {:ok, map()} | {:error, term()}

  @doc """
  Creates an instance from the instance template `template` of the zone's
  region with the overrides in `body` and waits for the zone operation to
  finish.

  `:stockout`, `:quota` and `{:rejected, detail}` mean Compute Engine refused
  the instance. Any other error leaves it unknown whether the instance was
  created.
  """
  @callback create_instance(zone :: String.t(), template :: String.t(), body :: map()) ::
              :ok | {:error, :stockout | :quota | {:rejected, term()} | term()}

  @doc "Deletes an instance. An instance that doesn't exist counts as deleted."
  @callback delete_instance(zone :: String.t(), name :: String.t()) :: :ok | {:error, term()}

  def list_instances(), do: impl().list_instances()
  def get_instance_template(region, name), do: impl().get_instance_template(region, name)
  def create_instance(zone, template, body), do: impl().create_instance(zone, template, body)
  def delete_instance(zone, name), do: impl().delete_instance(zone, name)

  defp impl(), do: Application.fetch_env!(:bob, :gce_impl)
end
