defmodule Bob.AutoscalerTest do
  # These tests change the application environment and the fake GCE handler.
  use Bob.DataCase, async: false

  alias Bob.Autoscaler
  alias Bob.Autoscaler.{Agent, Decision}
  alias Bob.FakeGCE
  alias Bob.Queue.Job

  @now ~U[2026-11-30 12:00:00.000000Z]
  @central_zones ["us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f"]

  @template %{
    "machineType" => "c3d-highcpu-8",
    "disks" => [
      %{
        "boot" => true,
        "autoDelete" => true,
        "initializeParams" => %{
          "sourceImage" => "projects/hexpm-prod/global/images/family/bob-agent-amd64",
          "diskType" => "hyperdisk-balanced",
          "diskSizeGb" => "50"
        }
      }
    ],
    "scheduling" => %{
      "provisioningModel" => "STANDARD",
      "preemptible" => false,
      "automaticRestart" => true,
      "onHostMaintenance" => "MIGRATE",
      "instanceTerminationAction" => "DELETE",
      "maxRunDuration" => %{"seconds" => "86400"}
    },
    "labels" => %{"bob-agent" => "amd64", "team" => "hexpm"},
    "metadata" => %{
      "items" => [
        %{"key" => "startup-script", "value" => "#!/bin/sh"},
        %{"key" => "bob-image", "value" => "gcr.io/hexpm-prod/bob:old"}
      ]
    }
  }

  @env_keys [:autoscaler_max_agents, :autoscaler_vcpu_hour_budget, :git_sha]

  setup do
    previous = Map.new(@env_keys, &{&1, Application.get_env(:bob, &1)})

    on_exit(fn ->
      FakeGCE.reset()
      Enum.each(previous, fn {key, value} -> Application.put_env(:bob, key, value) end)
    end)

    Application.put_env(:bob, :autoscaler_max_agents, %{"amd64" => 5, "arm64" => 5})
    Application.put_env(:bob, :autoscaler_vcpu_hour_budget, 800)
    Application.put_env(:bob, :git_sha, "abc1234")

    events = [
      [:bob, :autoscaler, :usage],
      [:bob, :autoscaler, :create],
      [:bob, :autoscaler, :spot_fallback],
      [:bob, :autoscaler, :delete],
      [:bob, :autoscaler, :preemption],
      [:bob, :autoscaler, :reap],
      [:bob, :autoscaler, :template_error],
      [:bob, :autoscaler, :create_failure],
      [:bob, :autoscaler, :tick]
    ]

    ref = :telemetry_test.attach_event_handlers(self(), events)
    on_exit(fn -> :telemetry.detach(ref) end)

    {:ok, telemetry: ref}
  end

  defp ago(seconds), do: DateTime.add(@now, -seconds, :second)

  defp instance(name, opts \\ []) do
    %{
      name: name,
      zone: Keyword.get(opts, :zone, "us-central1-a"),
      status: Keyword.get(opts, :status, "RUNNING"),
      machine_type: Keyword.get(opts, :machine_type, "c3d-highcpu-8"),
      provisioning_model: Keyword.get(opts, :provisioning_model, "SPOT"),
      arch: Keyword.get(opts, :arch, "amd64"),
      created_at: Keyword.get(opts, :created_at, ago(600))
    }
  end

  # Answers like Compute Engine with `instances` listed, sends every call to
  # the test process, and answers creates with `create.(zone, body)`.
  defp stub_gce(instances, create \\ fn _zone, _body -> :ok end) do
    test = self()

    FakeGCE.stub(fn request ->
      send(test, {:gce, request})

      case request do
        {:list_instances} -> {:ok, instances}
        {:get_instance_template, _region, _name} -> {:ok, @template}
        {:create_instance, zone, _template, body} -> create.(zone, body)
        {:delete_instance, _zone, _name} -> :ok
      end
    end)
  end

  defp region(zone), do: Bob.Autoscaler.Decision.region(zone)

  defp insert_agent(name, attrs) do
    defaults = %{
      name: name,
      arch: "amd64",
      zone: "us-central1-a",
      machine_type: "c3d-highcpu-8",
      provisioning_model: "SPOT",
      status: "RUNNING",
      running_since: ago(600),
      running_until: ago(15)
    }

    Repo.insert!(struct(Agent, Map.merge(defaults, Map.new(attrs))))
  end

  defp insert_job(attrs) do
    now = DateTime.utc_now()
    args = Map.get(Map.new(attrs), :args, [System.unique_integer()])

    defaults = %{
      module_key: {Bob.Job.BuildOTP, "amd64"},
      args: args,
      args_digest: Bob.Queue.Term.digest(args),
      state: "queued",
      inserted_at: now,
      updated_at: now
    }

    {1, [job]} = Repo.insert_all(Job, [Map.merge(defaults, Map.new(attrs))], returning: true)
    job
  end

  defp creates() do
    receive do
      {:gce, {:create_instance, zone, template, body}} -> [{zone, template, body} | creates()]
      {:gce, _other} -> creates()
    after
      0 -> []
    end
  end

  defp events(ref, event) do
    receive do
      {[:bob, :autoscaler, ^event], ^ref, measurements, metadata} ->
        [{measurements, metadata} | events(ref, event)]
    after
      0 -> []
    end
  end

  describe "reaper" do
    test "requeues running jobs of bob-agent instances that aren't alive", %{telemetry: ref} do
      stub_gce([
        instance("bob-agent-amd64-alive"),
        instance("bob-agent-arm64-stopped", arch: "arm64", status: "TERMINATED")
      ])

      Application.put_env(:bob, :autoscaler_max_agents, %{})

      gone = insert_job(state: "running", agent: "bob-agent-amd64-gone", started_at: ago(180))

      stopped =
        insert_job(state: "running", agent: "bob-agent-arm64-stopped", started_at: ago(180))

      recent = insert_job(state: "running", agent: "bob-agent-amd64-gone", started_at: ago(60))
      alive = insert_job(state: "running", agent: "bob-agent-amd64-alive", started_at: ago(180))
      master = insert_job(state: "running", agent: nil, started_at: ago(180))
      fixed = insert_job(state: "running", agent: "bob-amd64", started_at: ago(180))

      assert :ok = Autoscaler.run(@now)

      assert Repo.get!(Job, gone.id).state == "queued"
      assert Repo.get!(Job, stopped.id).state == "queued"

      for job <- [recent, alive, master, fixed] do
        assert Repo.get!(Job, job.id).state == "running"
      end

      assert events(ref, :reap) == [
               {%{count: 1}, %{arch: "amd64"}},
               {%{count: 1}, %{arch: "arm64"}}
             ]
    end

    test "leaves the jobs of a stopping instance to its agent's shutdown", %{telemetry: ref} do
      stub_gce([instance("bob-agent-amd64-stopping", status: "STOPPING")])
      Application.put_env(:bob, :autoscaler_max_agents, %{})
      job = insert_job(state: "running", agent: "bob-agent-amd64-stopping", started_at: ago(180))

      assert :ok = Autoscaler.run(@now)

      assert Repo.get!(Job, job.id).state == "running"
      assert events(ref, :reap) == []
    end

    test "requeues nothing when the instances can't be listed", %{telemetry: ref} do
      FakeGCE.stub(fn {:list_instances} -> {:error, :timeout} end)
      job = insert_job(state: "running", agent: "bob-agent-amd64-gone", started_at: ago(180))

      assert {:error, :timeout} = Autoscaler.run(@now)
      assert Repo.get!(Job, job.id).state == "running"
      assert events(ref, :tick) == []
    end

    test "counts a finished tick", %{telemetry: ref} do
      stub_gce([])

      assert :ok = Autoscaler.run(@now)
      assert events(ref, :tick) == [{%{count: 1}, %{}}]
    end
  end

  describe "creates" do
    test "creates a Spot agent from the template with the overrides" do
      stub_gce([])
      insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})

      assert :ok = Autoscaler.run(@now)

      assert [{zone, "bob-agent-amd64", body}] = creates()
      assert zone in @central_zones
      assert body["name"] =~ ~r/^bob-agent-amd64-[a-z2-7]{8}$/
      assert body["machineType"] == "zones/#{zone}/machineTypes/c3d-highcpu-8"

      assert body["scheduling"]["provisioningModel"] == "SPOT"

      assert body["labels"] == %{"bob-agent" => "amd64", "team" => "hexpm"}

      assert [
               %{
                 "boot" => true,
                 "autoDelete" => true,
                 "initializeParams" => %{
                   "sourceImage" => "projects/hexpm-prod/global/images/family/bob-agent-amd64",
                   "diskType" => "zones/" <> disk_type,
                   "diskSizeGb" => "50"
                 }
               }
             ] = body["disks"]

      assert disk_type == "#{zone}/diskTypes/hyperdisk-balanced"

      assert Enum.sort_by(body["metadata"]["items"], & &1["key"]) == [
               %{"key" => "bob-arch", "value" => "amd64"},
               %{"key" => "bob-image", "value" => "gcr.io/hexpm-prod/bob:abc1234"},
               %{"key" => "bob-parallel-jobs", "value" => "20"},
               %{"key" => "startup-script", "value" => "#!/bin/sh"}
             ]
    end

    test "sends the scheduling of each provisioning model over the template's" do
      spot = Autoscaler.instance_body(@template, "amd64", :small, "us-central1-a", "SPOT", "a")

      assert spot["scheduling"] == %{
               "provisioningModel" => "SPOT",
               "preemptible" => true,
               "automaticRestart" => false,
               "onHostMaintenance" => "TERMINATE",
               "instanceTerminationAction" => "DELETE",
               "maxRunDuration" => %{"seconds" => "86400"}
             }

      template = put_in(@template, ["scheduling", "preemptible"], true)

      standard =
        Autoscaler.instance_body(template, "amd64", :small, "us-central1-a", "STANDARD", "a")

      assert standard["scheduling"] == %{
               "provisioningModel" => "STANDARD",
               "preemptible" => false,
               "automaticRestart" => true,
               "onHostMaintenance" => "MIGRATE",
               "instanceTerminationAction" => "DELETE",
               "maxRunDuration" => %{"seconds" => "86400"}
             }
    end

    test "leaves a region whose template can't be read out of the arch's creates", %{
      telemetry: ref
    } do
      test = self()

      FakeGCE.stub(fn request ->
        send(test, {:gce, request})

        case request do
          {:list_instances} -> {:ok, []}
          {:get_instance_template, "us-central1", "bob-agent-amd64"} -> {:error, {:http, 404, ""}}
          {:get_instance_template, _region, _name} -> {:ok, @template}
          {:create_instance, _zone, _template, _body} -> :ok
        end
      end)

      # Two amd64 agents' worth of work, one template read per region.
      for _ <- 1..10, do: insert_job(module_key: {Bob.Job.BuildDockerErlang, "amd64"})
      insert_job(module_key: {Bob.Job.BuildOTP, "arm64"})

      capture_log_lines(fn -> assert :ok = Autoscaler.run(@now) end)

      regions = for {zone, template, _body} <- creates(), do: {template, region(zone)}

      assert Enum.sort(regions) == [
               {"bob-agent-amd64", "us-east1"},
               {"bob-agent-amd64", "us-east1"},
               {"bob-agent-arm64", "us-central1"}
             ]

      assert events(ref, :template_error) == [{%{count: 1}, %{arch: "amd64"}}]
      assert events(ref, :create_failure) == []
    end

    test "skips an arch's creates while no region's template can be read", %{telemetry: ref} do
      test = self()

      FakeGCE.stub(fn request ->
        send(test, {:gce, request})

        case request do
          {:list_instances} -> {:ok, []}
          {:get_instance_template, _region, _name} -> {:error, {:http, 404, ""}}
        end
      end)

      insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})

      capture_log_lines(fn -> assert :ok = Autoscaler.run(@now) end)

      assert creates() == []
      assert length(events(ref, :template_error)) == 3
      assert events(ref, :create) == []
      assert events(ref, :create_failure) == []
    end

    test "tries Spot in every region in order, then STANDARD", %{telemetry: ref} do
      stub_gce([], fn _zone, body ->
        case body["scheduling"]["provisioningModel"] do
          "SPOT" -> {:error, :stockout}
          "STANDARD" -> :ok
        end
      end)

      insert_job(module_key: {Bob.Job.BuildDockerErlang, "arm64"})

      assert :ok = Autoscaler.run(@now)

      attempts = creates()
      {spot, [standard]} = Enum.split(attempts, 10)

      assert Enum.map(spot, &region(elem(&1, 0))) ==
               List.duplicate("us-central1", 4) ++
                 List.duplicate("us-east1", 3) ++ List.duplicate("us-west1", 3)

      assert Enum.sort(Enum.map(spot, &elem(&1, 0))) == Enum.sort(Decision.zones("arm64"))

      assert Enum.all?(spot, fn {_zone, _template, body} ->
               body["scheduling"]["provisioningModel"] == "SPOT"
             end)

      {zone, "bob-agent-arm64", body} = standard
      assert region(zone) == "us-central1"
      assert body["scheduling"]["provisioningModel"] == "STANDARD"
      assert body["machineType"] =~ ~r"/machineTypes/n4a-highcpu-8$"

      # Every attempt uses the same name.
      assert length(Enum.uniq_by(attempts, &elem(&1, 2)["name"])) == 1

      assert events(ref, :spot_fallback) == [{%{count: 1}, %{arch: "arm64", reason: "stockout"}}]

      results = for {_m, meta} <- events(ref, :create), do: {meta.provisioning_model, meta.result}
      assert results == List.duplicate({"SPOT", "stockout"}, 10) ++ [{"STANDARD", "ok"}]
      assert events(ref, :create_failure) == []
    end

    test "creates each agent from its own region's template" do
      test = self()

      FakeGCE.stub(fn request ->
        send(test, {:gce, request})

        case request do
          {:list_instances} ->
            {:ok, []}

          {:get_instance_template, region, "bob-agent-amd64"} ->
            items = [%{"key" => "startup-script", "value" => "#!/bin/sh #{region}"}]
            {:ok, put_in(@template, ["metadata", "items"], items)}

          {:create_instance, zone, _template, _body} ->
            if region(zone) == "us-west1", do: :ok, else: {:error, :quota}
        end
      end)

      insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})

      capture_log_lines(fn -> assert :ok = Autoscaler.run(@now) end)

      attempts = creates()
      assert Enum.map(attempts, &region(elem(&1, 0))) == ["us-central1", "us-east1", "us-west1"]

      for {zone, _template, body} <- attempts do
        assert %{"key" => "startup-script", "value" => "#!/bin/sh " <> template_region} =
                 Enum.find(body["metadata"]["items"], &(&1["key"] == "startup-script"))

        assert template_region == region(zone)
      end
    end

    test "moves to the next region after a quota error", %{telemetry: ref} do
      stub_gce([], fn zone, _body ->
        case region(zone) do
          "us-central1" -> {:error, :quota}
          _other -> :ok
        end
      end)

      insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})

      capture_log_lines(fn -> assert :ok = Autoscaler.run(@now) end)

      assert [{central, _, _}, {east, _, body}] = creates()
      assert region(central) == "us-central1"
      assert region(east) == "us-east1"
      assert body["scheduling"]["provisioningModel"] == "SPOT"
      assert events(ref, :spot_fallback) == []
      assert events(ref, :create_failure) == []
    end

    test "counts a create that got no VM anywhere by its worst result", %{telemetry: ref} do
      cases = [
        {fn _zone -> {:error, :stockout} end, "stockout"},
        {fn zone ->
           if region(zone) == "us-east1", do: {:error, :quota}, else: {:error, :stockout}
         end, "quota"},
        {fn zone ->
           case region(zone) do
             "us-east1" -> {:error, :quota}
             "us-west1" -> {:error, {:rejected, {:http, 400, ""}}}
             _other -> {:error, :stockout}
           end
         end, "error"}
      ]

      for {create, reason} <- cases do
        stub_gce([], fn zone, _body -> create.(zone) end)
        insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})

        capture_log_lines(fn -> assert :ok = Autoscaler.run(@now) end)

        assert events(ref, :create_failure) == [{%{count: 1}, %{arch: "amd64", reason: reason}}]

        # A Spot stockout moved the create on to on-demand.
        assert events(ref, :spot_fallback) == [
                 {%{count: 1}, %{arch: "amd64", reason: "stockout"}}
               ]

        assert Enum.any?(creates(), fn {_zone, _template, body} ->
                 body["scheduling"]["provisioningModel"] == "STANDARD"
               end)

        Repo.delete_all(Job)
      end
    end

    test "doesn't try on-demand when Spot got only quota and rejections", %{telemetry: ref} do
      cases = [
        {fn _zone -> {:error, :quota} end, "quota"},
        {fn zone ->
           if region(zone) == "us-west1",
             do: {:error, {:rejected, {:http, 400, ""}}},
             else: {:error, :quota}
         end, "error"}
      ]

      for {create, reason} <- cases do
        stub_gce([], fn zone, _body -> create.(zone) end)
        insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})

        capture_log_lines(fn -> assert :ok = Autoscaler.run(@now) end)

        assert Enum.all?(creates(), fn {_zone, _template, body} ->
                 body["scheduling"]["provisioningModel"] == "SPOT"
               end)

        assert events(ref, :create_failure) == [{%{count: 1}, %{arch: "amd64", reason: reason}}]
        assert events(ref, :spot_fallback) == []
        Repo.delete_all(Job)
      end
    end

    test "stops when it can't tell whether an insert created the instance", %{telemetry: ref} do
      stub_gce([], fn _zone, _body -> {:error, {:timeout, "operation-1"}} end)
      insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})

      capture_log_lines(fn -> assert :ok = Autoscaler.run(@now) end)

      assert [_one] = creates()
      assert events(ref, :spot_fallback) == []
      assert [{%{count: 1}, %{result: "error"}}] = events(ref, :create)

      # The instance may exist, so it isn't counted as a create without a VM.
      assert events(ref, :create_failure) == []
    end

    test "tries the next zone after a zone rejects the instance" do
      stub_gce([], fn zone, _body ->
        case zone do
          "us-central1-f" -> :ok
          _other -> {:error, {:rejected, {:http, 400, "machine type not in zone"}}}
        end
      end)

      insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})

      capture_log_lines(fn -> assert :ok = Autoscaler.run(@now) end)

      attempts = creates()
      assert {"us-central1-f", _template, _body} = List.last(attempts)

      assert Enum.all?(attempts, fn {_zone, _template, body} ->
               body["scheduling"]["provisioningModel"] == "SPOT"
             end)
    end

    test "creates nothing once it no longer holds the lock" do
      stub_gce([])
      insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})

      capture_log_lines(fn -> assert :ok = Autoscaler.run(@now, fn -> false end) end)
      assert creates() == []

      assert :ok = Autoscaler.run(@now, fn -> true end)
      assert [_one] = creates()
    end

    test "checks the lock before each insert" do
      stub_gce([], fn _zone, _body -> {:error, :stockout} end)
      insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})

      leader? = fn ->
        calls = Process.get(:leader_calls, 0)
        Process.put(:leader_calls, calls + 1)
        calls == 0
      end

      capture_log_lines(fn -> assert :ok = Autoscaler.run(@now, leader?) end)

      # The stockout in the first zone moved on to a second insert, which
      # found the lock gone.
      assert [_one] = creates()
      assert Process.get(:leader_calls) == 2
    end

    test "checks the lock before each create" do
      stub_gce([])

      # A small and a large amd64 agent.
      for _ <- 1..10, do: insert_job(module_key: {Bob.Job.BuildDockerErlang, "amd64"})

      leader? = fn ->
        calls = Process.get(:leader_calls, 0)
        Process.put(:leader_calls, calls + 1)
        calls == 0
      end

      capture_log_lines(fn -> assert :ok = Autoscaler.run(@now, leader?) end)

      assert [_one] = creates()
      assert Process.get(:leader_calls) == 2
    end

    test "skips Spot in a region with 2 preemptions in an hour", %{telemetry: ref} do
      stub_gce([])

      insert_agent("bob-agent-amd64-p1",
        zone: "us-central1-a",
        gone_at: ago(1800),
        preempted_at: ago(1800)
      )

      insert_agent("bob-agent-amd64-p2",
        zone: "us-central1-c",
        gone_at: ago(600),
        preempted_at: ago(600)
      )

      # arm64 preemptions in us-east1 don't count for amd64.
      for {name, seconds} <- [{"p3", 1200}, {"p4", 600}] do
        insert_agent("bob-agent-arm64-#{name}",
          arch: "arm64",
          zone: "us-east1-b",
          gone_at: ago(seconds),
          preempted_at: ago(seconds)
        )
      end

      insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})

      assert :ok = Autoscaler.run(@now)

      assert [{zone, _template, body}] = creates()
      assert region(zone) == "us-east1"
      assert body["scheduling"]["provisioningModel"] == "SPOT"
      assert events(ref, :spot_fallback) == []
    end

    test "tries on-demand after Spot fails where a region skipped Spot for preemptions",
         %{telemetry: ref} do
      # Quota alone wouldn't move a create on to on-demand.
      stub_gce([], fn _zone, body ->
        case body["scheduling"]["provisioningModel"] do
          "SPOT" -> {:error, :quota}
          "STANDARD" -> :ok
        end
      end)

      for {name, zone, seconds} <- [{"p1", "us-central1-a", 1800}, {"p2", "us-central1-b", 600}] do
        insert_agent("bob-agent-amd64-#{name}",
          zone: zone,
          gone_at: ago(seconds),
          preempted_at: ago(seconds)
        )
      end

      insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})

      assert :ok = Autoscaler.run(@now)

      attempts = creates()

      spot_regions =
        for {zone, _template, %{"scheduling" => %{"provisioningModel" => "SPOT"}}} <- attempts,
            uniq: true,
            do: region(zone)

      assert spot_regions == ["us-east1", "us-west1"]

      assert {zone, _template, %{"scheduling" => %{"provisioningModel" => "STANDARD"}}} =
               List.last(attempts)

      assert region(zone) == "us-central1"

      assert events(ref, :spot_fallback) == [
               {%{count: 1}, %{arch: "amd64", reason: "preemptions"}}
             ]
    end

    test "creates large agents for weight beyond the alive agents' capacity" do
      stub_gce([instance("bob-agent-amd64-small", status: "PROVISIONING")])

      # 20 Erlang builds of weight 5: 100 against a capacity of 20.
      for _ <- 1..20, do: insert_job(module_key: {Bob.Job.BuildDockerErlang, "amd64"})

      assert :ok = Autoscaler.run(@now)

      assert [{_zone, _template, body}, _second] = creates()
      assert body["machineType"] =~ ~r"/machineTypes/c3d-highcpu-30$"
      assert [%{"initializeParams" => %{"diskSizeGb" => "150"}}] = body["disks"]
      assert %{"key" => "bob-parallel-jobs", "value" => "75"} in body["metadata"]["items"]
    end

    test "leaves a running manifest out of an agent's used capacity" do
      stub_gce([instance("bob-agent-amd64-small")])

      # Four Erlang builds use the small agent's 20; the manifest has its own
      # budget.
      for _ <- 1..4 do
        insert_job(
          module_key: {Bob.Job.BuildDockerErlang, "amd64"},
          state: "running",
          agent: "bob-agent-amd64-small",
          started_at: ago(60)
        )
      end

      insert_job(
        module_key: Bob.Job.DockerManifest,
        state: "running",
        agent: "bob-agent-amd64-small",
        started_at: ago(60)
      )

      assert :ok = Autoscaler.run(@now)
      assert creates() == []
    end

    test "creates nothing with max_agents 0" do
      Application.put_env(:bob, :autoscaler_max_agents, %{"amd64" => 0, "arm64" => 0})
      stub_gce([])
      insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})
      insert_job(module_key: Bob.Job.DockerManifest)

      assert :ok = Autoscaler.run(@now)
      assert creates() == []
    end

    test "creates nothing once agents ran more than the vCPU-hour budget" do
      Application.put_env(:bob, :autoscaler_vcpu_hour_budget, 100)
      stub_gce([])

      insert_agent("bob-agent-amd64-big",
        # 30 vCPUs for 4 hours
        machine_type: "c3d-highcpu-30",
        running_since: ago(5 * 3600),
        running_until: ago(3600),
        gone_at: ago(3600)
      )

      insert_job(module_key: {Bob.Job.BuildOTP, "amd64"})

      assert :ok = Autoscaler.run(@now)
      assert creates() == []
    end
  end

  describe "lock" do
    defp connect() do
      opts = Keyword.take(Repo.config(), [:hostname, :port, :username, :password, :database])
      {:ok, conn} = Postgrex.start_link(opts)
      conn
    end

    test "holds_lock? tells whether this session holds the autoscaler lock" do
      holder = connect()
      other = connect()

      refute Autoscaler.holds_lock?(holder)

      Postgrex.query!(holder, "SELECT pg_try_advisory_lock($1)", [Autoscaler.lock_key()])
      assert Autoscaler.holds_lock?(holder)
      refute Autoscaler.holds_lock?(other)

      Postgrex.query!(holder, "SELECT pg_advisory_unlock($1)", [Autoscaler.lock_key()])
      refute Autoscaler.holds_lock?(holder)
    end
  end

  describe "instances" do
    test "records an instance created at a millisecond timestamp with an offset" do
      instance =
        Bob.GCE.Impl.parse_instance(%{
          "name" => "bob-agent-amd64-abcdefgh",
          "zone" => "zones/us-central1-a",
          "status" => "RUNNING",
          "machineType" => "zones/us-central1-a/machineTypes/c3d-highcpu-8",
          "scheduling" => %{"provisioningModel" => "SPOT"},
          "labels" => %{"bob-agent" => "amd64"},
          "creationTimestamp" => "2026-11-30T03:59:40.880-08:00"
        })

      stub_gce([instance])

      assert :ok = Autoscaler.run(@now)

      assert %{running_since: ~U[2026-11-30 11:59:40.880000Z], running_until: @now} =
               Repo.get_by!(Agent, name: "bob-agent-amd64-abcdefgh")
    end

    test "accrues the vCPU-seconds of staging and running instances", %{telemetry: ref} do
      stub_gce([
        instance("bob-agent-amd64-known", machine_type: "c3d-highcpu-30"),
        instance("bob-agent-arm64-new",
          arch: "arm64",
          machine_type: "n4a-highcpu-8",
          provisioning_model: "STANDARD",
          created_at: ago(40)
        ),
        instance("bob-agent-amd64-provisioning", status: "PROVISIONING")
      ])

      insert_agent("bob-agent-amd64-known",
        machine_type: "c3d-highcpu-30",
        running_until: ago(15)
      )

      assert :ok = Autoscaler.run(@now)

      assert Enum.sort_by(events(ref, :usage), &elem(&1, 1)) == [
               {%{vcpu_seconds: 15 * 30},
                %{arch: "amd64", provisioning_model: "SPOT", machine_type: "c3d-highcpu-30"}},
               {%{vcpu_seconds: 40 * 8},
                %{arch: "arm64", provisioning_model: "STANDARD", machine_type: "n4a-highcpu-8"}}
             ]

      assert %{running_until: @now} = Repo.get_by!(Agent, name: "bob-agent-amd64-known")

      assert %{status: "PROVISIONING", running_since: nil} =
               Repo.get_by!(Agent, name: "bob-agent-amd64-provisioning")
    end

    test "counts a Spot agent that disappears without being deleted as preempted",
         %{telemetry: ref} do
      stub_gce([])
      insert_agent("bob-agent-amd64-preempted", [])
      insert_agent("bob-agent-amd64-retired", deleted_at: ago(60))
      insert_agent("bob-agent-amd64-standard", provisioning_model: "STANDARD")

      assert :ok = Autoscaler.run(@now)

      assert %{gone_at: @now, preempted_at: @now} =
               Repo.get_by!(Agent, name: "bob-agent-amd64-preempted")

      assert %{gone_at: @now, preempted_at: nil} =
               Repo.get_by!(Agent, name: "bob-agent-amd64-retired")

      assert %{gone_at: @now, preempted_at: nil} =
               Repo.get_by!(Agent, name: "bob-agent-amd64-standard")

      assert events(ref, :preemption) == [
               {%{count: 1}, %{arch: "amd64", machine_type: "c3d-highcpu-8"}}
             ]
    end

    test "deletes again an instance still listed 5 minutes after its delete", %{
      telemetry: ref
    } do
      stub_gce([
        instance("bob-agent-amd64-retired"),
        instance("bob-agent-amd64-off", status: "TERMINATED"),
        instance("bob-agent-amd64-deleting", status: "STOPPING")
      ])

      insert_agent("bob-agent-amd64-retired", deleted_at: ago(301))
      insert_agent("bob-agent-amd64-off", status: "TERMINATED", deleted_at: ago(301))
      insert_agent("bob-agent-amd64-deleting", status: "STOPPING", deleted_at: ago(60))

      assert :ok = Autoscaler.run(@now)

      assert_received {:gce, {:delete_instance, _zone, "bob-agent-amd64-retired"}}
      assert_received {:gce, {:delete_instance, _zone, "bob-agent-amd64-off"}}
      refute_received {:gce, {:delete_instance, _zone, "bob-agent-amd64-deleting"}}

      assert %{deleted_at: @now} = Repo.get_by!(Agent, name: "bob-agent-amd64-retired")
      assert events(ref, :delete) == []
    end

    test "doesn't count a Spot agent removed at its maximum run duration as preempted",
         %{telemetry: ref} do
      stub_gce([])
      insert_agent("bob-agent-amd64-day", running_since: ago(24 * 3600 - 120))
      insert_agent("bob-agent-amd64-young", running_since: ago(24 * 3600 - 600))

      assert :ok = Autoscaler.run(@now)

      assert %{gone_at: @now, preempted_at: nil} =
               Repo.get_by!(Agent, name: "bob-agent-amd64-day")

      assert %{preempted_at: @now} = Repo.get_by!(Agent, name: "bob-agent-amd64-young")
      assert [{%{count: 1}, _metadata}] = events(ref, :preemption)
    end

    test "deletes instances an agent left powered off", %{telemetry: ref} do
      stub_gce([
        instance("bob-agent-arm64-off",
          arch: "arm64",
          status: "TERMINATED",
          zone: "us-central1-b"
        )
      ])

      assert :ok = Autoscaler.run(@now)

      assert_received {:gce, {:delete_instance, "us-central1-b", "bob-agent-arm64-off"}}
      assert %{deleted_at: @now} = Repo.get_by!(Agent, name: "bob-agent-arm64-off")
      assert events(ref, :delete) == [{%{count: 1}, %{arch: "arm64", reason: "stopped"}}]

      # Not deleted again on the next tick.
      assert :ok = Autoscaler.run(DateTime.add(@now, 15, :second))
      refute_received {:gce, {:delete_instance, _zone, _name}}
    end
  end
end
