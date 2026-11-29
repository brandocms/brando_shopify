defmodule BrandoShopify.Workers.ReconcileTest do
  # Not async: the worker finds its store in the application environment.
  use BrandoShopify.DataCase, async: false

  alias BrandoShopify.Catalog.Product
  alias BrandoShopify.Error
  alias BrandoShopify.Sync
  alias BrandoShopify.Sync.Run
  alias BrandoShopify.Sync.SlowPass
  alias BrandoShopify.Workers.Reconcile

  # What a slow pass asks Shopify: the two ID listings, then which of the
  # products that are left the storefront's sales channel publishes.
  @slow_pass [
    "BrandoShopifyProductIds",
    "BrandoShopifyCollectionIds",
    "StorefrontProductPublication"
  ]

  setup do
    stores = Application.get_env(:brando_shopify, :stores)
    put_store([])

    on_exit(fn ->
      if stores,
        do: Application.put_env(:brando_shopify, :stores, stores),
        else: Application.delete_env(:brando_shopify, :stores)
    end)
  end

  defp put_store(overrides) do
    store =
      Keyword.merge(
        [
          shop_domain: "demo.myshopify.com",
          admin_access_token: "admin-token",
          storefront_token_type: :private,
          storefront_access_token: "storefront-token",
          repo: TestRepo,
          http: ShopifyStub
        ],
        overrides
      )

    Application.put_env(:brando_shopify, :stores, default: store)
  end

  # Shopify reports no changed products, and lists product 1 and no collections.
  defp serve(extra \\ fn _operation, _variables -> nil end) do
    ShopifyStub.serve_listings([product_gid(1)], [], fn operation, variables ->
      extra.(operation, variables) || changed(operation)
    end)
  end

  defp changed("BrandoShopifyProductsUpdated"), do: ShopifyStub.id_page("products", [])
  defp changed(_operation), do: nil

  defp perform(args \\ %{}) do
    Reconcile.perform(%Oban.Job{args: Map.merge(%{"store" => "default"}, args)})
  end

  defp catalog!(config) do
    sync_product!(config, 1)
    sync_product!(config, 2)
    age_catalog!()
  end

  test "a scheduled run makes the first slow pass, and removes what Shopify deleted",
       %{config: config} do
    catalog!(config)
    serve()

    assert perform() == {:ok, 0}

    assert ShopifyStub.operations() == ["BrandoShopifyProductsUpdated" | @slow_pass]
    assert live_ids(Product) == [product_gid(1)]
    assert [:products, :slow_pass] = Run |> TestRepo.all() |> Enum.map(& &1.phase) |> Enum.sort()
  end

  test "the next scheduled run only fetches changes", %{config: config} do
    catalog!(config)
    serve()
    assert perform() == {:ok, 0}
    ShopifyStub.operations()

    # Product 1 is deleted in Shopify too, a quarter of an hour later.
    ShopifyStub.serve_listings([], [], fn operation, _variables -> changed(operation) end)

    assert perform() == {:ok, 0}
    assert ShopifyStub.operations() == ["BrandoShopifyProductsUpdated"]
    assert live_ids(Product) == [product_gid(1)]
  end

  test "a scheduled run makes a slow pass again once the interval has passed",
       %{config: config} do
    catalog!(config)
    serve()
    assert perform() == {:ok, 0}
    ShopifyStub.operations()

    TestRepo.update_all(Run, set: [started_at: DateTime.add(DateTime.utc_now(), -86_401)])

    assert perform() == {:ok, 0}
    assert ShopifyStub.operations() == ["BrandoShopifyProductsUpdated" | @slow_pass]
  end

  test "a run that asks for a slow pass gets one, whenever the last was", %{config: config} do
    catalog!(config)
    serve()
    assert perform() == {:ok, 0}
    ShopifyStub.operations()
    sync_product!(config, 3)
    age_catalog!()

    assert perform(%{"slow_pass" => true}) == {:ok, 0}
    assert ShopifyStub.operations() == ["BrandoShopifyProductsUpdated" | @slow_pass]
    assert live_ids(Product) == [product_gid(1)]
  end

  test "no scheduled slow pass for a store that turned them off; one on request",
       %{config: config} do
    put_store(slow_pass_interval: :never)
    catalog!(config)
    serve()

    assert perform() == {:ok, 0}
    assert ShopifyStub.operations() == ["BrandoShopifyProductsUpdated"]

    assert perform(%{"slow_pass" => true}) == {:ok, 0}
    assert live_ids(Product) == [product_gid(1)]
  end

  test "a slow pass that fails fails the job, and the next waits an hour", %{config: config} do
    catalog!(config)

    serve(fn
      "BrandoShopifyProductIds", _variables -> Req.Response.new(status: 503, body: "")
      _operation, _variables -> nil
    end)

    assert {:error, %Error{kind: :http, status: 503}} = perform()
    assert live_ids(Product) == [product_gid(1), product_gid(2)]
    ShopifyStub.operations()

    # Oban's retry of the job, and the ticks of the next hour, fetch changes
    # and do not list the catalog again.
    refute Sync.slow_pass_due?(config: config)
    assert perform() == {:ok, 0}
    assert ShopifyStub.operations() == ["BrandoShopifyProductsUpdated"]

    assert SlowPass.due?(config, DateTime.add(DateTime.utc_now(), 3_601))
  end

  test "a slow pass that is refused cancels the job rather than retrying it",
       %{config: config} do
    catalog!(config)
    ShopifyStub.serve_listings([], [], fn operation, _variables -> changed(operation) end)

    assert {:cancel, %Error{kind: :refused}} = perform()
    assert live_ids(Product) == [product_gid(1), product_gid(2)]
  end

  test "a store with no Storefront credential is not asked about publication",
       %{config: config} do
    put_store(storefront_token_type: :none, storefront_access_token: nil)
    catalog!(config)
    serve()

    assert perform() == {:ok, 0}

    assert ShopifyStub.operations() ==
             [
               "BrandoShopifyProductsUpdated",
               "BrandoShopifyProductIds",
               "BrandoShopifyCollectionIds"
             ]

    assert %Product{on_storefront: nil} = TestRepo.get_by!(Product, shopify_id: product_gid(1))
  end

  test "a change fetch that fails does not keep the slow pass from running",
       %{config: config} do
    catalog!(config)

    serve(fn
      "BrandoShopifyProductsUpdated", _variables -> Req.Response.new(status: 503, body: "")
      _operation, _variables -> nil
    end)

    assert {:error, %Error{kind: :http, status: 503}} = perform()
    assert live_ids(Product) == [product_gid(1)]
    refute Sync.slow_pass_due?(config: config)
  end
end
