defmodule Bob.MasterTimeout do
  # Ephemeral agents (BOB_AGENT_EPHEMERAL) stop their VM when the master hasn't
  # answered for @master_timeout. Exit status 3 tells the VM's host wrapper to
  # power the VM off. Bob.Runner reports each master response with contact/0.
  # The check runs in this process on its own timer, so it fires while a
  # request to the master blocks the runner.
  use GenServer
  require Logger

  @check_interval 60_000
  @master_timeout 30 * 60
  @master_timeout_exit_status 3

  # `:stop` is the function that stops the VM, `System.stop/1` unless a test
  # replaces it.
  def start_link(opts) do
    stop = Keyword.get(opts, :stop, &System.stop/1)
    GenServer.start_link(__MODULE__, stop, name: __MODULE__)
  end

  @doc """
  Records a successful response from the master. A no-op when the process
  isn't running.
  """
  def contact() do
    GenServer.cast(__MODULE__, :contact)
  end

  def init(stop) do
    Process.send_after(self(), :check, @check_interval)
    {:ok, %{master_contact: now(), stop: stop}}
  end

  def handle_cast(:contact, state) do
    {:noreply, %{state | master_contact: now()}}
  end

  def handle_info(:check, state) do
    elapsed = now() - state.master_contact

    if elapsed >= @master_timeout do
      Logger.error(%{
        message: "Stopping the agent, no response from the master",
        event: "agent.master_timeout",
        seconds_since_master_contact: elapsed
      })

      state.stop.(@master_timeout_exit_status)
    end

    Process.send_after(self(), :check, @check_interval)
    {:noreply, state}
  end

  defp now() do
    System.monotonic_time(:second)
  end
end
