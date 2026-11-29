for file <- ~w(database shopify_stub data_case) do
  Code.require_file("support/#{file}.exs", __DIR__)
end

# Tests tagged `:database` need PostgreSQL; see BrandoShopify.TestDatabase.
exclude =
  case BrandoShopify.TestDatabase.start() do
    :ok ->
      []

    {:unavailable, reason} ->
      IO.puts("""

      No test database (#{reason}): tests tagged :database are excluded.
      See dev/testing.md.
      """)

      [:database]
  end

ExUnit.start(exclude: exclude)
