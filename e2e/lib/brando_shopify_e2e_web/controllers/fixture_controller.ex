defmodule BrandoShopifyE2EWeb.FixtureController do
  @moduledoc false

  use BrandoShopifyE2EWeb, :controller

  alias BrandoShopify.Catalog
  alias BrandoShopify.Catalog.Product
  alias BrandoShopify.Sync
  alias BrandoShopifyE2E.Repo
  alias BrandoShopifyE2E.ShopifyMock

  def reset(conn, _params) do
    with false <- live?(),
         :ok <- ShopifyMock.reset(),
         {:ok, product} <- Sync.sync_product(ShopifyMock.product_id()),
         :ok <- ShopifyMock.clear_requests() do
      json(conn, %{
        product: %{id: product.shopify_id, handle: product.handle, title: product.title}
      })
    else
      true -> conn |> put_status(409) |> json(%{error: "mock reset is disabled in live mode"})
      {:error, error} -> conn |> put_status(502) |> json(%{error: inspect(error)})
    end
  end

  def update_product(conn, params) do
    if live?() do
      conn |> put_status(409) |> json(%{error: "mock mutation is disabled in live mode"})
    else
      {:ok, product} = ShopifyMock.update_product(params)
      json(conn, %{product: %{id: product["id"], title: product["title"]}})
    end
  end

  def state(conn, _params), do: json(conn, ShopifyMock.snapshot())

  def update_storefront(conn, params) do
    if live?() do
      conn |> put_status(409) |> json(%{error: "mock mutation is disabled in live mode"})
    else
      :ok = ShopifyMock.update_storefront(params)
      json(conn, %{ok: true})
    end
  end

  # The product sync a webhook job runs, with its result in the response. A
  # webhook delivery reports only that the job was accepted.
  def sync(conn, _params) do
    case Sync.sync_product(ShopifyMock.product_id()) do
      {:ok, product} -> json(conn, %{product: product_json(product)})
      {:error, error} -> conn |> put_status(502) |> json(%{error: inspect(error)})
    end
  end

  # Local rows only: products the catalogue holds and the mock's Admin API has
  # never heard of, which is all a publication check needs.
  def create_products(conn, %{"count" => count}) when is_integer(count) do
    now = DateTime.utc_now()

    rows =
      for number <- 1..count do
        %{
          store: "default",
          shopify_id: "gid://shopify/Product/#{9000 + number}",
          handle: "extra-product-#{number}",
          title: "Extra product #{number}",
          status: :active,
          synced_at: now,
          inserted_at: now,
          updated_at: now
        }
      end

    {^count, _} = Repo.insert_all(Product, rows)
    json(conn, %{ids: Enum.map(rows, & &1.shopify_id)})
  end

  def refresh_publication(conn, params) do
    case Sync.refresh_storefront_publication(batch_size: params["batch_size"]) do
      {:ok, summary} -> json(conn, %{summary: summary})
      {:error, error} -> conn |> put_status(502) |> json(%{error: inspect(error)})
    end
  end

  def catalog(conn, params) do
    products =
      [include_unpublished: params["include_unpublished"] == "true", limit: 250]
      |> Catalog.list_products()
      |> Enum.sort_by(& &1.shopify_id)

    json(conn, %{products: Enum.map(products, &product_json/1)})
  end

  # Which of the catalogue's single-product reads find the product.
  def catalog_product(conn, %{"id" => id, "handle" => handle} = params) do
    opts = [include_unpublished: params["include_unpublished"] == "true"]

    json(conn, %{
      by_id: not is_nil(Catalog.get_product(id, opts)),
      by_handle: not is_nil(Catalog.get_product_by_handle(handle, opts)),
      in_context: not is_nil(Catalog.get_contextual_product_by_handle(handle, :norway, opts))
    })
  end

  defp product_json(product) do
    %{
      id: product.shopify_id,
      handle: product.handle,
      on_storefront: product.on_storefront,
      checked: not is_nil(product.storefront_checked_at)
    }
  end

  def live_sync(conn, _params) do
    if live?() do
      product_id = System.fetch_env!("SHOPIFY_E2E_PRODUCT_ID")

      case Sync.sync_product(product_id) do
        {:ok, product} ->
          json(conn, %{
            product: %{id: product.shopify_id, handle: product.handle, title: product.title}
          })

        {:error, error} ->
          conn |> put_status(502) |> json(%{error: inspect(error)})
      end
    else
      conn |> put_status(409) |> json(%{error: "live sync is disabled in mock mode"})
    end
  end

  def checkout(conn, _params) do
    conn
    |> put_resp_content_type("text/html")
    |> send_resp(
      200,
      "<!doctype html><html><body><main><h1>Shopify test checkout</h1><p>No payment is attempted.</p></main></body></html>"
    )
  end

  defp live?, do: Application.get_env(:brando_shopify_e2e, :shopify_live, false)
end
