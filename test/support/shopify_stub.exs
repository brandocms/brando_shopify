defmodule BrandoShopify.ShopifyStub do
  @moduledoc """
  Shopify, as far as `BrandoShopify.HTTP` can tell.

  A test gives `serve/1` a function of the GraphQL operation name and its
  variables. It answers with a response body, a whole `Req.Response`, or an
  `{:error, exception}`. Because it runs in the test's own process, it can also
  do what a webhook would have done between two pages of a listing.

  Every request is sent to the test as `{:shopify, operation, variables}`.
  """

  @behaviour BrandoShopify.HTTP

  def serve(handler) when is_function(handler, 2) do
    Process.put(__MODULE__, handler)
    :ok
  end

  @impl BrandoShopify.HTTP
  def request(options) do
    %{"operationName" => operation, "variables" => variables} = Keyword.fetch!(options, :json)
    send(self(), {:shopify, operation, variables})

    case Process.get(__MODULE__).(operation, variables) do
      {:error, _exception} = error -> error
      %Req.Response{} = response -> {:ok, response}
      %{} = body -> {:ok, Req.Response.new(status: 200, body: body)}
    end
  end

  @doc "The body of one page of an ID listing."
  def id_page(root, ids, next_cursor \\ nil) do
    %{
      "data" => %{
        root => %{
          "nodes" => Enum.map(ids, &%{"id" => &1}),
          "pageInfo" => %{"hasNextPage" => is_binary(next_cursor), "endCursor" => next_cursor}
        }
      }
    }
  end

  @doc """
  The body of a Storefront publication lookup: a node for each ID asked about
  that is in `published`, and null for the rest. By default the storefront's
  sales channel publishes everything.
  """
  def publication(%{"ids" => ids}, published \\ :all) do
    nodes =
      Enum.map(ids, fn id ->
        if published == :all or id in published, do: %{"id" => id}
      end)

    %{"data" => %{"nodes" => nodes}}
  end

  @doc """
  Serves the two ID listings, each on one page, a sales channel that publishes
  every product, and nothing else. `extra` is asked first and may answer for an
  operation or return nil to pass.
  """
  def serve_listings(product_ids, collection_ids, extra \\ fn _operation, _variables -> nil end) do
    serve(fn operation, variables ->
      extra.(operation, variables) || listing(operation, variables, product_ids, collection_ids)
    end)
  end

  defp listing("BrandoShopifyProductIds", _variables, product_ids, _collection_ids),
    do: id_page("products", product_ids)

  defp listing("BrandoShopifyCollectionIds", _variables, _product_ids, collection_ids),
    do: id_page("collections", collection_ids)

  defp listing("StorefrontProductPublication", variables, _product_ids, _collection_ids),
    do: publication(variables)

  @doc "The request operations the test has made so far, oldest first."
  def operations(acc \\ []) do
    receive do
      {:shopify, operation, _variables} -> operations([operation | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
