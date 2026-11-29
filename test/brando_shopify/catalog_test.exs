defmodule BrandoShopify.CatalogTest do
  # Not async: the reads resolve their store from the application environment.
  use ExUnit.Case, async: false

  alias BrandoShopify.Catalog
  alias BrandoShopify.Catalog.Product

  # Sends each query to the test instead of running it. This suite has no
  # database; what the filter does to real rows, NULLs included, is asserted
  # against Postgres by the Playwright suite in `e2e/`.
  defmodule QueryRepo do
    def all(query), do: reply(query, [])
    def one(query), do: reply(query, nil)

    defp reply(query, result) do
      send(self(), {:query, inspect(query)})
      result
    end
  end

  @unpublished_hidden "is_nil(p0.on_storefront) or p0.on_storefront == true"
  @context_unpublished_hidden "is_nil(p1.on_storefront) or p1.on_storefront == true"

  setup do
    previous = Application.get_env(:brando_shopify, :stores)

    Application.put_env(:brando_shopify, :stores,
      default: [
        shop_domain: "demo.myshopify.com",
        storefront_token_type: :none,
        repo: QueryRepo
      ]
    )

    on_exit(fn ->
      if previous do
        Application.put_env(:brando_shopify, :stores, previous)
      else
        Application.delete_env(:brando_shopify, :stores)
      end
    end)

    :ok
  end

  defp query do
    assert_received {:query, query}
    query
  end

  test "freshness is explicit and deterministic" do
    now = ~U[2026-08-01 10:00:00Z]

    assert Catalog.fresh?(%{synced_at: ~U[2026-08-01 09:55:00Z]},
             now: now,
             max_age: 300
           )

    assert Catalog.stale?(%{synced_at: ~U[2026-08-01 09:54:59Z]},
             now: now,
             max_age: 300
           )

    assert Catalog.stale?(%{synced_at: nil}, now: now)
  end

  describe "products missing from the storefront's sales channel" do
    test "are hidden from every product read by default" do
      Catalog.list_products()
      assert query() =~ @unpublished_hidden

      Catalog.get_product("gid://shopify/Product/1")
      assert query() =~ @unpublished_hidden

      Catalog.get_product_by_handle("field-boot")
      assert query() =~ @unpublished_hidden

      assert_raise Ecto.NoResultsError, fn -> Catalog.get_product_by_handle!("field-boot") end
      assert query() =~ @unpublished_hidden

      Catalog.get_contextual_product_by_handle("field-boot", :norway)
      assert query() =~ @context_unpublished_hidden
    end

    test "are included with include_unpublished: true" do
      Catalog.list_products(include_unpublished: true)
      refute query() =~ "on_storefront"

      Catalog.get_product("gid://shopify/Product/1", include_unpublished: true)
      refute query() =~ "on_storefront"

      Catalog.get_product_by_handle("field-boot", include_unpublished: true)
      refute query() =~ "on_storefront"

      Catalog.get_contextual_product_by_handle("field-boot", :norway, include_unpublished: true)
      refute query() =~ "on_storefront"
    end

    test "including them does not include deleted products, or the other way round" do
      Catalog.list_products(include_unpublished: true)
      assert query() =~ "is_nil(p0.deleted_at)"

      Catalog.list_products(include_deleted: true)
      listed = query()
      refute listed =~ "deleted_at"
      assert listed =~ @unpublished_hidden
    end

    test "hide_unpublished/1 keeps a product that has not been checked" do
      # `on_storefront != false` would not: it is NULL for an unchecked product.
      assert inspect(Catalog.hide_unpublished()) =~ @unpublished_hidden
      refute inspect(Catalog.hide_unpublished()) =~ "!="
    end

    test "hide_unpublished/1 narrows a query that already has conditions and joins" do
      import Ecto.Query

      narrowed =
        from(p in Product,
          join: v in assoc(p, :variants),
          where: p.store == "default" and is_nil(p.deleted_at),
          order_by: p.title
        )
        |> Catalog.hide_unpublished()
        |> inspect()

      assert narrowed =~ "is_nil(p0.deleted_at)"
      assert narrowed =~ @unpublished_hidden
      assert narrowed =~ "order_by: [asc: p0.title]"
    end
  end
end
