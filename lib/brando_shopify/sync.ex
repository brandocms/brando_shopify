defmodule BrandoShopify.Sync do
  @moduledoc """
  Catalog synchronization entry points.

  Product webhooks call `sync_product/2`; scheduled reconciliation calls
  `reconcile/2` and, about once a day, `slow_pass/1`; initial and large resyncs
  use Shopify bulk operations.

  ## Storefront publication

  The Admin API reports a product as `ACTIVE` whether or not it is published to
  the sales channel the storefront token belongs to, and a product missing from
  that channel cannot be added to a cart. The Storefront API returns only what
  its channel publishes, so sync asks it and records the answer in
  `Product.on_storefront`:

    * `sync_product/2` records it for the one product;
    * a full import records it for the whole store before the run completes;
    * `refresh_storefront_publication/1` records it for the whole store.
      Publishing or unpublishing a product does not reliably fire
      `products/update`, so the slow pass runs this about once a day.

  "Published" means the Storefront API returns the product in its default
  context or in any configured catalog context. Only a `null` it answered for
  the product counts as "not published"; an error leaves the flag as it was.

  A store whose `storefront_token_type` is `:none` has no Storefront credential
  to ask with. Nothing is asked, and its products stay unchecked and shown.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias BrandoShopify.Admin
  alias BrandoShopify.Catalog.InventoryItem
  alias BrandoShopify.Catalog.Product
  alias BrandoShopify.Catalog.Variant
  alias BrandoShopify.Config
  alias BrandoShopify.Error
  alias BrandoShopify.Storefront
  alias BrandoShopify.Sync.BulkImporter
  alias BrandoShopify.Sync.InventoryBulkImporter
  alias BrandoShopify.Sync.Persister
  alias BrandoShopify.Sync.Run
  alias BrandoShopify.Sync.SlowPass
  alias BrandoShopify.Sync.Sweep
  alias BrandoShopify.Workers.Product, as: ProductWorker

  # Shopify's cap on `nodes(ids:)`.
  @publication_batch_size 250

  # How long after a product is first found unpublished it is asked about once
  # more. See `recheck_unpublished/3`.
  @publication_recheck_delay 300

  @typedoc "What `refresh_storefront_publication/1` found, across every batch."
  @type publication_summary :: %{
          checked: non_neg_integer(),
          published: non_neg_integer(),
          unpublished: non_neg_integer(),
          changed: non_neg_integer()
        }

  @doc """
  Fetches and atomically upserts one complete Shopify product.

  Also records whether the product is published to the storefront's sales
  channel. A configured catalog context that returns the product has answered
  that already; only a product no context returned costs a request of its own.
  """
  def sync_product(product_id, opts \\ []) when is_binary(product_id) do
    store = opts[:store] || :default
    config = opts[:config] || Config.fetch!(store)
    repo = Config.repo!(config)

    case Admin.fetch_product(product_id,
           config: config,
           req_options: opts[:req_options] || []
         ) do
      {:ok, nil} -> Persister.delete_product(repo, config.name, product_id)
      {:ok, remote_product} -> persist_synced_product(repo, config, remote_product, opts)
      {:error, error} -> {:error, error}
    end
  end

  defp persist_synced_product(repo, config, remote_product, opts) do
    with {:ok, product} <- Persister.persist_product(repo, config.name, remote_product),
         {:ok, in_a_context?} <- sync_product_contexts(product, config, opts),
         {:ok, published?} <- storefront_published?(product, in_a_context?, config, opts) do
      record_storefront_publication(repo, config, product, published?)
    end
  end

  defp storefront_published?(_product, true, _config, _opts), do: {:ok, true}

  defp storefront_published?(_product, false, %{storefront_token_type: :none}, _opts),
    do: {:ok, :unknown}

  defp storefront_published?(product, false, config, opts) do
    request = [config: config, req_options: opts[:req_options] || []]

    with {:ok, published} <- Storefront.published_product_ids([product.shopify_id], request) do
      {:ok, MapSet.member?(published, product.shopify_id)}
    end
  end

  defp record_storefront_publication(_repo, _config, product, :unknown), do: {:ok, product}

  defp record_storefront_publication(repo, config, product, published?) do
    now = DateTime.utc_now()

    {published, unpublished} =
      if published?, do: {[product.shopify_id], []}, else: {[], [product.shopify_id]}

    with {:ok, _counts} <-
           Persister.record_storefront_publication(
             repo,
             config.name,
             published,
             unpublished,
             now
           ),
         :ok <- recheck_unpublished(config, product, published?) do
      {:ok, %{product | on_storefront: published?, storefront_checked_at: now}}
    end
  end

  # A product webhook can arrive before the Storefront API has caught up with
  # the publish that caused it, and the answer is then a `null` that is true
  # for a few seconds. Hidden, the product would stay hidden until the next
  # slow pass, so the first "not published" for a product queues one more look.
  # Only the first: `product` still carries the flag as it was before this
  # sync, and a product already recorded as unpublished queues nothing.
  defp recheck_unpublished(config, %Product{on_storefront: was} = product, false)
       when was != false do
    if can_queue?(config) do
      %{store: to_string(config.name), action: "recheck", product_id: product.shopify_id}
      |> ProductWorker.new(schedule_in: @publication_recheck_delay)
      |> then(&Oban.insert(config.oban_name, &1))
    end

    :ok
  end

  defp recheck_unpublished(_config, _product, _published?), do: :ok

  @doc "Re-syncs the product owning a legacy Shopify inventory item ID."
  def sync_inventory_item(inventory_item_id, opts \\ []) do
    config = opts[:config] || Config.fetch!(opts[:store] || :default)
    repo = Config.repo!(config)

    with {:ok, legacy_resource_id} <- normalize_legacy_id(inventory_item_id) do
      product_id =
        from(item in InventoryItem,
          join: variant in Variant,
          on: item.variant_id == variant.id,
          join: product in Product,
          on: variant.product_id == product.id,
          where:
            item.store == ^to_string(config.name) and
              item.legacy_resource_id == ^legacy_resource_id,
          select: product.shopify_id,
          limit: 1
        )
        |> repo.one()

      if product_id do
        sync_product(product_id, Keyword.put(opts, :config, config))
      else
        :ok
      end
    end
  end

  @doc "Tombstones one product after a `products/delete` webhook."
  def delete_product(product_id, opts \\ []) when is_binary(product_id) do
    config = opts[:config] || Config.fetch!(opts[:store] || :default)
    Persister.delete_product(Config.repo!(config), config.name, product_id)
  end

  @doc "Fetches and atomically replaces one Shopify collection and its membership."
  def sync_collection(collection_id, opts \\ []) when is_binary(collection_id) do
    config = opts[:config] || Config.fetch!(opts[:store] || :default)
    repo = Config.repo!(config)

    case Admin.fetch_collection(collection_id, config: config) do
      {:ok, nil} ->
        Persister.delete_collection(repo, config.name, collection_id)

      {:ok, collection} ->
        with :ok <- sync_missing_products(collection["productIds"] || [], config) do
          Persister.persist_collection(repo, config.name, collection)
        end

      {:error, error} ->
        {:error, error}
    end
  end

  @doc "Tombstones one collection after a `collections/delete` webhook."
  def delete_collection(collection_id, opts \\ []) when is_binary(collection_id) do
    config = opts[:config] || Config.fetch!(opts[:store] || :default)
    Persister.delete_collection(Config.repo!(config), config.name, collection_id)
  end

  @doc "Starts a scalable Shopify bulk export and records the run."
  def start_full(opts \\ []) do
    config = opts[:config] || Config.fetch!(opts[:store] || :default)
    repo = Config.repo!(config)
    now = DateTime.utc_now()

    with {:ok, run} <-
           insert_run(repo, config, :full, :pending, now) do
      case Admin.start_bulk_products(config: config) do
        {:ok, operation} ->
          run
          |> Run.changeset(%{
            status: :running,
            shopify_operation_id: operation["id"]
          })
          |> repo.update()

        {:error, error} ->
          fail_run(repo, run, error)
          {:error, error}
      end
    end
  end

  @doc """
  Finishes a recorded bulk run after Shopify reports it complete.

  The result URL is a short-lived signed URL, so callers should invoke this
  promptly from the `bulk_operations/finish` webhook worker.
  """
  def complete_bulk(operation_id, opts \\ []) when is_binary(operation_id) do
    config = opts[:config] || Config.fetch!(opts[:store] || :default)
    repo = Config.repo!(config)

    with %Run{} = run <- run_for_operation(repo, config, operation_id),
         {:ok, operation} <- Admin.bulk_operation(operation_id, config: config),
         {:ok, _run} = result <- complete_bulk_phase(repo, config, run, operation) do
      result
    else
      nil ->
        {:error,
         %Error{
           kind: :invalid_response,
           message: "No local sync run exists for Shopify operation #{operation_id}"
         }}

      {:error, error} ->
        mark_bulk_failed(repo, config, operation_id, error)
        {:error, error}
    end
  end

  defp complete_bulk_phase(repo, config, %Run{phase: :products} = run, operation) do
    with {:ok, result} <- import_completed_products(repo, config, operation),
         :ok <- refuse_empty_export(repo, config, run, result),
         {:ok, inventory_operation} <- Admin.start_bulk_inventory(config: config) do
      run
      |> Run.changeset(%{
        phase: :inventory,
        status: :running,
        shopify_operation_id: inventory_operation["id"],
        object_count: result.products,
        file_size: integer(operation["fileSize"]),
        error: nil
      })
      |> repo.update()
    end
  end

  defp complete_bulk_phase(repo, config, %Run{phase: :inventory} = run, operation) do
    with {:ok, _result} <- import_completed_inventory(repo, config, operation),
         {:ok, _inventory_tombstones} <-
           Persister.tombstone_inventory_synced_before(repo, config.name, run.updated_at),
         {:ok, _product_tombstones} <-
           Persister.tombstone_products_synced_before(repo, config.name, run.started_at),
         {:ok, _collection_tombstones} <- Sweep.collections(config),
         :ok <- sync_contexts_since(repo, config, run.started_at),
         {:ok, _publication} <- refresh_storefront_publication(config: config) do
      run
      |> Run.changeset(%{
        status: :completed,
        file_size: (run.file_size || 0) + (integer(operation["fileSize"]) || 0),
        completed_at: DateTime.utc_now(),
        error: nil
      })
      |> repo.update()
    end
  end

  @doc "Re-fetches everything Shopify reports as updated since a timestamp."
  def reconcile(since, opts \\ []) do
    config = opts[:config] || Config.fetch!(opts[:store] || :default)
    repo = Config.repo!(config)
    now = DateTime.utc_now()

    with {:ok, run} <- insert_run(repo, config, :reconcile, :running, now) do
      case reconcile_products(since, config) do
        {:ok, count} = result ->
          run
          |> Run.changeset(%{
            status: :completed,
            object_count: count,
            completed_at: DateTime.utc_now()
          })
          |> repo.update!()

          result

        {:error, error} = result ->
          fail_run(repo, run, error)
          result
      end
    end
  end

  @doc """
  Asks the Storefront API which of a store's products it returns, and records
  the answer on every local product that is not deleted.

  Products are read in ID order and asked about in batches, since Shopify
  accepts at most 250 IDs in one `nodes(ids:)`. Each batch is written before
  the next is fetched, and the work is idempotent: running it again after a
  failure repeats nothing harmful.

  Only a product Shopify answered `null` for is recorded as not published. If a
  request fails, or its answer does not line up with the IDs asked for, the
  function stops and returns the error; that batch and the ones after it keep
  the flags they had.

  A product that was recorded as not published and is now published has its
  product sync queued when the store has catalog contexts, because nothing else
  would refresh the context rows it lost or left stale while it was hidden.

  The slow pass runs this about once a day (`BrandoShopify.Sync.SlowPass`), and
  a full import runs it before it completes.

  ## Options

    * `:store` — configured store name, defaults to `:default`
    * `:config` — an already built `BrandoShopify.Config`
    * `:batch_size` — products per request, 1 to 250, defaults to 250
    * `:req_options` — request overrides, mainly useful in tests

  ## Returns

      {:ok, %{checked: 120, published: 117, unpublished: 3, changed: 1}}

  `changed` counts the products whose recorded flag differs from what it was,
  a first check included. A store with `storefront_token_type: :none` has
  nothing to ask with, so nothing is checked and every count is 0.
  `{:error, error}` carries the `BrandoShopify.Error`
  of the failed request, or the reason a write or a queued sync was refused.
  """
  @spec refresh_storefront_publication(keyword()) ::
          {:ok, publication_summary()} | {:error, Error.t() | term()}
  def refresh_storefront_publication(opts \\ []) do
    config = opts[:config] || Config.fetch!(opts[:store] || :default)
    refresh_storefront_publication(config, opts)
  end

  defp refresh_storefront_publication(%{storefront_token_type: :none}, _opts),
    do: {:ok, %{checked: 0, published: 0, unpublished: 0, changed: 0}}

  defp refresh_storefront_publication(config, opts) do
    job = %{
      config: config,
      repo: Config.repo!(config),
      batch_size: publication_batch_size(opts[:batch_size]),
      req_options: opts[:req_options] || []
    }

    summary = %{checked: 0, published: 0, unpublished: 0, changed: 0}

    with {:ok, summary} <- refresh_publication_after(0, summary, job) do
      warn_when_nothing_is_published(config, summary)
      {:ok, summary}
    end
  end

  defp publication_batch_size(size) when is_integer(size),
    do: size |> max(1) |> min(@publication_batch_size)

  defp publication_batch_size(_size), do: @publication_batch_size

  defp refresh_publication_after(after_id, summary, job) do
    case publication_batch(job, after_id) do
      [] -> {:ok, summary}
      products -> refresh_publication_from(products, summary, job)
    end
  end

  defp refresh_publication_from(products, summary, job) do
    case refresh_publication_batch(products, job) do
      {:ok, batch} ->
        summary = Map.merge(summary, batch, fn _key, total, count -> total + count end)
        last_id = products |> Enum.map(& &1.id) |> Enum.max()
        refresh_publication_after(last_id, summary, job)

      {:error, error} ->
        {:error, error}
    end
  end

  defp publication_batch(job, after_id) do
    from(product in Product,
      where:
        product.store == ^to_string(job.config.name) and is_nil(product.deleted_at) and
          product.id > ^after_id,
      order_by: [asc: product.id],
      limit: ^job.batch_size,
      select: struct(product, [:id, :shopify_id, :on_storefront])
    )
    |> job.repo.all()
  end

  defp refresh_publication_batch(products, job) do
    ids = Enum.map(products, & &1.shopify_id)

    with {:ok, published} <- storefront_published_ids(ids, job),
         :ok <- queue_republished(products, published, job.config),
         {:ok, _counts} <-
           Persister.record_storefront_publication(
             job.repo,
             job.config.name,
             Enum.filter(ids, &MapSet.member?(published, &1)),
             Enum.reject(ids, &MapSet.member?(published, &1))
           ) do
      {:ok,
       %{
         checked: length(products),
         published: MapSet.size(published),
         unpublished: length(products) - MapSet.size(published),
         changed:
           Enum.count(products, &(&1.on_storefront != MapSet.member?(published, &1.shopify_id)))
       }}
    end
  end

  # A product can be left out of one market and sold in another, so the
  # configured contexts are asked about whatever the default context did not
  # return. Usually that is nothing, and no request is made.
  defp storefront_published_ids(ids, job) do
    request = [config: job.config, req_options: job.req_options]

    with {:ok, published} <- Storefront.published_product_ids(ids, request) do
      Enum.reduce_while(job.config.catalog_contexts, {:ok, published}, fn context, {:ok, seen} ->
        published_in_context(ids, seen, context, request)
      end)
    end
  end

  defp published_in_context(ids, seen, context, request) do
    missing = Enum.reject(ids, &MapSet.member?(seen, &1))
    request = Keyword.merge(request, country: context.country, language: context.language)

    case Storefront.published_product_ids(missing, request) do
      {:ok, found} -> {:cont, {:ok, MapSet.union(seen, found)}}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  # Queued rather than synced here, so one product that cannot be synced is
  # Oban's to retry and never stops the refresh at the same batch every run.
  # Queued before the flags are written, so a refused insert leaves the product
  # recorded as hidden and the next run tries again.
  defp queue_republished(_products, _published, %{catalog_contexts: []}), do: :ok

  defp queue_republished(products, published, config) do
    products
    |> Enum.filter(&(&1.on_storefront == false and MapSet.member?(published, &1.shopify_id)))
    |> Enum.reduce_while(:ok, fn product, :ok ->
      case queue_product_sync(config, product.shopify_id) do
        {:ok, _job} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp queue_product_sync(config, product_id) do
    %{store: to_string(config.name), action: "sync", product_id: product_id}
    |> ProductWorker.new()
    |> then(&Oban.insert(config.oban_name, &1))
  end

  # Every product missing from the channel is a legitimate state — a store
  # being filled before it is published — and also what a token for the wrong
  # channel looks like. The flags are right either way; the log says which
  # question to ask.
  defp warn_when_nothing_is_published(config, %{checked: checked, published: 0})
       when checked > 0 do
    Logger.warning("""
    BrandoShopify: the Storefront API returned none of the #{checked} products of \
    store #{inspect(config.name)}, so all of them are recorded as not published. \
    Publish the catalogue to the sales channel the storefront token belongs to.
    """)
  end

  defp warn_when_nothing_is_published(_config, _summary), do: :ok

  @doc """
  Queues a sync of the products that own the given variant GIDs.

  For when something outside sync has reason to think the projection is stale.
  The cart does this when Shopify refuses a variant the catalogue still lists:
  the product sync re-reads the product and its Storefront publication, so it
  repairs an unpublished product and a deleted variant alike.

  Returns how many product syncs were queued. A variant that is not in the
  local catalogue queues nothing, and neither does a store with no repo or no
  running Oban, since the cart works without either.
  """
  @spec recheck_variants([String.t()], keyword()) :: {:ok, non_neg_integer()}
  def recheck_variants(variant_ids, opts \\ []) when is_list(variant_ids) do
    config = opts[:config] || Config.fetch!(opts[:store] || :default)

    if variant_ids != [] and can_queue?(config) do
      queued =
        config
        |> product_ids_owning(variant_ids)
        |> Enum.count(&match?({:ok, _job}, queue_product_sync(config, &1)))

      {:ok, queued}
    else
      {:ok, 0}
    end
  end

  defp can_queue?(%{repo: repo, oban_name: oban_name}) do
    is_atom(repo) and not is_nil(repo) and is_pid(Oban.whereis(oban_name))
  end

  defp product_ids_owning(config, variant_ids) do
    from(variant in Variant,
      join: product in Product,
      on: variant.product_id == product.id,
      where:
        variant.store == ^to_string(config.name) and variant.shopify_id in ^variant_ids and
          is_nil(product.deleted_at),
      distinct: true,
      select: product.shopify_id
    )
    |> Config.repo!(config).all()
  end

  @doc """
  Runs the store's slow checks now, whenever the last pass was, and records it.

  Returns what each check changed, `{:ok, %{deleted: %{products: 2, collections:
  0}, publication: %{changed: 1}}}`, or the first error. See
  `BrandoShopify.Sync.SlowPass`.
  """
  def slow_pass(opts \\ []) do
    SlowPass.run(opts[:config] || Config.fetch!(opts[:store] || :default))
  end

  @doc "Whether the store's scheduled slow pass is due."
  def slow_pass_due?(opts \\ []) do
    SlowPass.due?(opts[:config] || Config.fetch!(opts[:store] || :default))
  end

  @doc """
  Tombstones the products and collections that are no longer in Shopify.

  This is the slow pass's first check on its own, unrecorded. Its one use is
  `allow_empty: true`, for a store that really was emptied: a listing with no
  products is otherwise refused. See `BrandoShopify.Sync.Sweep`.
  """
  def sweep_deleted(opts \\ []) do
    config = opts[:config] || Config.fetch!(opts[:store] || :default)
    Sweep.run(config, Keyword.take(opts, [:allow_empty]))
  end

  @doc """
  Returns the most recent completed synchronization time.

  Slow passes do not count. This is where reconciliation resumes from, and a
  slow pass fetches no changes: counting one would skip whatever changed while
  it ran.
  """
  def last_completed_at(opts \\ []) do
    config = opts[:config] || Config.fetch!(opts[:store] || :default)
    repo = Config.repo!(config)

    from(run in Run,
      where:
        run.store == ^to_string(config.name) and run.status == :completed and
          run.phase != :slow_pass,
      order_by: [desc: run.completed_at],
      limit: 1,
      select: run.completed_at
    )
    |> repo.one()
  end

  defp run_for_operation(repo, config, operation_id) do
    from(run in Run,
      where:
        run.store == ^to_string(config.name) and
          run.shopify_operation_id == ^operation_id,
      limit: 1
    )
    |> repo.one()
  end

  defp import_completed_products(repo, config, %{"status" => "COMPLETED", "url" => url})
       when is_binary(url) do
    BulkImporter.download_and_import(
      repo,
      config.name,
      url,
      config.req_options
    )
  end

  defp import_completed_products(_repo, _config, %{"status" => "COMPLETED", "url" => nil}) do
    {:ok, %{products: 0, objects: 0}}
  end

  defp import_completed_products(_repo, _config, operation) do
    {:error,
     %Error{
       kind: :invalid_response,
       message:
         "Shopify bulk operation is #{if is_map(operation), do: operation["status"], else: "unavailable"}",
       details: operation
     }}
  end

  # The products missing from a full export are tombstoned once the import is
  # done. An export with nothing in it would tombstone them all, and it is
  # refused for the reason `BrandoShopify.Sync.Sweep` refuses an empty listing.
  defp refuse_empty_export(repo, config, run, %{products: 0}) do
    case Persister.unlisted(repo, config.name, Product, [], run.started_at) do
      [] ->
        :ok

      products ->
        {:error,
         %Error{
           kind: :refused,
           message:
             "Shopify's product export for #{config.shop_domain} is empty, and the catalog " <>
               "holds #{length(products)}. Nothing was tombstoned. If the store really is " <>
               "empty, run BrandoShopify.Sync.sweep_deleted(store: #{inspect(config.name)}, " <>
               "allow_empty: true)."
         }}
    end
  end

  defp refuse_empty_export(_repo, _config, _run, _result), do: :ok

  defp import_completed_inventory(repo, config, %{"status" => "COMPLETED", "url" => url})
       when is_binary(url) do
    InventoryBulkImporter.download_and_import(
      repo,
      config.name,
      url,
      config.req_options
    )
  end

  defp import_completed_inventory(_repo, _config, %{"status" => "COMPLETED", "url" => nil}) do
    {:ok, %{items: 0, levels: 0, objects: 0}}
  end

  defp import_completed_inventory(_repo, _config, operation) do
    {:error,
     %Error{
       kind: :invalid_response,
       message:
         "Shopify inventory bulk operation is #{if is_map(operation), do: operation["status"], else: "unavailable"}",
       details: operation
     }}
  end

  defp mark_bulk_failed(repo, config, operation_id, error) do
    case run_for_operation(repo, config, operation_id) do
      %Run{} = run ->
        fail_run(repo, run, error)

      nil ->
        :ok
    end
  end

  defp error_payload(%Error{} = error),
    do: %{kind: error.kind, message: error.message, status: error.status}

  defp error_payload(error), do: %{message: inspect(error)}

  defp integer(value) when is_integer(value), do: value

  defp integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> integer
      _ -> nil
    end
  end

  defp integer(_), do: nil

  defp insert_run(repo, config, kind, status, started_at) do
    repo.insert(
      Run.changeset(%Run{}, %{
        store: to_string(config.name),
        kind: kind,
        status: status,
        started_at: started_at
      })
    )
  end

  defp fail_run(repo, run, error) do
    run
    |> Run.changeset(%{
      status: :failed,
      completed_at: DateTime.utc_now(),
      error: error_payload(error)
    })
    |> repo.update()
  end

  defp reconcile_products(since, config) do
    case Admin.product_ids_updated_since(since, config: config) do
      {:ok, products} -> reconcile_product_list(products, config)
      {:error, error} -> {:error, error}
    end
  end

  defp reconcile_product_list(products, config) do
    Enum.reduce_while(products, {:ok, 0}, fn %{"id" => id}, {:ok, count} ->
      reconcile_product(id, count, config)
    end)
  end

  defp reconcile_product(id, count, config) do
    case sync_product(id, config: config) do
      {:ok, _} -> {:cont, {:ok, count + 1}}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  defp sync_missing_products(product_ids, config) do
    repo = Config.repo!(config)

    existing =
      from(product in BrandoShopify.Catalog.Product,
        where:
          product.store == ^to_string(config.name) and product.shopify_id in ^product_ids and
            is_nil(product.deleted_at),
        select: product.shopify_id
      )
      |> repo.all()
      |> MapSet.new()

    product_ids
    |> Enum.reject(&MapSet.member?(existing, &1))
    |> Enum.reduce_while(:ok, fn product_id, :ok ->
      case sync_product(product_id, config: config) do
        {:ok, _} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  # Reports whether any configured context returned the product: a product the
  # Storefront API returns in a context is published to its channel.
  defp sync_product_contexts(product, config, opts) do
    Enum.reduce_while(config.catalog_contexts, {:ok, false}, fn context, {:ok, seen?} ->
      case sync_product_context(product, context, config, opts) do
        {:ok, found?} -> {:cont, {:ok, seen? or found?}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp sync_product_context(product, context, config, opts) do
    storefront_opts = [
      config: config,
      country: context.country,
      language: context.language,
      include_selling_plans: context.sync_selling_plans,
      req_options: opts[:req_options] || []
    ]

    case Storefront.product_by_id(product.shopify_id, storefront_opts) do
      {:ok, nil} -> delete_product_context(product, context, config)
      {:ok, remote_product} -> persist_product_context(product, context, config, remote_product)
      {:error, error} -> {:error, error}
    end
  end

  defp delete_product_context(product, context, config) do
    Config.repo!(config)
    |> Persister.delete_product_context(config.name, context.key, product.id)
    |> context_sync_result(false)
  end

  defp persist_product_context(product, context, config, remote_product) do
    Config.repo!(config)
    |> Persister.persist_product_context(config.name, context, product, remote_product)
    |> context_sync_result(true)
  end

  defp context_sync_result({:ok, _}, found?), do: {:ok, found?}
  defp context_sync_result({:error, error}, _found?), do: {:error, error}

  defp sync_contexts_since(_repo, %{catalog_contexts: []}, _since), do: :ok

  defp sync_contexts_since(repo, config, since) do
    from(product in Product,
      where:
        product.store == ^to_string(config.name) and product.synced_at >= ^since and
          is_nil(product.deleted_at),
      order_by: [asc: product.id]
    )
    |> repo.all()
    |> Enum.reduce_while(:ok, fn product, :ok ->
      case sync_product_contexts(product, config, []) do
        {:ok, _in_a_context?} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp normalize_legacy_id(id) when is_integer(id), do: {:ok, id}

  defp normalize_legacy_id(id) when is_binary(id) do
    case Integer.parse(id) do
      {integer, ""} -> {:ok, integer}
      _ -> {:error, {:invalid_inventory_item_id, id}}
    end
  end

  defp normalize_legacy_id(id), do: {:error, {:invalid_inventory_item_id, id}}
end
