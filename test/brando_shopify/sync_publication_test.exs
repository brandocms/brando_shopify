defmodule BrandoShopify.SyncPublicationTest do
  @moduledoc """
  `Sync.refresh_storefront_publication/1` against a repo that lives in the test
  process: which products are asked about, in what batches, and what is written
  for which answer.

  This suite has no database, so the SQL itself — and `sync_product/2`, which
  writes a whole product — is exercised by the Playwright suite in `e2e/`.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias BrandoShopify.Catalog.Product
  alias BrandoShopify.Config
  alias BrandoShopify.Sync

  # Just enough of a repo for the refresh. It reads the two values the refresh's
  # queries carry, the last ID seen and the GIDs to write, out of the query
  # itself, so it follows the queries the code builds rather than a description
  # of them. The products are the ones the test put in its process dictionary.
  defmodule FakeRepo do
    def all(%Ecto.Query{} = query) do
      [{limit, :integer}] = query.limit.params
      after_id = param(query, {0, :id})

      Process.get(:products)
      |> Enum.filter(&(&1.id > after_id))
      |> Enum.sort_by(& &1.id)
      |> Enum.take(limit)
    end

    def transaction(fun), do: {:ok, fun.()}

    def update_all(%Ecto.Query{} = query, set: set) do
      ids = param(query, {:in, {0, :shopify_id}})
      send(self(), {:written, ids, set[:on_storefront]})

      Process.put(
        :products,
        Enum.map(Process.get(:products), fn product ->
          if product.shopify_id in ids, do: struct(product, set), else: product
        end)
      )

      {length(ids), nil}
    end

    defp param(query, type) do
      query.wheres
      |> Enum.flat_map(& &1.params)
      |> Enum.find_value(fn {value, param_type} -> if param_type == type, do: {:ok, value} end)
      |> elem(1)
    end
  end

  # The Storefront API: answers from `:published`, the GIDs its channel
  # publishes, or with whatever `:storefront_response` says instead.
  defmodule StorefrontHTTP do
    @behaviour BrandoShopify.HTTP

    @impl true
    def request(options) do
      %{"variables" => variables} = Keyword.fetch!(options, :json)
      send(self(), {:asked, variables["ids"], variables["country"]})

      case Process.get(:storefront_response) do
        nil -> {:ok, Req.Response.new(status: 200, body: answer(variables))}
        respond -> respond.(variables)
      end
    end

    defp answer(%{"ids" => ids} = variables) do
      published = Process.get({:published, variables["country"]}, MapSet.new())

      %{
        "data" => %{"nodes" => Enum.map(ids, &if(&1 in published, do: %{"id" => &1}))},
        "extensions" => %{
          "context" => %{"country" => variables["country"], "language" => variables["language"]}
        }
      }
    end
  end

  defp config(extra \\ []) do
    {:ok, config} =
      Config.new(
        :default,
        [
          shop_domain: "demo.myshopify.com",
          storefront_token_type: :private,
          storefront_access_token: "storefront-token",
          repo: FakeRepo,
          http: StorefrontHTTP
        ] ++ extra
      )

    config
  end

  defp gid(number), do: "gid://shopify/Product/#{number}"

  defp seed(flags) do
    products =
      for {{number, flag}, index} <- Enum.with_index(flags, 1) do
        %Product{id: index, store: "default", shopify_id: gid(number), on_storefront: flag}
      end

    Process.put(:products, products)
  end

  defp publish(numbers, country \\ nil) do
    Process.put({:published, country}, MapSet.new(numbers, &gid/1))
  end

  defp flags do
    Map.new(Process.get(:products), &{&1.shopify_id, &1.on_storefront})
  end

  defp requests(acc \\ []) do
    receive do
      {:asked, ids, country} -> requests([{ids, country} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "records a null node as not published and a returned one as published" do
    seed([{1, nil}, {2, nil}, {3, true}])
    publish([1, 3])

    assert Sync.refresh_storefront_publication(config: config()) ==
             {:ok, %{checked: 3, published: 2, unpublished: 1, changed: 2}}

    assert flags() == %{gid(1) => true, gid(2) => false, gid(3) => true}
    assert Enum.all?(Process.get(:products), &match?(%DateTime{}, &1.storefront_checked_at))
  end

  test "asks nothing for a store with no Storefront credential, and writes nothing" do
    seed([{1, nil}, {2, true}, {3, false}])

    assert Sync.refresh_storefront_publication(config: config(storefront_token_type: :none)) ==
             {:ok, %{checked: 0, published: 0, unpublished: 0, changed: 0}}

    assert requests() == []
    assert flags() == %{gid(1) => nil, gid(2) => true, gid(3) => false}
  end

  test "asks in batches, and never for more than Shopify's 250 IDs at once" do
    seed(for number <- 1..5, do: {number, nil})
    publish([1, 2, 3, 4, 5])

    assert {:ok, %{checked: 5, published: 5}} =
             Sync.refresh_storefront_publication(config: config(), batch_size: 2)

    assert requests() == [
             {[gid(1), gid(2)], nil},
             {[gid(3), gid(4)], nil},
             {[gid(5)], nil}
           ]

    seed(for number <- 1..501, do: {number, nil})
    publish(Enum.to_list(1..501))

    assert {:ok, %{checked: 501, published: 501}} =
             Sync.refresh_storefront_publication(config: config(), batch_size: 10_000)

    assert Enum.map(requests(), fn {ids, _country} -> length(ids) end) == [250, 250, 1]
  end

  test "an error writes nothing for that batch or the ones after it" do
    seed([{1, true}, {2, true}, {3, true}, {4, nil}])
    publish([1])

    # The second batch comes back with every node null and an error next to
    # them: a partial response, which says nothing about publication.
    Process.put(:storefront_response, fn %{"ids" => ids} ->
      body =
        if gid(3) in ids do
          %{"data" => %{"nodes" => [nil, nil]}, "errors" => [%{"message" => "Internal error"}]}
        else
          %{"data" => %{"nodes" => [%{"id" => gid(1)}, nil]}}
        end

      {:ok, Req.Response.new(status: 200, body: body)}
    end)

    assert {:error, %BrandoShopify.Error{kind: :graphql}} =
             Sync.refresh_storefront_publication(config: config(), batch_size: 2)

    # The first batch was a real answer and stays written.
    assert flags() == %{gid(1) => true, gid(2) => false, gid(3) => true, gid(4) => nil}
  end

  test "a failed request leaves every flag as it was" do
    seed([{1, true}, {2, false}, {3, nil}])

    Process.put(:storefront_response, fn _variables ->
      {:ok, Req.Response.new(status: 502, body: "Bad Gateway")}
    end)

    assert {:error, %BrandoShopify.Error{kind: :http, status: 502}} =
             Sync.refresh_storefront_publication(config: config())

    assert flags() == %{gid(1) => true, gid(2) => false, gid(3) => nil}
    refute_received {:written, _ids, _published?}
  end

  test "a product missing from the default context is published if a configured one returns it" do
    seed([{1, nil}, {2, nil}, {3, nil}])
    publish([1])
    publish([2], "NO")

    config = config(catalog_contexts: [norway: [country: "NO", language: "NB"]])

    assert Sync.refresh_storefront_publication(config: config) ==
             {:ok, %{checked: 3, published: 2, unpublished: 1, changed: 3}}

    assert flags() == %{gid(1) => true, gid(2) => true, gid(3) => false}

    # The context is asked only about what the default one did not return.
    assert requests() == [{[gid(1), gid(2), gid(3)], nil}, {[gid(2), gid(3)], "NO"}]
  end

  test "a context is not asked when the default one returned everything" do
    seed([{1, nil}, {2, nil}])
    publish([1, 2])

    config = config(catalog_contexts: [norway: [country: "NO", language: "NB"]])

    assert {:ok, %{published: 2}} = Sync.refresh_storefront_publication(config: config)
    assert requests() == [{[gid(1), gid(2)], nil}]
  end

  test "an error from a context leaves the batch unwritten" do
    seed([{1, true}, {2, true}])
    publish([1])

    Process.put(:storefront_response, fn
      %{"country" => "NO"} ->
        {:ok, Req.Response.new(status: 500, body: "")}

      %{"ids" => ids} ->
        nodes = Enum.map(ids, &if(&1 == gid(1), do: %{"id" => &1}))
        {:ok, Req.Response.new(status: 200, body: %{"data" => %{"nodes" => nodes}})}
    end)

    config = config(catalog_contexts: [norway: [country: "NO", language: "NB"]])

    assert {:error, %BrandoShopify.Error{kind: :http}} =
             Sync.refresh_storefront_publication(config: config)

    assert flags() == %{gid(1) => true, gid(2) => true}
  end

  test "a store with no products asks nothing" do
    seed([])

    assert Sync.refresh_storefront_publication(config: config()) ==
             {:ok, %{checked: 0, published: 0, unpublished: 0, changed: 0}}

    assert requests() == []
  end

  test "says so when the Storefront API returns none of the store's products" do
    seed([{1, true}, {2, nil}])
    publish([])

    log =
      capture_log(fn ->
        assert {:ok, %{checked: 2, published: 0, unpublished: 2}} =
                 Sync.refresh_storefront_publication(config: config())
      end)

    assert log =~ "returned none of the 2 products"
    assert flags() == %{gid(1) => false, gid(2) => false}
  end

  describe "recheck_variants/2" do
    test "queues nothing for a store with no repo, and does not raise" do
      {:ok, config} =
        Config.new(:default, shop_domain: "demo.myshopify.com", storefront_token_type: :none)

      assert Sync.recheck_variants(["gid://shopify/ProductVariant/1"], config: config) ==
               {:ok, 0}
    end

    test "queues nothing when Oban is not running under the store's name" do
      config = config(oban_name: __MODULE__.NoSuchOban)

      assert Sync.recheck_variants(["gid://shopify/ProductVariant/1"], config: config) ==
               {:ok, 0}
    end
  end
end
