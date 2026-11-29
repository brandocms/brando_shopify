defmodule BrandoShopifyE2E.Repo.Migrations.AddStorefrontPublication do
  use Ecto.Migration

  def change do
    alter table(:shopify_products) do
      add(:on_storefront, :boolean)
      add(:storefront_checked_at, :utc_datetime_usec)
    end
  end
end
