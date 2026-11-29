defmodule BrandoShopify.Sync.FullImportTest do
  @moduledoc """
  What a full import does to rows that were already there: the two bulk phases
  run through `Sync.complete_bulk/2` as the `bulk_operations/finish` webhook
  worker runs them.
  """

  use BrandoShopify.DataCase, async: false

  alias BrandoShopify.Catalog.Collection
  alias BrandoShopify.Catalog.ContextVariant
  alias BrandoShopify.Catalog.Product
  alias BrandoShopify.Catalog.ProductContext
  alias BrandoShopify.Catalog.Variant
  alias BrandoShopify.Error
  alias BrandoShopify.Sync
  alias BrandoShopify.Sync.Run

  @products_operation "gid://shopify/BulkOperation/1"
  @inventory_operation "gid://shopify/BulkOperation/2"
  @export_url "https://files.example/products.jsonl"

  # A store whose product export holds `lines`, whose inventory export is
  # empty, and which lists `collection_ids`.
  defp import_config(lines, collection_ids) do
    export = Enum.map_join(lines, "\n", &Jason.encode!/1)
    config = config(req_options: [plug: &Plug.Conn.send_resp(&1, 200, export)])

    ShopifyStub.serve(fn
      "BrandoShopifyBulkProducts", _variables ->
        started("bulkOperationRunQuery", @products_operation)

      "BrandoShopifyBulkInventory", _variables ->
        started("bulkOperationRunQuery", @inventory_operation)

      "BrandoShopifyBulkOperation", %{"id" => @products_operation} ->
        completed(@products_operation, if(lines != [], do: @export_url))

      "BrandoShopifyBulkOperation", %{"id" => @inventory_operation} ->
        completed(@inventory_operation, nil)

      "BrandoShopifyCollectionIds", _variables ->
        ShopifyStub.id_page("collections", collection_ids)

      "StorefrontProductPublication", variables ->
        ShopifyStub.publication(variables)
    end)

    config
  end

  defp started(root, id) do
    %{"data" => %{root => %{"bulkOperation" => %{"id" => id}, "userErrors" => []}}}
  end

  defp completed(id, url) do
    %{"data" => %{"bulkOperation" => %{"id" => id, "status" => "COMPLETED", "url" => url}}}
  end

  # A product's lines in the export: itself, then its children by `__parentId`.
  defp export_lines(number, opts \\ []) do
    node = product_node(number, opts)
    parent = %{"__parentId" => node["id"]}

    [Map.drop(node, ["variants", "collections"])] ++
      Enum.map(
        node["variants"]["nodes"],
        &(&1 |> Map.delete("inventoryItem") |> Map.merge(parent))
      ) ++
      Enum.map(node["collections"]["nodes"], &Map.merge(&1, parent))
  end

  test "tombstones the products the export no longer holds, and what hangs on them" do
    config = import_config(export_lines(1, collections: [10]), [collection_gid(10)])
    sync_product!(config, 1, collections: [10])
    gone = sync_product!(config, 2, collections: [10])
    add_context!(config, gone)
    age_catalog!()

    assert {:ok, %Run{phase: :products, status: :running}} = Sync.start_full(config: config)

    assert {:ok, %Run{phase: :inventory, object_count: 1}} =
             Sync.complete_bulk(@products_operation, config: config)

    # Nothing is tombstoned until the whole import is in.
    assert live_ids(Product) == [product_gid(1), product_gid(2)]

    assert {:ok, %Run{status: :completed}} =
             Sync.complete_bulk(@inventory_operation, config: config)

    assert live_ids(Product) == [product_gid(1)]
    assert live_ids(Variant) == ["gid://shopify/ProductVariant/1"]
    assert {live_count(ProductContext, gone), live_count(ContextVariant, gone)} == {0, 0}
    assert %Product{deleted_at: %DateTime{}} = TestRepo.get(Product, gone.id)
  end

  test "keeps a product a webhook synced while the import was running" do
    config = import_config(export_lines(1), [])
    sync_product!(config, 1)
    age_catalog!()

    {:ok, _run} = Sync.start_full(config: config)
    # Created in Shopify after the export was taken, so not in it.
    sync_product!(config, 3)
    {:ok, _run} = Sync.complete_bulk(@products_operation, config: config)
    {:ok, _run} = Sync.complete_bulk(@inventory_operation, config: config)

    assert live_ids(Product) == [product_gid(1), product_gid(3)]
  end

  test "tombstones a deleted collection, and keeps one that only has no products" do
    listed = [collection_gid(10), collection_gid(11)]
    config = import_config(export_lines(1, collections: [10]), listed)
    sync_product!(config, 1, collections: [10])
    # In Shopify with nothing in it: the export, which lists collections only
    # under their products, does not mention it either.
    sync_collection!(config, 11)
    sync_collection!(config, 12)
    age_catalog!()

    {:ok, _run} = Sync.start_full(config: config)
    {:ok, _run} = Sync.complete_bulk(@products_operation, config: config)
    {:ok, _run} = Sync.complete_bulk(@inventory_operation, config: config)

    assert live_ids(Collection) == listed
  end

  test "an empty export is refused while the catalog holds products" do
    config = import_config([], [])
    sync_product!(config, 1, collections: [10])
    age_catalog!()

    {:ok, run} = Sync.start_full(config: config)
    ShopifyStub.operations()

    assert {:error, %Error{kind: :refused, message: message}} =
             Sync.complete_bulk(@products_operation, config: config)

    assert message =~ "holds 1"
    assert ShopifyStub.operations() == ["BrandoShopifyBulkOperation"]
    assert %Run{status: :failed, phase: :products} = TestRepo.get(Run, run.id)
    assert live_ids(Product) == [product_gid(1)]
    assert live_ids(Collection) == [collection_gid(10)]
  end

  test "an empty export of an empty store into an empty catalog completes" do
    config = import_config([], [])

    {:ok, _run} = Sync.start_full(config: config)
    {:ok, _run} = Sync.complete_bulk(@products_operation, config: config)

    assert {:ok, %Run{status: :completed}} =
             Sync.complete_bulk(@inventory_operation, config: config)
  end
end
