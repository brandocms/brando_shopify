defmodule BrandoShopify.MigrationTest do
  use ExUnit.Case, async: true

  test "installer migration is valid Elixir and declares every projection table" do
    path =
      Application.app_dir(
        :brando_shopify,
        "priv/templates/brando_shopify.install/migration.exs"
      )

    source = File.read!(path)

    assert [{BrandoShopify.Repo.Migrations.CreateShopifyCatalog, _bytecode}] =
             Code.compile_string(source, path)

    for table <- [
          "shopify_products",
          "shopify_product_variants",
          "shopify_product_contexts",
          "shopify_product_context_variants",
          "shopify_inventory_items",
          "shopify_inventory_levels",
          "shopify_collections",
          "shopify_collection_products",
          "shopify_sync_runs",
          "shopify_webhook_receipts"
        ] do
      assert source =~ "table(:#{table}"
    end
  end

  test "the publication migration adds a nullable flag, so applying it hides nothing" do
    path =
      Application.app_dir(
        :brando_shopify,
        "priv/templates/brando_shopify.install/publication_migration.exs"
      )

    source = File.read!(path)

    assert [{BrandoShopify.Repo.Migrations.AddShopifyStorefrontPublication, _bytecode}] =
             Code.compile_string(source, path)

    assert source =~ "alter table(:shopify_products)"
    # No default and no `null: false`: a product nobody has checked reads as
    # NULL, which the catalogue shows.
    assert source =~ ~r/add\(:on_storefront, :boolean\)\n/
    assert source =~ "add(:storefront_checked_at, :utc_datetime_usec)"
  end

  describe "mix brando_shopify.install" do
    import ExUnit.CaptureIO

    @tmp Path.join(System.tmp_dir!(), "brando_shopify_install_test")

    setup do
      File.rm_rf!(@tmp)
      File.mkdir_p!(@tmp)
      on_exit(fn -> File.rm_rf!(@tmp) end)
      :ok
    end

    defp install do
      capture_io(fn -> Mix.Tasks.BrandoShopify.Install.run(["--migrations-path", @tmp]) end)
    end

    defp installed, do: @tmp |> File.ls!() |> Enum.sort()

    test "an install from before the publication migration gains only that one" do
      # What a host has after installing the previous release.
      for name <- ~w(create_shopify_catalog create_shopify_policies create_shopify_settings) do
        File.write!(Path.join(@tmp, "20260801000000_#{name}.exs"), "# already run")
      end

      output = install()

      assert [_catalog, _policies, _settings, publication] = installed()
      assert publication =~ ~r/^\d{14}_add_shopify_storefront_publication\.exs$/
      assert output =~ "already installed"

      assert File.read!(Path.join(@tmp, "20260801000000_create_shopify_catalog.exs")) ==
               "# already run"
    end

    test "a fresh install orders the publication migration after the table it alters" do
      install()

      names = Enum.map(installed(), &String.replace(&1, ~r/^\d{14}_/, ""))

      assert Enum.find_index(names, &(&1 == "create_shopify_catalog.exs")) <
               Enum.find_index(names, &(&1 == "add_shopify_storefront_publication.exs"))

      assert install() =~ "already installed"
      assert length(installed()) == 4
    end
  end
end
