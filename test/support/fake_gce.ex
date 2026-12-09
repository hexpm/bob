defmodule Bob.FakeGCE do
  @moduledoc """
  `Bob.GCE` for tests. Every call goes to the function given to `stub/1` as
  `{:list_instances}`, `{:get_instance_template, region, name}`,
  `{:create_instance, zone, template, body}` or `{:delete_instance, zone, name}`.
  """

  @behaviour Bob.GCE

  @impl true
  def list_instances(), do: call({:list_instances})

  @impl true
  def get_instance_template(region, name), do: call({:get_instance_template, region, name})

  @impl true
  def create_instance(zone, template, body), do: call({:create_instance, zone, template, body})

  @impl true
  def delete_instance(zone, name), do: call({:delete_instance, zone, name})

  def stub(handler) when is_function(handler, 1) do
    :persistent_term.put({__MODULE__, :handler}, handler)
  end

  def reset() do
    :persistent_term.erase({__MODULE__, :handler})
  end

  defp call(request) do
    handler =
      :persistent_term.get({__MODULE__, :handler}, fn _request -> {:error, :not_stubbed} end)

    handler.(request)
  end
end
