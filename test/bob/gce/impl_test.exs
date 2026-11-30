defmodule Bob.GCE.ImplTest do
  use ExUnit.Case, async: true

  test "parses an instance from the Compute Engine API" do
    instance = %{
      "name" => "bob-agent-arm64-abcdefgh",
      "zone" => "https://www.googleapis.com/compute/v1/projects/hexpm-prod/zones/us-central1-b",
      "status" => "RUNNING",
      "machineType" =>
        "https://www.googleapis.com/compute/v1/projects/hexpm-prod/zones/us-central1-b/machineTypes/n4a-highcpu-32",
      "scheduling" => %{"provisioningModel" => "SPOT"},
      "labels" => %{"bob-agent" => "arm64"},
      "creationTimestamp" => "2026-11-30T04:00:00.123-08:00"
    }

    assert Bob.GCE.Impl.parse_instance(instance) == %{
             name: "bob-agent-arm64-abcdefgh",
             zone: "us-central1-b",
             status: "RUNNING",
             machine_type: "n4a-highcpu-32",
             provisioning_model: "SPOT",
             arch: "arm64",
             created_at: ~U[2026-11-30 12:00:00.123000Z]
           }

    instance = Map.drop(instance, ["scheduling", "creationTimestamp"])

    assert %{provisioning_model: "STANDARD", created_at: nil} =
             Bob.GCE.Impl.parse_instance(instance)
  end

  test "fails a list page that names unreachable zones" do
    instance = %{
      "name" => "bob-agent-amd64-abcdefgh",
      "zone" => "zones/us-central1-a",
      "status" => "RUNNING",
      "machineType" => "zones/us-central1-a/machineTypes/c3d-highcpu-8",
      "labels" => %{"bob-agent" => "amd64"}
    }

    page = %{
      "items" => %{"zones/us-central1-a" => %{"instances" => [instance]}},
      "nextPageToken" => "next"
    }

    assert {:ok, [%{name: "bob-agent-amd64-abcdefgh"}], "next"} =
             Bob.GCE.Impl.parse_list_page(page)

    page = Map.put(page, "unreachables", ["zones/us-central1-b"])

    assert Bob.GCE.Impl.parse_list_page(page) ==
             {:error, {:unreachable, ["zones/us-central1-b"]}}
  end

  test "fails a list page with an unreachable zone scope, not with an empty one" do
    empty = %{"warning" => %{"code" => "NO_RESULTS_ON_PAGE", "message" => "no results"}}
    page = %{"items" => %{"zones/us-central1-c" => empty}}

    assert Bob.GCE.Impl.parse_list_page(page) == {:ok, [], nil}

    unreachable = %{"warning" => %{"code" => "UNREACHABLE", "message" => "unreachable"}}
    page = put_in(page, ["items", "zones/us-central1-b"], unreachable)

    assert Bob.GCE.Impl.parse_list_page(page) ==
             {:error, {:unreachable, ["zones/us-central1-b"]}}
  end
end
