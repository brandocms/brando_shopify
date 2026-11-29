defmodule BrandoShopify.Sync.SweepTest do
  use BrandoShopify.DataCase, async: false

  alias BrandoShopify.Catalog.Collection
  alias BrandoShopify.Catalog.CollectionProduct
  alias BrandoShopify.Catalog.ContextVariant
  alias BrandoShopify.Catalog.InventoryItem
  alias BrandoShopify.Catalog.InventoryLevel
  alias BrandoShopify.Catalog.Product
  alias BrandoShopify.Catalog.ProductContext
  alias BrandoShopify.Catalog.Variant
  alias BrandoShopify.Error
  alias BrandoShopify.Sync
  alias BrandoShopify.Sync.Persister
  alias BrandoShopify.Sync.Sweep

  describe "what the listing no longer holds" do
    test "a product goes, with everything that hangs on it", %{config: config} do
      kept = sync_product!(config, 1, collections: [10])
      gone = sync_product!(config, 2, collections: [10])
      add_context!(config, kept)
      add_context!(config, gone)
      age_catalog!()

      ShopifyStub.serve_listings([product_gid(1)], [collection_gid(10)])

      assert Sweep.run(config) == {:ok, %{products: 1, collections: 0}}

      assert live_ids(Product) == [product_gid(1)]
      assert live_ids(Variant) == ["gid://shopify/ProductVariant/1"]
      assert live_ids(InventoryItem) == ["gid://shopify/InventoryItem/1"]
      assert live_ids(InventoryLevel) == ["gid://shopify/InventoryLevel/1"]
      assert {live_count(ProductContext, kept), live_count(ContextVariant, kept)} == {1, 1}
      assert {live_count(ProductContext, gone), live_count(ContextVariant, gone)} == {0, 0}

      # The row stays, so a CMS relation to it still resolves.
      assert %Product{deleted_at: %DateTime{}} = TestRepo.get(Product, gone.id)
    end

    test "a collection goes, and its membership with it", %{config: config} do
      sync_product!(config, 1, collections: [10, 11])
      age_catalog!()

      ShopifyStub.serve_listings([product_gid(1)], [collection_gid(10)])

      assert Sweep.run(config) == {:ok, %{products: 0, collections: 1}}

      assert live_ids(Collection) == [collection_gid(10)]
      assert live_ids(Product) == [product_gid(1)]

      kept = TestRepo.get_by!(Collection, shopify_id: collection_gid(10))
      assert [%CollectionProduct{collection_id: id}] = TestRepo.all(CollectionProduct)
      assert id == kept.id
    end

    test "a collection with no products in it stays while Shopify lists it", %{config: config} do
      sync_product!(config, 1)
      sync_collection!(config, 10)
      age_catalog!()

      ShopifyStub.serve_listings([product_gid(1)], [collection_gid(10)])

      assert Sweep.run(config) == {:ok, %{products: 0, collections: 0}}
      assert live_ids(Collection) == [collection_gid(10)]
    end

    test "the last collection goes when Shopify lists products and no collections",
         %{config: config} do
      sync_product!(config, 1, collections: [10])
      age_catalog!()

      ShopifyStub.serve_listings([product_gid(1)], [])

      assert Sweep.run(config) == {:ok, %{products: 0, collections: 1}}
      assert live_ids(Collection) == []
    end

    test "a row on a later page of the listing is in the listing", %{config: config} do
      for number <- 1..3, do: sync_product!(config, number)
      age_catalog!()

      ShopifyStub.serve(fn
        "BrandoShopifyProductIds", %{"after" => nil} ->
          ShopifyStub.id_page("products", [product_gid(1)], "page-2")

        "BrandoShopifyProductIds", %{"after" => "page-2"} ->
          ShopifyStub.id_page("products", [product_gid(3)])

        "BrandoShopifyCollectionIds", _variables ->
          ShopifyStub.id_page("collections", [])
      end)

      assert Sweep.run(config) == {:ok, %{products: 1, collections: 0}}
      assert live_ids(Product) == [product_gid(1), product_gid(3)]
    end

    test "another store's rows are not this sweep's business", %{config: config} do
      other = config(shop_domain: "other.myshopify.com") |> Map.put(:name, :other)
      sync_product!(config, 1)
      sync_product!(other, 2, collections: [20])
      age_catalog!()

      ShopifyStub.serve_listings([product_gid(1)], [])

      assert Sweep.run(config) == {:ok, %{products: 0, collections: 0}}
      assert live_ids(Product) == [product_gid(1), product_gid(2)]
      assert live_ids(Collection) == [collection_gid(20)]
    end

    test "a row that is already tombstoned is left as it was", %{config: config} do
      sync_product!(config, 1)
      gone = sync_product!(config, 2)
      {:ok, _} = Sync.delete_product(gone.shopify_id, config: config)
      age_catalog!()
      before = TestRepo.get(Product, gone.id)

      ShopifyStub.serve_listings([product_gid(1)], [])

      assert Sweep.run(config) == {:ok, %{products: 0, collections: 0}}
      assert TestRepo.get(Product, gone.id).deleted_at == before.deleted_at
    end
  end

  describe "a listing that cannot be trusted" do
    setup %{config: config} do
      sync_product!(config, 1, collections: [10])
      sync_product!(config, 2, collections: [11])
      age_catalog!()
      :ok
    end

    test "a failed page ends the sweep with nothing tombstoned", %{config: config} do
      ShopifyStub.serve(fn
        "BrandoShopifyProductIds", %{"after" => nil} ->
          ShopifyStub.id_page("products", [product_gid(1)], "page-2")

        "BrandoShopifyProductIds", %{"after" => "page-2"} ->
          Req.Response.new(status: 502, body: "Bad Gateway")
      end)

      assert {:error, %Error{kind: :http, status: 502}} = Sweep.run(config)
      assert_untouched()
    end

    test "a page with GraphQL errors beside its data ends it too", %{config: config} do
      ShopifyStub.serve(fn "BrandoShopifyProductIds", _variables ->
        "products"
        |> ShopifyStub.id_page([product_gid(1)])
        |> Map.put("errors", [%{"message" => "Throttled"}])
      end)

      assert {:error, %Error{kind: :graphql, message: "Throttled"}} = Sweep.run(config)
      assert_untouched()
    end

    test "a page that promises more without a cursor ends it", %{config: config} do
      ShopifyStub.serve(fn "BrandoShopifyProductIds", _variables ->
        put_in(
          ShopifyStub.id_page("products", [product_gid(1)]),
          ["data", "products", "pageInfo", "hasNextPage"],
          true
        )
      end)

      assert {:error, %Error{kind: :invalid_response}} = Sweep.run(config)
      assert_untouched()
    end

    test "a complete product listing is not acted on when the collection listing fails",
         %{config: config} do
      ShopifyStub.serve(fn
        "BrandoShopifyProductIds", _variables ->
          ShopifyStub.id_page("products", [product_gid(1)])

        "BrandoShopifyCollectionIds", _variables ->
          {:error, %Req.TransportError{reason: :timeout}}
      end)

      assert {:error, %Error{kind: :transport}} = Sweep.run(config)
      assert_untouched()
    end

    test "no products at all is refused, collections included", %{config: config} do
      ShopifyStub.serve_listings([], [])

      assert {:error, %Error{kind: :refused, message: message}} = Sweep.run(config)
      assert message =~ "demo.myshopify.com"
      assert message =~ "holds 2"
      assert_untouched()
    end

    test "no products at all is believed when the caller says the store is empty",
         %{config: config} do
      ShopifyStub.serve_listings([], [])

      assert Sync.sweep_deleted(config: config, allow_empty: true) ==
               {:ok, %{products: 2, collections: 2}}

      assert live_ids(Product) == []
      assert live_ids(Collection) == []
    end

    defp assert_untouched do
      assert live_ids(Product) == [product_gid(1), product_gid(2)]
      assert live_ids(Collection) == [collection_gid(10), collection_gid(11)]
      assert length(live_ids(Variant)) == 2
      assert TestRepo.aggregate(CollectionProduct, :count) == 2
    end
  end

  test "an empty listing is nothing to refuse when the catalog is empty too", %{config: config} do
    ShopifyStub.serve_listings([], [])

    assert Sweep.run(config) == {:ok, %{products: 0, collections: 0}}
  end

  describe "a row synced after the sweep began" do
    test "is spared: a product created while the listing was read", %{config: config} do
      sync_product!(config, 1)
      sync_product!(config, 2)
      age_catalog!()

      # Product 3 is created in Shopify after the listing passed its place, and
      # its products/create webhook is handled before the sweep reaches the rows.
      ShopifyStub.serve_listings([product_gid(1)], [collection_gid(30)], fn
        "BrandoShopifyCollectionIds", _variables ->
          sync_product!(config, 3, collections: [31])
          nil

        _operation, _variables ->
          nil
      end)

      assert Sweep.run(config) == {:ok, %{products: 1, collections: 0}}
      assert live_ids(Product) == [product_gid(1), product_gid(3)]
      assert live_ids(Collection) == [collection_gid(31)]
    end

    test "is spared: a product re-synced while the listing was read", %{config: config} do
      sync_product!(config, 1)
      sync_product!(config, 2)
      age_catalog!()

      ShopifyStub.serve_listings([product_gid(1)], [], fn
        "BrandoShopifyCollectionIds", _variables ->
          sync_product!(config, 2)
          nil

        _operation, _variables ->
          nil
      end)

      assert Sweep.run(config) == {:ok, %{products: 0, collections: 0}}
      assert live_ids(Product) == [product_gid(1), product_gid(2)]
    end
  end

  test "a row synced between the listing and the tombstoning is spared", %{config: config} do
    sync_product!(config, 1, collections: [10])
    age_catalog!()
    cutoff = DateTime.utc_now()
    unlisted = %{products: [product_gid(1)], collections: [collection_gid(10)]}

    sync_product!(config, 1, collections: [10])

    assert Persister.tombstone_unlisted(TestRepo, config.name, unlisted, cutoff) ==
             {:ok, %{products: 0, collections: 0}}

    assert live_ids(Product) == [product_gid(1)]
    assert live_ids(Collection) == [collection_gid(10)]
  end

  describe "collections/1" do
    test "sweeps the collections and leaves the products alone", %{config: config} do
      sync_product!(config, 1, collections: [10])
      sync_product!(config, 2, collections: [11])
      age_catalog!()

      ShopifyStub.serve_listings([], [collection_gid(10)])

      assert Sweep.collections(config) == {:ok, %{products: 0, collections: 1}}
      assert live_ids(Product) == [product_gid(1), product_gid(2)]
      assert live_ids(Collection) == [collection_gid(10)]
      assert ShopifyStub.operations() == ["BrandoShopifyCollectionIds"]
    end
  end
end
