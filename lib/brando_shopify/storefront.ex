defmodule BrandoShopify.Storefront do
  @moduledoc """
  Buyer-facing catalog queries against the Storefront GraphQL API.

  Background sync uses `product_by_id/2` to persist each configured
  country/language projection, and `published_product_ids/2` to learn which
  products are published to the storefront's sales channel. The handle/ID
  helpers remain public for callers that deliberately need a live Storefront
  request, but catalog/template APIs never invoke them implicitly. Cart and
  checkout operations remain live.
  """

  alias BrandoShopify.GraphQL

  @product_fields """
  fragment StorefrontProduct on Product {
    id
    handle
    title
    description
    descriptionHtml
    availableForSale
    vendor
    productType
    requiresSellingPlan
    updatedAt
    seo {
      title
      description
    }
    featuredImage {
      url
      altText
      width
      height
    }
    options {
      id
      name
      optionValues {
        id
        name
        swatch {
          color
          image {
            previewImage {
              url
            }
          }
        }
      }
    }
    priceRange {
      minVariantPrice {
        amount
        currencyCode
      }
      maxVariantPrice {
        amount
        currencyCode
      }
    }
    variants(first: 250) {
      nodes {
        id
        title
        availableForSale
        quantityAvailable
        requiresShipping
        sku
        selectedOptions {
          name
          value
        }
        price {
          amount
          currencyCode
        }
        compareAtPrice {
          amount
          currencyCode
        }
        image {
          url
          altText
          width
          height
        }
      }
    }
  }
  """

  @by_handle """
  #{@product_fields}

  query StorefrontProductByHandle(
    $handle: String!,
    $country: CountryCode,
    $language: LanguageCode
  ) @inContext(country: $country, language: $language) {
    product(handle: $handle) {
      ...StorefrontProduct
    }
  }
  """

  @by_ids """
  #{@product_fields}

  query StorefrontProductsByIds(
    $ids: [ID!]!,
    $country: CountryCode,
    $language: LanguageCode
  ) @inContext(country: $country, language: $language) {
    nodes(ids: $ids) {
      ... on Product {
        ...StorefrontProduct
      }
    }
  }
  """

  # IDs only. Publication is a yes or no per product, and the full fragment
  # above costs 250 variants for each of up to 250 products.
  @publication_by_ids """
  query StorefrontProductPublication(
    $ids: [ID!]!,
    $country: CountryCode,
    $language: LanguageCode
  ) @inContext(country: $country, language: $language) {
    nodes(ids: $ids) {
      id
    }
  }
  """

  @context_product_fields """
  id
  handle
  title
  description
  descriptionHtml
  availableForSale
  vendor
  productType
  requiresSellingPlan
  updatedAt
  seo {
    title
    description
  }
  featuredImage {
    url
    altText
    width
    height
  }
  options {
    id
    name
    optionValues {
      id
      name
      swatch {
        color
        image {
          previewImage {
            url
          }
        }
      }
    }
  }
  priceRange {
    minVariantPrice {
      amount
      currencyCode
    }
    maxVariantPrice {
      amount
      currencyCode
    }
  }
  """

  @context_variant_fields """
  id
  title
  availableForSale
  quantityAvailable
  requiresShipping
  sku
  selectedOptions {
    name
    value
  }
  price {
    amount
    currencyCode
  }
  compareAtPrice {
    amount
    currencyCode
  }
  image {
    url
    altText
    width
    height
  }
  """

  @selling_plan_group_fields """
  sellingPlanGroups(first: 250) {
    nodes {
      appName
      name
      options {
        name
        values
      }
      sellingPlans(first: 250) {
        nodes {
          id
          name
          description
          recurringDeliveries
          options {
            name
            value
          }
          priceAdjustments {
            orderCount
            adjustmentValue {
              ... on SellingPlanFixedAmountPriceAdjustment {
                adjustmentAmount {
                  amount
                  currencyCode
                }
              }
              ... on SellingPlanFixedPriceAdjustment {
                price {
                  amount
                  currencyCode
                }
              }
              ... on SellingPlanPercentagePriceAdjustment {
                adjustmentPercentage
              }
            }
          }
        }
      }
    }
  }
  """

  @selling_plan_allocation_fields """
  sellingPlanAllocations(first: 250) {
    nodes {
      sellingPlan {
        id
      }
      checkoutChargeAmount {
        amount
        currencyCode
      }
      remainingBalanceChargeAmount {
        amount
        currencyCode
      }
      priceAdjustments {
        compareAtPrice {
          amount
          currencyCode
        }
        perDeliveryPrice {
          amount
          currencyCode
        }
        price {
          amount
          currencyCode
        }
        unitPrice {
          amount
          currencyCode
        }
      }
    }
  }
  """

  @doc "Fetches one current, contextualized product by handle."
  @spec product_by_handle(String.t(), keyword()) ::
          {:ok, map() | nil} | {:error, BrandoShopify.Error.t()}
  def product_by_handle(handle, opts \\ []) when is_binary(handle) do
    variables =
      %{"handle" => handle}
      |> put_context(opts)

    with {:ok, response} <-
           GraphQL.request(:storefront, @by_handle, variables,
             operation_name: "StorefrontProductByHandle",
             store: opts[:store] || :default,
             config: opts[:config],
             http: opts[:http],
             buyer_ip: opts[:buyer_ip],
             req_options: opts[:req_options] || []
           ) do
      {:ok, response.data["product"]}
    end
  end

  @doc "Fetches up to 250 contextualized products by Shopify GID."
  @spec products_by_ids([String.t()], keyword()) ::
          {:ok, [map()]} | {:error, BrandoShopify.Error.t()}
  def products_by_ids(ids, opts \\ [])

  def products_by_ids(ids, opts) when is_list(ids) do
    if length(ids) <= 250,
      do: fetch_products_by_ids(ids, opts),
      else: too_many_ids()
  end

  defp fetch_products_by_ids(ids, opts) do
    variables =
      %{"ids" => ids}
      |> put_context(opts)

    with {:ok, response} <-
           GraphQL.request(:storefront, @by_ids, variables,
             operation_name: "StorefrontProductsByIds",
             store: opts[:store] || :default,
             config: opts[:config],
             http: opts[:http],
             buyer_ip: opts[:buyer_ip],
             req_options: opts[:req_options] || []
           ) do
      {:ok, Enum.reject(response.data["nodes"] || [], &is_nil/1)}
    end
  end

  defp too_many_ids do
    {:error,
     %BrandoShopify.Error{
       kind: :user,
       message: "Shopify accepts at most 250 IDs per request"
     }}
  end

  @doc """
  Reports which of up to 250 product GIDs the Storefront API returns.

  The Storefront API only returns products published to the sales channel its
  token belongs to, so a GID missing from the result is a product that cannot
  be added to a cart. `nodes(ids:)` answers each ID in place, with `null` for
  one it does not return, and only that `null` counts as "not published":

    * a transport, HTTP or GraphQL error is an error, and so is a response that
      carries `errors` next to its data;
    * a response whose `nodes` do not line up with the IDs asked for — a
      different length, or a node that was not asked for — is an
      `:invalid_response` error rather than a guess.

  Pass `:country` and `:language` to ask in a buyer context; the applied
  context is verified as in `product_by_id/2`.
  """
  @spec published_product_ids([String.t()], keyword()) ::
          {:ok, MapSet.t(String.t())} | {:error, BrandoShopify.Error.t()}
  def published_product_ids(ids, opts \\ [])

  def published_product_ids([], _opts), do: {:ok, MapSet.new()}

  def published_product_ids(ids, opts) when is_list(ids) do
    if length(ids) <= 250,
      do: fetch_published_product_ids(Enum.uniq(ids), opts),
      else: too_many_ids()
  end

  defp fetch_published_product_ids(ids, opts) do
    variables =
      %{"ids" => ids}
      |> put_context(opts)

    with {:ok, response} <-
           GraphQL.request(:storefront, @publication_by_ids, variables,
             operation_name: "StorefrontProductPublication",
             store: opts[:store] || :default,
             config: opts[:config],
             http: opts[:http],
             req_options: opts[:req_options] || []
           ),
         :ok <- validate_applied_context(response, opts) do
      published_nodes(response.data["nodes"], ids)
    end
  end

  defp published_nodes(nodes, ids) when is_list(nodes) do
    if length(nodes) == length(ids),
      do: collect_published(nodes, MapSet.new(ids)),
      else: unexpected_publication_nodes()
  end

  defp published_nodes(_nodes, _ids), do: unexpected_publication_nodes()

  defp collect_published(nodes, requested) do
    Enum.reduce_while(nodes, {:ok, MapSet.new()}, fn node, {:ok, published} ->
      case published_node(node, requested) do
        :unpublished -> {:cont, {:ok, published}}
        {:published, id} -> {:cont, {:ok, MapSet.put(published, id)}}
        :unexpected -> {:halt, unexpected_publication_nodes()}
      end
    end)
  end

  defp published_node(nil, _requested), do: :unpublished

  defp published_node(%{"id" => id}, requested) do
    if MapSet.member?(requested, id), do: {:published, id}, else: :unexpected
  end

  defp published_node(_node, _requested), do: :unexpected

  defp unexpected_publication_nodes do
    {:error,
     %BrandoShopify.Error{
       kind: :invalid_response,
       message: "Shopify's answer does not line up with the product IDs asked for"
     }}
  end

  @doc """
  Fetches one product by GID for background contextual projection sync.

  This follows the variant connection. Selling-plan groups and allocations are
  included only when `include_selling_plans: true`; the Storefront token then
  needs Shopify's `unauthenticated_read_selling_plans` scope.
  """
  @spec product_by_id(String.t(), keyword()) ::
          {:ok, map() | nil} | {:error, BrandoShopify.Error.t()}
  def product_by_id(id, opts \\ []) when is_binary(id) do
    document = context_product_document(opts[:include_selling_plans] || false)

    variables =
      %{"id" => id}
      |> put_context(opts)

    with {:ok, response} <-
           GraphQL.request(:storefront, document, variables,
             operation_name: "StorefrontProductContextById",
             store: opts[:store] || :default,
             config: opts[:config],
             http: opts[:http],
             req_options: opts[:req_options] || []
           ),
         :ok <- validate_applied_context(response, opts),
         product when is_map(product) <- response.data["product"],
         {:ok, variants} <- complete_context_variants(product, id, opts) do
      {:ok, put_in(product, ["variants", "nodes"], variants)}
    else
      nil -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  defp complete_context_variants(product, id, opts) do
    connection = product["variants"] || %{}
    nodes = connection["nodes"] || []
    page_info = connection["pageInfo"] || %{}

    if page_info["hasNextPage"] do
      collect_context_variants(id, page_info["endCursor"], nodes, opts)
    else
      {:ok, nodes}
    end
  end

  defp collect_context_variants(id, cursor, acc, opts) do
    document = context_variants_document(opts[:include_selling_plans] || false)

    variables =
      %{"id" => id, "after" => cursor}
      |> put_context(opts)

    with {:ok, response} <-
           GraphQL.request(:storefront, document, variables,
             operation_name: "StorefrontProductContextVariants",
             store: opts[:store] || :default,
             config: opts[:config],
             http: opts[:http],
             req_options: opts[:req_options] || []
           ),
         :ok <- validate_applied_context(response, opts),
         connection when is_map(connection) <- get_in(response.data, ["product", "variants"]) do
      nodes = acc ++ (connection["nodes"] || [])
      page_info = connection["pageInfo"] || %{}

      if page_info["hasNextPage"] do
        collect_context_variants(id, page_info["endCursor"], nodes, opts)
      else
        {:ok, nodes}
      end
    else
      {:error, error} ->
        {:error, error}

      _ ->
        {:error,
         %BrandoShopify.Error{
           kind: :invalid_response,
           message: "Shopify omitted the contextual product variants connection"
         }}
    end
  end

  defp context_product_document(include_selling_plans?) do
    selling_plans = if include_selling_plans?, do: @selling_plan_group_fields, else: ""
    allocations = if include_selling_plans?, do: @selling_plan_allocation_fields, else: ""

    """
    query StorefrontProductContextById(
      $id: ID!,
      $country: CountryCode,
      $language: LanguageCode
    ) @inContext(country: $country, language: $language) {
      product(id: $id) {
        #{@context_product_fields}
        #{selling_plans}
        variants(first: 250) {
          nodes {
            #{@context_variant_fields}
            #{allocations}
          }
          pageInfo {
            hasNextPage
            endCursor
          }
        }
      }
    }
    """
  end

  defp context_variants_document(include_selling_plans?) do
    allocations = if include_selling_plans?, do: @selling_plan_allocation_fields, else: ""

    """
    query StorefrontProductContextVariants(
      $id: ID!,
      $after: String,
      $country: CountryCode,
      $language: LanguageCode
    ) @inContext(country: $country, language: $language) {
      product(id: $id) {
        variants(first: 250, after: $after) {
          nodes {
            #{@context_variant_fields}
            #{allocations}
          }
          pageInfo {
            hasNextPage
            endCursor
          }
        }
      }
    }
    """
  end

  @policy_fields """
  id
  handle
  title
  body
  url
  """

  @policies """
  query StorefrontShopPolicies(
    $country: CountryCode,
    $language: LanguageCode
  ) @inContext(country: $country, language: $language) {
    shop {
      privacyPolicy { #{@policy_fields} }
      refundPolicy { #{@policy_fields} }
      shippingPolicy { #{@policy_fields} }
      subscriptionPolicy { #{@policy_fields} }
      termsOfService { #{@policy_fields} }
    }
  }
  """

  @available_languages """
  query StorefrontAvailableLanguages {
    localization {
      availableLanguages {
        isoCode
        name
        endonymName
      }
      language {
        isoCode
      }
    }
  }
  """

  @doc """
  Fetches the shop's legal policies in one Storefront context.

  Returns a map keyed by the Storefront field name (`"privacyPolicy"` and so
  on). A policy the merchant has not written is `nil` rather than absent.

  The applied context is verified, which matters more here than anywhere else
  in this module: asking for a language the store has not published returns the
  primary language's text with no error at all. A Danish buyer would silently
  receive English terms. `validate_applied_context/2` turns that into a failure.
  """
  @spec shop_policies(keyword()) :: {:ok, map()} | {:error, BrandoShopify.Error.t()}
  def shop_policies(opts \\ []) do
    variables = put_context(%{}, opts)

    with {:ok, response} <-
           GraphQL.request(:storefront, @policies, variables,
             operation_name: "StorefrontShopPolicies",
             store: opts[:store] || :default,
             config: opts[:config],
             http: opts[:http],
             req_options: opts[:req_options] || []
           ),
         :ok <- validate_applied_context(response, opts),
         shop when is_map(shop) <- response.data["shop"] do
      {:ok, shop}
    else
      nil ->
        {:error,
         %BrandoShopify.Error{
           kind: :invalid_response,
           message: "Shopify omitted the shop object"
         }}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Lists the languages published on the store, and which one is primary.

  Used to explain a failed context rather than to decide one: a language that
  is missing here is the reason `shop_policies/1` refused the response.
  """
  @spec available_languages(keyword()) :: {:ok, map()} | {:error, BrandoShopify.Error.t()}
  def available_languages(opts \\ []) do
    with {:ok, response} <-
           GraphQL.request(:storefront, @available_languages, %{},
             operation_name: "StorefrontAvailableLanguages",
             store: opts[:store] || :default,
             config: opts[:config],
             http: opts[:http],
             req_options: opts[:req_options] || []
           ) do
      {:ok, response.data["localization"] || %{}}
    end
  end

  defp put_context(variables, opts) do
    variables
    |> Map.put("country", normalize_code(opts[:country]))
    |> Map.put("language", normalize_code(opts[:language]))
  end

  defp normalize_code(nil), do: nil
  defp normalize_code(code) when is_atom(code), do: code |> Atom.to_string() |> String.upcase()
  defp normalize_code(code) when is_binary(code), do: String.upcase(code)

  defp validate_applied_context(response, opts) do
    expected = %{
      "country" => normalize_code(opts[:country]),
      "language" => normalize_code(opts[:language])
    }

    expected = Map.reject(expected, fn {_key, value} -> is_nil(value) end)
    applied = response.extensions["context"]

    cond do
      expected == %{} ->
        :ok

      not is_map(applied) ->
        context_error(expected, applied)

      Enum.all?(expected, fn {key, value} -> applied[key] == value end) ->
        :ok

      true ->
        context_error(expected, applied)
    end
  end

  defp context_error(expected, applied) do
    {:error,
     %BrandoShopify.Error{
       kind: :invalid_response,
       message: "Shopify did not apply the requested Storefront context",
       details: %{expected: expected, applied: applied}
     }}
  end
end
