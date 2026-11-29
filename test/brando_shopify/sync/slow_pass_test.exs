defmodule BrandoShopify.Sync.SlowPassTest do
  use BrandoShopify.DataCase, async: true

  alias BrandoShopify.Catalog.Product
  alias BrandoShopify.Error
  alias BrandoShopify.Sync
  alias BrandoShopify.Sync.Run
  alias BrandoShopify.Sync.SlowPass

  defp runs, do: TestRepo.all(Run)

  defp insert_run!(attrs) do
    %Run{}
    |> Run.changeset(Map.merge(%{store: "default", kind: :reconcile, status: :completed}, attrs))
    |> TestRepo.insert!()
  end

  defp hours_ago(hours), do: DateTime.add(DateTime.utc_now(), -hours * 3_600)

  describe "run/1" do
    test "runs the checks and records what they changed", %{config: config} do
      sync_product!(config, 1, collections: [10])
      sync_product!(config, 2, collections: [11])
      age_catalog!()
      ShopifyStub.serve_listings([product_gid(1)], [collection_gid(10)])

      assert Sync.slow_pass(config: config) ==
               {:ok, %{deleted: %{products: 1, collections: 1}}}

      assert live_ids(Product) == [product_gid(1)]

      # A :reconcile run in its own phase, so that a host's generated admin
      # screen, which matches on kind, has a clause for it.
      assert [%Run{kind: :reconcile, phase: :slow_pass, status: :completed} = run] = runs()
      assert run.object_count == 2
      assert run.store == "default"
      assert %DateTime{} = run.started_at
      assert %DateTime{} = run.completed_at
      assert run.error == nil
    end

    test "a failed check fails the pass and says which", %{config: config} do
      sync_product!(config, 1)
      age_catalog!()
      ShopifyStub.serve_listings([], [])

      assert {:error, %Error{kind: :refused}} = Sync.slow_pass(config: config)

      assert [%Run{phase: :slow_pass, status: :failed, object_count: 0} = run] = runs()
      assert %{"check" => "deleted", "kind" => "refused", "message" => _} = stored(run).error
      assert %DateTime{} = run.completed_at
    end

    defp stored(run), do: TestRepo.get!(Run, run.id)
  end

  describe "due?/2" do
    test "the first pass is due at once", %{config: config} do
      assert SlowPass.due?(config)
      assert Sync.slow_pass_due?(config: config)
    end

    test "not again until the interval has passed since the last began", %{config: config} do
      insert_run!(%{phase: :slow_pass, started_at: hours_ago(23)})

      refute SlowPass.due?(config)
      assert SlowPass.due?(config, DateTime.add(DateTime.utc_now(), 3_601))
      assert SlowPass.due?(config(slow_pass_interval: 3_600))
    end

    test "a pass that failed, or is still running, leaves the next one due",
         %{config: config} do
      insert_run!(%{phase: :slow_pass, status: :failed, started_at: hours_ago(1)})
      insert_run!(%{phase: :slow_pass, status: :running, started_at: hours_ago(1)})

      assert SlowPass.due?(config)
    end

    test "other runs do not count: a change fetch, another store's pass", %{config: config} do
      insert_run!(%{started_at: hours_ago(1), completed_at: hours_ago(1)})
      insert_run!(%{kind: :full, phase: :inventory, started_at: hours_ago(1)})
      insert_run!(%{store: "other", phase: :slow_pass, started_at: hours_ago(1)})

      assert SlowPass.due?(config)
    end

    test "never, when the store says so", %{config: _config} do
      refute SlowPass.due?(config(slow_pass_interval: :never))
    end
  end

  test "a slow pass does not move where reconciliation resumes from", %{config: config} do
    fetched_at = hours_ago(2)
    insert_run!(%{started_at: fetched_at, completed_at: fetched_at})
    insert_run!(%{phase: :slow_pass, started_at: hours_ago(1), completed_at: hours_ago(1)})

    assert DateTime.compare(Sync.last_completed_at(config: config), fetched_at) == :eq
  end
end
