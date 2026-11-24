defmodule BrandoShopify do
  @moduledoc """
  Shopify commerce primitives for Brando CMS.

  `BrandoShopify` deliberately keeps Shopify as the commerce source of truth:

    * the Admin GraphQL API feeds a local, read-only catalog projection;
    * background Storefront GraphQL sync feeds explicit country/language
      projections, while live Storefront operations own carts and checkout;
    * Shopify webhooks drive low-latency sync and reconciliation jobs repair gaps.

  The package ships a server-side cart API and an optional, progressively enhanced
  cart element. The secret portion of a Shopify cart ID never needs to enter browser
  code.
  """

  alias BrandoShopify.Config
  alias BrandoShopify.GraphQL

  @api_version "2026-07"

  # `read_locations` is the one that gets missed: `Location` is reachable with
  # `read_inventory`, but its `name` is not, and a store without it imports
  # products and then fails on the second bulk phase.
  @admin_scopes ~w(read_products read_inventory read_locations)

  @webhook_topics ~w(
    products/create products/update products/delete
    collections/create collections/update collections/delete
    bulk_operations/finish
    inventory_levels/update inventory_levels/connect inventory_levels/disconnect
    inventory_items/update inventory_items/delete
  )

  @doc "The Shopify API version this release targets."
  @spec api_version() :: String.t()
  def api_version, do: @api_version

  @doc """
  The Admin API scopes a full sync needs. All are required; none is optional.

  `mix brando_shopify.gen.app_config` writes these into `shopify.app.toml`.
  """
  @spec admin_scopes() :: [String.t()]
  def admin_scopes, do: @admin_scopes

  @doc """
  The webhook topics `BrandoShopify.Webhook.DefaultHandler` acts on.
  """
  @spec webhook_topics() :: [String.t()]
  def webhook_topics, do: @webhook_topics

  @doc "Loads and validates a named store from application configuration."
  @spec config(atom() | String.t()) :: {:ok, Config.t()} | {:error, term()}
  def config(store \\ :default), do: Config.fetch(store)

  @doc """
  Resolves whether a store is `:off`, in `:preview`, or `:live`.

  The state is resolved on every call rather than cached, because it lives
  wherever the host app put it — often the CMS, where someone flips it to launch
  the store without a deploy.

  An unconfigured store reports `:off`, so a missing configuration cannot open a
  storefront by accident.
  """
  @spec visibility(atom() | String.t()) :: Config.visibility()
  def visibility(store \\ :default) do
    case Config.fetch(store) do
      {:ok, config} -> Config.resolve_visibility(config.visibility)
      {:error, _reason} -> :off
    end
  end

  @doc """
  Whether a store is open to the public.

  This is what templates, navigation and sitemaps want; only
  `BrandoShopify.Plug.Visibility` needs the three states themselves.
  """
  @spec live?(atom() | String.t()) :: boolean()
  def live?(store \\ :default), do: visibility(store) == :live

  @doc "Executes a GraphQL Admin API operation."
  @spec admin_query(String.t(), map(), keyword()) ::
          {:ok, BrandoShopify.GraphQL.Response.t()} | {:error, BrandoShopify.Error.t()}
  def admin_query(document, variables \\ %{}, opts \\ []) do
    GraphQL.request(:admin, document, variables, opts)
  end

  @doc "Executes a GraphQL Storefront API operation."
  @spec storefront_query(String.t(), map(), keyword()) ::
          {:ok, BrandoShopify.GraphQL.Response.t()} | {:error, BrandoShopify.Error.t()}
  def storefront_query(document, variables \\ %{}, opts \\ []) do
    GraphQL.request(:storefront, document, variables, opts)
  end
end
