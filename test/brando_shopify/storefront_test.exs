defmodule BrandoShopify.StorefrontTest do
  use ExUnit.Case, async: true

  alias BrandoShopify.Config
  alias BrandoShopify.Storefront

  defmodule ContextMismatchHTTP do
    @behaviour BrandoShopify.HTTP

    @impl true
    def request(_options) do
      body = %{
        "data" => %{
          "product" => %{
            "id" => "gid://shopify/Product/1",
            "variants" => %{
              "nodes" => [],
              "pageInfo" => %{"hasNextPage" => false, "endCursor" => nil}
            }
          }
        },
        "extensions" => %{"context" => %{"country" => "US", "language" => "EN"}}
      }

      {:ok, Req.Response.new(status: 200, body: body)}
    end
  end

  test "context sync rejects a response applied to a different country or language" do
    assert {:ok, config} =
             Config.new(:default,
               shop_domain: "demo.myshopify.com",
               storefront_token_type: :none,
               http: ContextMismatchHTTP
             )

    assert {:error, error} =
             Storefront.product_by_id("gid://shopify/Product/1",
               config: config,
               country: "NO",
               language: "NB"
             )

    assert error.kind == :invalid_response
    assert error.details.expected == %{"country" => "NO", "language" => "NB"}
    assert error.details.applied == %{"country" => "US", "language" => "EN"}
  end

  describe "published_product_ids/2" do
    # Answers from the function the test put in its own process dictionary, and
    # tells the test what was asked.
    defmodule PublicationHTTP do
      @behaviour BrandoShopify.HTTP

      @impl true
      def request(options) do
        request = Keyword.fetch!(options, :json)
        send(self(), {:storefront_request, request})
        Process.get(:storefront_response).(request)
      end
    end

    @first "gid://shopify/Product/1"
    @second "gid://shopify/Product/2"
    @third "gid://shopify/Product/3"

    defp config do
      {:ok, config} =
        Config.new(:default,
          shop_domain: "demo.myshopify.com",
          storefront_token_type: :none,
          http: PublicationHTTP
        )

      config
    end

    defp respond(body, status \\ 200) do
      Process.put(:storefront_response, fn _request ->
        {:ok, Req.Response.new(status: status, body: body)}
      end)
    end

    defp nodes(nodes, extra \\ %{}), do: Map.merge(%{"data" => %{"nodes" => nodes}}, extra)

    test "a node answered with null is not published, and the others are" do
      respond(nodes([%{"id" => @first}, nil, %{"id" => @third}]))

      assert {:ok, published} =
               Storefront.published_product_ids([@first, @second, @third], config: config())

      assert published == MapSet.new([@first, @third])
    end

    test "asks for IDs only, not for the products" do
      respond(nodes([%{"id" => @first}]))

      assert {:ok, _published} = Storefront.published_product_ids([@first], config: config())

      assert_received {:storefront_request, request}
      assert request["operationName"] == "StorefrontProductPublication"
      assert request["variables"]["ids"] == [@first]
      refute request["query"] =~ "variants"
      refute request["query"] =~ "StorefrontProduct on Product"
    end

    test "errors next to the data are an error, even when every node is null" do
      # A partial response: the nulls here mean "could not say", not "no".
      respond(nodes([nil, nil], %{"errors" => [%{"message" => "Internal error"}]}))

      assert {:error, %BrandoShopify.Error{kind: :graphql}} =
               Storefront.published_product_ids([@first, @second], config: config())
    end

    test "an HTTP failure is an error" do
      respond(%{"errors" => "Throttled"}, 430)

      assert {:error, %BrandoShopify.Error{kind: :http, status: 430}} =
               Storefront.published_product_ids([@first], config: config())
    end

    test "a transport failure is an error" do
      Process.put(:storefront_response, fn _request ->
        {:error, %Req.TransportError{reason: :timeout}}
      end)

      assert {:error, %BrandoShopify.Error{kind: :transport}} =
               Storefront.published_product_ids([@first], config: config())
    end

    test "fewer nodes than IDs is refused rather than read as missing products" do
      respond(nodes([%{"id" => @first}]))

      assert {:error, %BrandoShopify.Error{kind: :invalid_response}} =
               Storefront.published_product_ids([@first, @second], config: config())
    end

    test "no nodes at all is refused" do
      respond(%{"data" => %{}})

      assert {:error, %BrandoShopify.Error{kind: :invalid_response}} =
               Storefront.published_product_ids([@first], config: config())
    end

    test "a node that was not asked for is refused" do
      respond(nodes([%{"id" => @third}, nil]))

      assert {:error, %BrandoShopify.Error{kind: :invalid_response}} =
               Storefront.published_product_ids([@first, @second], config: config())
    end

    test "nothing to ask about makes no request" do
      Process.put(:storefront_response, fn _request -> flunk("made a request") end)

      assert Storefront.published_product_ids([], config: config()) == {:ok, MapSet.new()}
    end

    test "more than Shopify's 250 IDs is refused without a request" do
      Process.put(:storefront_response, fn _request -> flunk("made a request") end)
      ids = Enum.map(1..251, &"gid://shopify/Product/#{&1}")

      assert {:error, %BrandoShopify.Error{kind: :user}} =
               Storefront.published_product_ids(ids, config: config())
    end

    test "asks in a buyer context, and refuses an answer from a different one" do
      context = %{"extensions" => %{"context" => %{"country" => "NO", "language" => "NB"}}}
      respond(nodes([%{"id" => @first}], context))

      assert {:ok, published} =
               Storefront.published_product_ids([@first],
                 config: config(),
                 country: "NO",
                 language: "NB"
               )

      assert MapSet.member?(published, @first)
      assert_received {:storefront_request, %{"variables" => variables}}
      assert %{"country" => "NO", "language" => "NB"} = variables

      # Null in the wrong market is not null in the one asked about.
      assert {:error, %BrandoShopify.Error{kind: :invalid_response}} =
               Storefront.published_product_ids([@first],
                 config: config(),
                 country: "SE",
                 language: "SV"
               )
    end
  end
end
