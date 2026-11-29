defmodule BrandoShopify.CartTest do
  @moduledoc """
  What a buyer is told when Shopify refuses to add a variant: the error
  `BrandoShopify.Cart` returns, and the JSON `BrandoShopify.Plug.Cart` sends.
  """

  # Not async: the plug resolves its store from the application environment.
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias BrandoShopify.Cart
  alias BrandoShopify.Cart.Labels
  alias BrandoShopify.Error

  # Answers every cart mutation with the user errors the test put in its
  # process dictionary.
  defmodule RefusingHTTP do
    @behaviour BrandoShopify.HTTP

    @payload_keys %{
      "BrandoCartCreate" => "cartCreate",
      "BrandoCartLinesAdd" => "cartLinesAdd",
      "BrandoCartLinesUpdate" => "cartLinesUpdate"
    }

    @impl true
    def request(options) do
      %{"operationName" => operation} = Keyword.fetch!(options, :json)

      payload = %{
        "cart" => nil,
        "userErrors" => Process.get(:user_errors),
        "warnings" => []
      }

      body = %{"data" => %{Map.fetch!(@payload_keys, operation) => payload}}
      {:ok, Req.Response.new(status: 200, body: body)}
    end
  end

  @variant "gid://shopify/ProductVariant/2001"
  @other_variant "gid://shopify/ProductVariant/2002"

  setup do
    previous = Application.get_env(:brando_shopify, :stores)

    # No repo: the cart has to work in a host that uses nothing else.
    Application.put_env(:brando_shopify, :stores,
      default: [
        shop_domain: "demo.myshopify.com",
        storefront_token_type: :none,
        http: RefusingHTTP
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

  # Shopify's answer for a variant its channel does not publish, as reported in
  # issue #4: the shop's language, and a GID where the product's name would be.
  defp refused(variant, field) do
    error = %{"code" => "INVALID", "message" => "Varen med ID #{variant} finnes ikke."}
    if field, do: Map.put(error, "field", field), else: error
  end

  defp refuse(errors), do: Process.put(:user_errors, errors)

  describe "create/2 and add_lines/3" do
    test "a refused variant comes back as an error a buyer can be shown" do
      refuse([refused(@variant, ["input", "lines", "0", "merchandiseId"])])

      assert {:error, %Error{kind: :user} = error} = Cart.create([%{merchandise_id: @variant}])

      assert error.message == "This product is not available."
      assert error.details == %{code: :merchandise_unavailable, merchandise_ids: [@variant]}
      refute error.message =~ "gid://"
      # Shopify's own error is kept for whoever is debugging.
      assert [%{"code" => "INVALID", "message" => "Varen med ID " <> _}] = error.errors
    end

    test "the variant is the one on the refused line, not the first one sent" do
      refuse([refused(@other_variant, ["lines", "1", "merchandiseId"])])

      lines = [%{merchandise_id: @variant}, %{merchandise_id: @other_variant, quantity: 2}]

      assert {:error, error} = Cart.add_lines("gid://shopify/Cart/1?key=secret", lines)
      assert error.details == %{code: :merchandise_unavailable, merchandise_ids: [@other_variant]}
    end

    test "without a field path, the variant named in the message is used" do
      refuse([refused(@variant, nil)])

      assert {:error, error} = Cart.create([%{merchandise_id: @variant}])
      assert error.message == "This product is not available."
      assert error.details.merchandise_ids == [@variant]
    end

    test "a field path that stops at the line still finds its variant" do
      refuse([refused(@other_variant, ["lines", "1"])])

      lines = [%{merchandise_id: @variant}, %{merchandise_id: @other_variant}]

      assert {:error, error} = Cart.add_lines("gid://shopify/Cart/1?key=secret", lines)
      assert error.details == %{code: :merchandise_unavailable, merchandise_ids: [@other_variant]}
    end

    test "the message follows the Gettext locale" do
      refuse([refused(@variant, ["input", "lines", "0", "merchandiseId"])])
      Gettext.put_locale(BrandoShopify.Gettext, "nb")

      assert {:error, error} = Cart.create([%{merchandise_id: @variant}])
      assert error.message == "Denne varen er ikke tilgjengelig."
    after
      Gettext.put_locale(BrandoShopify.Gettext, "en")
    end

    test "INVALID on another field keeps Shopify's message" do
      for field <- ["quantity", "sellingPlanId"] do
        refuse([
          %{
            "code" => "INVALID",
            "field" => ["lines", "0", field],
            "message" => "Ugyldig for #{@variant}"
          }
        ])

        assert {:error, %Error{kind: :user, details: nil} = error} =
                 Cart.add_lines("gid://shopify/Cart/1?key=secret", [%{merchandise_id: @variant}])

        assert error.message == "Ugyldig for #{@variant}"
      end
    end

    test "another code on the merchandise keeps Shopify's message" do
      refuse([
        %{
          "code" => "INVALID_MERCHANDISE_LINE",
          "field" => ["lines", "0", "merchandiseId"],
          "message" => "Kan ikke kjøpes"
        }
      ])

      assert {:error, %Error{message: "Kan ikke kjøpes", details: nil}} =
               Cart.create([%{merchandise_id: @variant}])
    end
  end

  test "a mutation that takes no merchandise is left alone" do
    refuse([refused(@variant, ["lines", "0", "merchandiseId"])])

    assert {:error, %Error{kind: :user, details: nil} = error} =
             Cart.update_lines("gid://shopify/Cart/1?key=secret", [
               %{id: "gid://shopify/CartLine/1", quantity: 2}
             ])

    assert error.message =~ "finnes ikke"
  end

  test "the label is part of the set the element is given" do
    assert Labels.all()["addUnavailable"] == "This product is not available."
    assert Labels.add_unavailable() == "This product is not available."
  end

  describe "Plug.Cart" do
    defp add(opts, headers \\ []) do
      conn =
        :post
        |> conn("/lines", %{"lines" => [%{"merchandiseId" => @variant, "quantity" => 1}]})
        |> init_test_session(%{})
        |> Map.put(:secret_key_base, String.duplicate("k", 64))

      conn =
        Enum.reduce(headers, conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)

      BrandoShopify.Plug.Cart.call(conn, BrandoShopify.Plug.Cart.init(opts))
    end

    test "answers a refused variant with a code and a message for the buyer" do
      refuse([refused(@variant, ["input", "lines", "0", "merchandiseId"])])

      conn = add([])

      assert conn.status == 422

      assert %{
               "error" => %{
                 "kind" => "user",
                 "code" => "merchandise_unavailable",
                 "message" => "This product is not available.",
                 "errors" => [%{"code" => "INVALID"}]
               }
             } = Jason.decode!(conn.resp_body)

      # The store has no repo, so there was nothing to queue a recheck on; that
      # must not have cost the buyer their answer.
      refute get_session(conn, "brando_shopify_cart_id")
    end

    test "the host's own wording for it wins" do
      refuse([refused(@variant, ["input", "lines", "0", "merchandiseId"])])

      conn = add(labels: %{"addUnavailable" => "Utsolgt hos oss"})

      assert %{"error" => %{"message" => "Utsolgt hos oss"}} = Jason.decode!(conn.resp_body)
    end

    test "the server-rendered drawer carries the message too" do
      refuse([refused(@variant, ["input", "lines", "0", "merchandiseId"])])

      conn = add([], [{"x-brando-cart-html", "1"}])

      assert %{"html" => html} = Jason.decode!(conn.resp_body)
      assert html =~ ~s(role="alert")
      assert html =~ "This product is not available."
      refute html =~ "gid://"
    end

    test "any other user error has no code and keeps Shopify's message" do
      refuse([
        %{"code" => "INVALID", "field" => ["lines", "0", "quantity"], "message" => "For mange"}
      ])

      conn = add([])

      assert conn.status == 422

      assert %{"error" => %{"kind" => "user", "code" => nil, "message" => "For mange"}} =
               Jason.decode!(conn.resp_body)
    end
  end
end
