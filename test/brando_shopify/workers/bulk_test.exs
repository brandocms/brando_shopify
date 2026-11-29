defmodule BrandoShopify.Workers.BulkTest do
  # Not async: the worker finds its store in the application environment.
  use BrandoShopify.DataCase, async: false

  alias BrandoShopify.Catalog.Product
  alias BrandoShopify.Error
  alias BrandoShopify.Sync
  alias BrandoShopify.Workers.Bulk

  @operation "gid://shopify/BulkOperation/1"

  setup do
    stores = Application.get_env(:brando_shopify, :stores)

    Application.put_env(:brando_shopify, :stores,
      default: [
        shop_domain: "demo.myshopify.com",
        admin_access_token: "admin-token",
        storefront_token_type: :none,
        repo: TestRepo,
        http: ShopifyStub
      ]
    )

    on_exit(fn ->
      if stores,
        do: Application.put_env(:brando_shopify, :stores, stores),
        else: Application.delete_env(:brando_shopify, :stores)
    end)
  end

  test "a refused import is discarded, not asked again eleven times", %{config: config} do
    sync_product!(config, 1)
    age_catalog!()

    ShopifyStub.serve(fn
      "BrandoShopifyBulkProducts", _variables ->
        %{
          "data" => %{
            "bulkOperationRunQuery" => %{
              "bulkOperation" => %{"id" => @operation},
              "userErrors" => []
            }
          }
        }

      "BrandoShopifyBulkOperation", _variables ->
        %{
          "data" => %{
            "bulkOperation" => %{"id" => @operation, "status" => "COMPLETED", "url" => nil}
          }
        }
    end)

    {:ok, _run} = Sync.start_full(config: config)
    job = %Oban.Job{args: %{"operation_id" => @operation, "store" => "default"}}

    assert {:discard, %Error{kind: :refused}} = Bulk.perform(job)
    assert live_ids(Product) == [product_gid(1)]
  end
end
