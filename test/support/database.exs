defmodule BrandoShopify.TestRepo do
  @moduledoc false

  use Ecto.Repo, otp_app: :brando_shopify, adapter: Ecto.Adapters.Postgres
end

defmodule BrandoShopify.TestDatabase do
  @moduledoc """
  The PostgreSQL database behind the tests tagged `:database`.

  Most of this suite needs none. What a sync does to rows that are already
  there, though, is only as true as the SQL, so those tests run against a real
  database, migrated with the very migrations `mix brando_shopify.install`
  copies into a host.

  `BRANDO_SHOPIFY_TEST_DATABASE_URL` says where it is. Without it the usual
  local server is tried, and when that is not there the `:database` tests are
  excluded with a notice rather than failed. With it, an unreachable database
  is an error: whoever set it meant those tests to run.
  """

  require Logger

  alias BrandoShopify.TestRepo
  alias Ecto.Adapters.SQL.Sandbox

  @env "BRANDO_SHOPIFY_TEST_DATABASE_URL"
  @default_url "postgres://postgres:postgres@localhost/brando_shopify_test"
  @migrations ~w(
    migration.exs
    policies_migration.exs
    settings_migration.exs
    publication_migration.exs
  )

  @doc "Creates, migrates and connects to the database, or says why it could not."
  def start do
    url = System.get_env(@env)

    case connect(url || @default_url) do
      :ok ->
        :ok

      {:error, reason} when is_nil(url) ->
        {:unavailable, "#{@default_url}: #{inspect(reason)}"}

      {:error, reason} ->
        raise "#{@env} is set, and its database could not be prepared: #{inspect(reason)}"
    end
  end

  defp connect(url) do
    options = [url: url, pool: Sandbox, pool_size: 10, log: false]

    with :ok <- create(options),
         {:ok, _pid} <- TestRepo.start_link(options) do
      migrate()
      Sandbox.mode(TestRepo, :manual)
    end
  end

  defp create(options) do
    # An absent server is an expected answer here, and start/0 reports it; the
    # connection process's crash report on top says nothing more.
    level = Logger.level()
    Logger.configure(level: :none)

    try do
      case Ecto.Adapters.Postgres.storage_up(Ecto.Repo.Supervisor.parse_url(options[:url])) do
        :ok -> :ok
        {:error, :already_up} -> :ok
        {:error, reason} -> {:error, reason}
      end
    after
      Logger.configure(level: level)
    end
  end

  defmodule ObanJobs do
    @moduledoc false
    use Ecto.Migration

    def up, do: Oban.Migration.up()
    def down, do: Oban.Migration.down(version: 1)
  end

  # Already-run versions are skipped, so a changed install migration needs the
  # database dropped before it is seen here.
  defp migrate do
    # The host's own table, for the tests that queue a job.
    Ecto.Migrator.up(TestRepo, 1_000, ObanJobs, log: false)

    @migrations
    |> Enum.with_index(1)
    |> Enum.each(fn {file, version} ->
      path = Application.app_dir(:brando_shopify, "priv/templates/brando_shopify.install/#{file}")
      [{module, _bytecode}] = Code.compile_file(path)
      Ecto.Migrator.up(TestRepo, version, module, log: false)

      # Other tests compile the same file, and would otherwise be redefining it.
      :code.purge(module)
      :code.delete(module)
    end)
  end
end
