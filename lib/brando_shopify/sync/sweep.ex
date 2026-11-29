defmodule BrandoShopify.Sync.Sweep do
  @moduledoc """
  Finds what was deleted in Shopify without the delete webhook reaching us.

  A deleted product is in no list of changed products, so reconciliation never
  sees it go; only `products/delete` says so, and a webhook can be lost, or
  point at another machine. The sweep lists the ID of every product and every
  collection in the store and tombstones the local rows whose ID is not there.

  A wrong sweep empties a shop, so it would rather do nothing:

    * Both listings are read to the end before a row is touched. A page that
      fails, or is cut short, ends the sweep with nothing tombstoned
      (`BrandoShopify.Admin.all_product_ids/1`).
    * A row synced after the sweep began is spared. A product created while the
      listing was being read may be missing from it, and the `products/create`
      webhook that put it in the catalog is the better witness.
    * A listing with no products at all, while the catalog has some, is refused
      unless `:allow_empty` is given. Nothing distinguishes a store that was
      emptied from credentials that now point at the wrong one, and the second
      is the likelier. Refusing costs a stale catalog that a person can clear;
      believing it costs the catalog. The collections are left alone as well.
      An empty collection listing is believed when products were listed, since
      the same request to the same store answered for both.

  A row is tombstoned exactly as `BrandoShopify.Sync.delete_product/2` and
  `BrandoShopify.Sync.delete_collection/2` do it for a delete webhook, so
  variants, contexts, inventory and collection membership go with it.
  """

  alias BrandoShopify.Admin
  alias BrandoShopify.Catalog.Collection
  alias BrandoShopify.Catalog.Product
  alias BrandoShopify.Config
  alias BrandoShopify.Error
  alias BrandoShopify.Sync.Persister

  @type counts :: %{products: non_neg_integer(), collections: non_neg_integer()}

  @doc """
  Sweeps the store's products and collections.

  Returns how many of each were tombstoned. `allow_empty: true` lets a listing
  with no products empty the catalog.
  """
  @spec run(Config.t(), keyword()) :: {:ok, counts()} | {:error, Error.t() | term()}
  def run(%Config{} = config, opts \\ []) do
    repo = Config.repo!(config)
    started_at = DateTime.utc_now()

    with {:ok, product_ids} <- Admin.all_product_ids(config: config),
         {:ok, collection_ids} <- Admin.all_collection_ids(config: config),
         products = Persister.unlisted(repo, config.name, Product, product_ids, started_at),
         :ok <- refuse_emptying(config, product_ids, products, opts) do
      collections =
        Persister.unlisted(repo, config.name, Collection, collection_ids, started_at)

      unlisted = %{products: products, collections: collections}
      Persister.tombstone_unlisted(repo, config.name, unlisted, started_at)
    end
  end

  @doc """
  Sweeps the collections only.

  A full import finishes with this. Its product export says which products are
  gone, but lists a collection only under the products in it, so an empty
  collection looks exactly like a deleted one there.
  """
  @spec collections(Config.t()) :: {:ok, counts()} | {:error, Error.t() | term()}
  def collections(%Config{} = config) do
    repo = Config.repo!(config)
    started_at = DateTime.utc_now()

    with {:ok, collection_ids} <- Admin.all_collection_ids(config: config) do
      collections =
        Persister.unlisted(repo, config.name, Collection, collection_ids, started_at)

      unlisted = %{products: [], collections: collections}
      Persister.tombstone_unlisted(repo, config.name, unlisted, started_at)
    end
  end

  defp refuse_emptying(config, [], [_ | _] = unlisted, opts) do
    if opts[:allow_empty] == true do
      :ok
    else
      {:error,
       %Error{
         kind: :refused,
         message:
           "Shopify listed no products for #{config.shop_domain}, and the catalog holds " <>
             "#{length(unlisted)}. Nothing was tombstoned. If the store really is empty, run " <>
             "BrandoShopify.Sync.sweep_deleted(store: #{inspect(config.name)}, allow_empty: true)."
       }}
    end
  end

  defp refuse_emptying(_config, _product_ids, _unlisted, _opts), do: :ok
end
