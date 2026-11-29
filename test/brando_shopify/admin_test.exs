defmodule BrandoShopify.AdminTest do
  use ExUnit.Case, async: true

  alias BrandoShopify.Admin
  alias BrandoShopify.Config
  alias BrandoShopify.Error
  alias BrandoShopify.ShopifyStub

  setup do
    {:ok, config} =
      Config.new(:default,
        shop_domain: "demo.myshopify.com",
        admin_access_token: "admin-token",
        storefront_token_type: :none,
        http: ShopifyStub
      )

    %{config: config}
  end

  describe "all_product_ids/1" do
    test "follows the cursor to the last page", %{config: config} do
      ShopifyStub.serve(fn
        "BrandoShopifyProductIds", %{"after" => nil} ->
          ShopifyStub.id_page("products", ["gid://shopify/Product/1"], "a")

        "BrandoShopifyProductIds", %{"after" => "a"} ->
          ShopifyStub.id_page("products", ["gid://shopify/Product/2"], "b")

        "BrandoShopifyProductIds", %{"after" => "b"} ->
          ShopifyStub.id_page("products", ["gid://shopify/Product/3"])
      end)

      assert Admin.all_product_ids(config: config) ==
               {:ok, Enum.map(1..3, &"gid://shopify/Product/#{&1}")}
    end

    test "a store with no products is an empty list, not an error", %{config: config} do
      ShopifyStub.serve(fn _operation, _variables -> ShopifyStub.id_page("products", []) end)

      assert Admin.all_product_ids(config: config) == {:ok, []}
    end

    test "an error on a later page discards the pages before it", %{config: config} do
      ShopifyStub.serve(fn
        _operation, %{"after" => nil} ->
          ShopifyStub.id_page("products", ["gid://shopify/Product/1"], "a")

        _operation, %{"after" => "a"} ->
          {:error, %Req.TransportError{reason: :closed}}
      end)

      assert {:error, %Error{kind: :transport}} = Admin.all_product_ids(config: config)
    end

    # Each of these is a page the other paginators in Admin would read as the
    # last one. Here every one of them must be an error.
    for {name, body} <- [
          {"no products connection", %{"data" => %{}}},
          {"a null products connection", %{"data" => %{"products" => nil}}},
          {"no pageInfo", %{"data" => %{"products" => %{"nodes" => []}}}},
          {"a pageInfo that does not say whether more follows",
           %{"data" => %{"products" => %{"nodes" => [], "pageInfo" => %{}}}}},
          {"no nodes", %{"data" => %{"products" => %{"pageInfo" => %{"hasNextPage" => false}}}}},
          {"a node that is null",
           %{
             "data" => %{
               "products" => %{"nodes" => [nil], "pageInfo" => %{"hasNextPage" => false}}
             }
           }},
          {"a node without an ID",
           %{
             "data" => %{
               "products" => %{"nodes" => [%{}], "pageInfo" => %{"hasNextPage" => false}}
             }
           }},
          {"more pages and no cursor",
           %{
             "data" => %{
               "products" => %{
                 "nodes" => [%{"id" => "gid://shopify/Product/1"}],
                 "pageInfo" => %{"hasNextPage" => true, "endCursor" => nil}
               }
             }
           }}
        ] do
      test "a page with #{name} is an error", %{config: config} do
        body = unquote(Macro.escape(body))
        ShopifyStub.serve(fn _operation, _variables -> body end)

        assert {:error, %Error{kind: :invalid_response}} = Admin.all_product_ids(config: config)
      end
    end

    test "a cursor that leads back to the same page is an error, not a loop",
         %{config: config} do
      ShopifyStub.serve(fn _operation, _variables ->
        ShopifyStub.id_page("products", ["gid://shopify/Product/1"], "a")
      end)

      assert {:error, %Error{kind: :invalid_response}} = Admin.all_product_ids(config: config)
      assert ShopifyStub.operations() == List.duplicate("BrandoShopifyProductIds", 2)
    end

    test "waits for the cost bucket to hold the next page", %{config: config} do
      # 40 points short at 1000 points a second: 40 ms.
      cost = %{
        "requestedQueryCost" => 252,
        "throttleStatus" => %{"currentlyAvailable" => 212, "restoreRate" => 1_000}
      }

      ShopifyStub.serve(fn
        _operation, %{"after" => nil} ->
          "products"
          |> ShopifyStub.id_page(["gid://shopify/Product/1"], "a")
          |> Map.put("extensions", %{"cost" => cost})

        _operation, %{"after" => "a"} ->
          ShopifyStub.id_page("products", ["gid://shopify/Product/2"])
      end)

      {microseconds, result} = :timer.tc(fn -> Admin.all_product_ids(config: config) end)

      assert {:ok, [_, _]} = result
      assert microseconds >= 40_000
    end
  end

  describe "all_collection_ids/1" do
    test "lists collections on the same terms", %{config: config} do
      ShopifyStub.serve(fn
        "BrandoShopifyCollectionIds", %{"after" => nil} ->
          ShopifyStub.id_page("collections", ["gid://shopify/Collection/1"], "a")

        "BrandoShopifyCollectionIds", %{"after" => "a"} ->
          ShopifyStub.id_page("collections", ["gid://shopify/Collection/2"])
      end)

      assert Admin.all_collection_ids(config: config) ==
               {:ok, ["gid://shopify/Collection/1", "gid://shopify/Collection/2"]}

      ShopifyStub.serve(fn _operation, _variables -> %{"data" => %{"collections" => nil}} end)

      assert {:error, %Error{kind: :invalid_response}} =
               Admin.all_collection_ids(config: config)
    end
  end
end
