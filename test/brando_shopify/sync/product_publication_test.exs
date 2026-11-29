defmodule BrandoShopify.Sync.ProductPublicationTest do
  @moduledoc """
  What `Sync.sync_product/2` records about a product's Storefront publication,
  and the one more look it queues for a product it first finds unpublished.
  """

  use BrandoShopify.DataCase, async: false

  alias BrandoShopify.Catalog.Product
  alias BrandoShopify.Sync
  alias BrandoShopify.Workers.Product, as: ProductWorker

  @oban __MODULE__.Oban

  @store [
    shop_domain: "demo.myshopify.com",
    admin_access_token: "admin-token",
    storefront_token_type: :private,
    storefront_access_token: "storefront-token",
    repo: TestRepo,
    http: ShopifyStub,
    oban_name: @oban
  ]

  # Not async: the worker finds its store in the application environment.
  setup do
    stores = Application.get_env(:brando_shopify, :stores)
    Application.put_env(:brando_shopify, :stores, default: @store)

    on_exit(fn ->
      if stores,
        do: Application.put_env(:brando_shopify, :stores, stores),
        else: Application.delete_env(:brando_shopify, :stores)
    end)

    start_supervised!(
      {Oban, name: @oban, repo: TestRepo, testing: :manual, notifier: Oban.Notifiers.PG}
    )

    %{config: config(oban_name: @oban)}
  end

  # Shopify has product 1, and its sales channel publishes what `published` says.
  defp serve(published) do
    ShopifyStub.serve(fn
      "BrandoShopifyProduct", _variables ->
        %{"data" => %{"product" => product_node(1)}}

      "StorefrontProductPublication", variables ->
        ShopifyStub.publication(variables, published)
    end)
  end

  defp jobs, do: TestRepo.all(Oban.Job)

  test "a published product is recorded as published, and nothing is queued",
       %{config: config} do
    serve(:all)

    assert {:ok, %Product{on_storefront: true}} =
             Sync.sync_product(product_gid(1), config: config)

    assert %Product{on_storefront: true} = TestRepo.get_by!(Product, shopify_id: product_gid(1))
    assert jobs() == []
  end

  test "the first not-published answer hides the product and queues one more look",
       %{config: config} do
    serve([])

    assert {:ok, %Product{on_storefront: false}} =
             Sync.sync_product(product_gid(1), config: config)

    assert [%Oban.Job{state: "scheduled", worker: worker, args: args} = job] = jobs()
    assert worker == inspect(ProductWorker)
    assert args == %{"store" => "default", "action" => "recheck", "product_id" => product_gid(1)}
    assert DateTime.diff(job.scheduled_at, DateTime.utc_now()) in 290..300

    # The look finds it still unpublished, and does not queue another.
    assert {:ok, %Product{on_storefront: false}} = ProductWorker.perform(job)
    assert [_only] = jobs()
  end

  test "the look finds a product the Storefront API has caught up with", %{config: config} do
    serve([])
    {:ok, _product} = Sync.sync_product(product_gid(1), config: config)
    [job] = jobs()

    serve(:all)

    assert {:ok, %Product{on_storefront: true}} = ProductWorker.perform(job)
    assert %Product{on_storefront: true} = TestRepo.get_by!(Product, shopify_id: product_gid(1))
  end

  test "a product taken off the channel is looked at once more too", %{config: config} do
    serve(:all)
    {:ok, _product} = Sync.sync_product(product_gid(1), config: config)

    serve([])
    {:ok, _product} = Sync.sync_product(product_gid(1), config: config)

    assert [%Oban.Job{args: %{"action" => "recheck"}}] = jobs()
  end

  test "a store with no Storefront credential is not asked, and its product stays unchecked" do
    config = config(storefront_token_type: :none, storefront_access_token: nil, oban_name: @oban)

    ShopifyStub.serve(fn "BrandoShopifyProduct", _variables ->
      %{"data" => %{"product" => product_node(1)}}
    end)

    assert {:ok, %Product{on_storefront: nil}} = Sync.sync_product(product_gid(1), config: config)
    assert ShopifyStub.operations() == ["BrandoShopifyProduct"]
    assert jobs() == []
  end
end
