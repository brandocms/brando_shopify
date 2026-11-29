defmodule BrandoShopify.Repo.Migrations.AddShopifyStorefrontPublication do
  use Ecto.Migration

  # Whether the Storefront API returns the product, which is whether it is
  # published to the sales channel the storefront token belongs to.
  #
  # Nullable with no default on purpose. NULL means "not checked yet" and is
  # treated as published, so applying this migration hides nothing: a product is
  # hidden only after a check has come back with a definite answer.
  def change do
    alter table(:shopify_products) do
      add(:on_storefront, :boolean)
      add(:storefront_checked_at, :utc_datetime_usec)
    end
  end
end
