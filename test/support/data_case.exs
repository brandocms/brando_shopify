defmodule BrandoShopify.DataCase do
  @moduledoc """
  For tests that need rows: a sandboxed `BrandoShopify.TestRepo`, a store
  configured to use it and `BrandoShopify.ShopifyStub`, and catalog fixtures.

  Tagged `:database`; see `BrandoShopify.TestDatabase` for when those run.

  Use it with `async: false`. Every test writes the same store's products 1, 2
  and so on, each in its own sandbox transaction, so two tests running at once
  wait on each other's unique keys, and when they take them in different orders
  PostgreSQL ends the deadlock by failing one.
  """

  use ExUnit.CaseTemplate

  import Ecto.Query, only: [from: 2]

  alias BrandoShopify.Catalog.Collection
  alias BrandoShopify.Catalog.ContextVariant
  alias BrandoShopify.Catalog.Product
  alias BrandoShopify.Catalog.ProductContext
  alias BrandoShopify.Config
  alias BrandoShopify.ShopifyStub
  alias BrandoShopify.Sync.Persister
  alias BrandoShopify.TestRepo

  using do
    quote do
      import BrandoShopify.DataCase

      alias BrandoShopify.ShopifyStub
      alias BrandoShopify.TestRepo

      @moduletag :database
    end
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(TestRepo)
    %{config: config()}
  end

  @doc "A store that keeps its catalog in the test database and talks to the stub."
  def config(overrides \\ []) do
    {:ok, config} =
      Config.new(
        :default,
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
      )

    config
  end

  def product_gid(number), do: "gid://shopify/Product/#{number}"
  def collection_gid(number), do: "gid://shopify/Collection/#{number}"

  @doc """
  An Admin product node: one variant with an inventory item at one location,
  in the collections numbered in `collections:`.
  """
  def product_node(number, opts \\ []) do
    %{
      "id" => product_gid(number),
      "handle" => "product-#{number}",
      "title" => "Product #{number}",
      "status" => "ACTIVE",
      "variants" => %{
        "nodes" => [
          %{
            "id" => "gid://shopify/ProductVariant/#{number}",
            "title" => "Default",
            "inventoryItem" => %{
              "id" => "gid://shopify/InventoryItem/#{number}",
              "inventoryLevels" => %{
                "nodes" => [
                  %{
                    "id" => "gid://shopify/InventoryLevel/#{number}",
                    "location" => %{"id" => "gid://shopify/Location/1", "name" => "Shop"}
                  }
                ]
              }
            }
          }
        ]
      },
      "collections" => %{
        "nodes" => opts |> Keyword.get(:collections, []) |> Enum.map(&collection_node/1)
      }
    }
  end

  def collection_node(number) do
    %{
      "id" => collection_gid(number),
      "handle" => "collection-#{number}",
      "title" => "Collection #{number}"
    }
  end

  @doc "Syncs a product the way a webhook or an import would, and returns it."
  def sync_product!(config, number, opts \\ []) do
    {:ok, product} = Persister.persist_product(TestRepo, config.name, product_node(number, opts))
    product
  end

  @doc "Syncs a collection with no products in it."
  def sync_collection!(config, number) do
    node = Map.put(collection_node(number), "productIds", [])
    {:ok, collection} = Persister.persist_collection(TestRepo, config.name, node)
    collection
  end

  @doc "Gives a product one Storefront context with one contextual variant."
  def add_context!(config, %Product{} = product) do
    context = %{key: "norway", country: "NO", language: "NB", sync_selling_plans: false}

    node = %{
      "id" => product.shopify_id,
      "handle" => product.handle,
      "title" => product.title,
      "variants" => %{
        "nodes" => [
          %{
            "id" => String.replace(product.shopify_id, "Product", "ProductVariant"),
            "title" => "Default"
          }
        ]
      }
    }

    {:ok, product_context} =
      Persister.persist_product_context(TestRepo, config.name, context, product, node)

    product_context
  end

  @doc "Moves every row synced so far into the past, as rows from an earlier sync are."
  def age_catalog!(seconds \\ 3_600) do
    past = DateTime.add(DateTime.utc_now(), -seconds)

    for schema <- [Product, Collection] do
      TestRepo.update_all(schema, set: [synced_at: past])
    end

    :ok
  end

  @doc "The Shopify IDs of the rows of `schema` that are not tombstoned, sorted."
  def live_ids(schema) do
    from(row in schema, where: is_nil(row.deleted_at), select: row.shopify_id)
    |> TestRepo.all()
    |> Enum.sort()
  end

  @doc "How many rows of `schema` under the product are not tombstoned."
  def live_count(ProductContext, %Product{id: id}),
    do: count(from(c in ProductContext, where: c.product_id == ^id and is_nil(c.deleted_at)))

  def live_count(ContextVariant, %Product{id: id}) do
    count(
      from(v in ContextVariant,
        join: c in ProductContext,
        on: v.product_context_id == c.id,
        where: c.product_id == ^id and is_nil(v.deleted_at)
      )
    )
  end

  defp count(query), do: TestRepo.aggregate(query, :count)
end
