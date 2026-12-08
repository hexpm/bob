defmodule Bob.ApplicationTest do
  # Some tests change the node's role and PATH.
  use ExUnit.Case, async: false

  setup do
    previous =
      for key <- [:master?, :dockerhub_username, :dockerhub_password],
          do: {key, Application.fetch_env(:bob, key)}

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:bob, key, value)
          :error -> Application.delete_env(:bob, key)
        end
      end
    end)

    :ok
  end

  test "PromEx starts before the repo so it sees the repo's init telemetry" do
    children = Bob.Application.children()

    assert Enum.find_index(children, &(&1 == Bob.PromEx)) <
             Enum.find_index(children, &(&1 == Bob.Repo))
  end

  test "starts the counters at zero after PromEx and before what emits their events" do
    children = Bob.Application.children()
    index = &Enum.find_index(children, &1)

    prom_ex = index.(&(&1 == Bob.PromEx))
    jobs = index.(&match?(%{id: {Bob.PromEx.Plugins.Bob, :initialize_counters}}, &1))
    pool = index.(&match?(%{id: {Bob.PromEx.Plugins.DbConnection, :initialize_counters}}, &1))

    assert prom_ex < jobs
    assert jobs < index.(&match?(%{id: :runner}, &1))
    assert jobs < index.(&(&1 == BobWeb.Endpoint))
    assert prom_ex < pool
    assert pool < index.(&match?({DBConnection.TelemetryListener, _opts}, &1))
    assert pool < index.(&(&1 == Bob.Repo))

    agents = index.(&match?(%{id: {Bob.PromEx.Plugins.Autoscaler, :initialize_counters}}, &1))
    assert prom_ex < agents
    assert agents < index.(&(&1 == Bob.Repo))
  end

  test "starts the web UI and its caches only on the master" do
    Application.put_env(:bob, :master?, true)
    children = Bob.Application.children()

    assert BobWeb.Endpoint in children
    assert {Phoenix.PubSub, name: Bob.PubSub} in children
    assert Bob.Cache in children
    assert Bob.Repo in children
    refute Bob.MasterTimeout in children

    Application.put_env(:bob, :master?, false)
    children = Bob.Application.children()

    refute BobWeb.Endpoint in children
    refute {Phoenix.PubSub, name: Bob.PubSub} in children
    refute Bob.Cache in children
    refute Bob.Repo in children
    assert Bob.DockerHub.Auth in children
    assert Bob.DockerHub.RateLimiter in children
  end

  describe "auth_docker/0" do
    setup do
      dir = Path.join(System.tmp_dir!(), "bob-docker-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)

      File.write!(Path.join(dir, "docker"), """
      #!/bin/sh
      printf '%s\\n' "$@" > '#{dir}/args'
      cat > '#{dir}/stdin'
      """)

      File.chmod!(Path.join(dir, "docker"), 0o755)

      path = System.get_env("PATH")
      System.put_env("PATH", "#{dir}:#{path}")

      on_exit(fn ->
        System.put_env("PATH", path)
        File.rm_rf!(dir)
      end)

      Application.put_env(:bob, :dockerhub_username, "hexbob")
      Application.put_env(:bob, :dockerhub_password, ~s(dckr_pat_'a" $b \\n))

      {:ok, dir: dir}
    end

    test "logs an agent in to Docker Hub with the password on stdin", %{dir: dir} do
      Application.put_env(:bob, :master?, false)

      assert Bob.Application.auth_docker() == :ok

      assert File.read!(Path.join(dir, "args")) ==
               "login\ndocker.io\n--username\nhexbob\n--password-stdin\n"

      assert File.read!(Path.join(dir, "stdin")) == ~s(dckr_pat_'a" $b \\n)
    end

    test "doesn't log the master in to Docker Hub", %{dir: dir} do
      Application.put_env(:bob, :master?, true)

      assert Bob.Application.auth_docker() == :ok

      refute File.exists?(Path.join(dir, "args"))
    end
  end
end
