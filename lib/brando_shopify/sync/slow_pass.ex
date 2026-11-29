defmodule BrandoShopify.Sync.SlowPass do
  @moduledoc """
  The checks reconciliation cannot make from what changed.

  `BrandoShopify.Sync.reconcile/2` asks Shopify what was updated since the last
  run, which is cheap enough for every quarter of an hour and blind to anything
  that leaves no update behind. A slow pass looks at the whole catalog instead.
  `BrandoShopify.Workers.Reconcile` runs one when the last is older than the
  store's `:slow_pass_interval` (a day unless configured), so a host that
  schedules reconciliation gets it without a crontab entry of its own, and
  whenever a job asks for one with `slow_pass: true`.

  ## The checks

    * `:deleted` tombstones the products and collections that are no longer in
      Shopify (`BrandoShopify.Sync.Sweep`).
    * `:publication` asks the Storefront API which products its sales channel
      publishes (`BrandoShopify.Sync.refresh_storefront_publication/1`).

  ## Adding a check

  Add it to `checks/0`. A check takes the store's `BrandoShopify.Config` and
  returns `{:ok, counts}`, where `counts` maps what it changed to how many, or
  `{:error, reason}`. It must be safe to run again: a pass that fails is run
  again in full.

  Every check runs, whatever the others returned, so one that keeps failing
  does not starve the rest. The pass is recorded as completed only when all of
  them succeeded; otherwise it is recorded as failed and the first error is
  returned. A check that raises has failed like one that returned an error.

  After a failed pass the next scheduled one waits an hour, or the store's
  interval if that is shorter. A pass lists the whole catalog, and one that
  fails for a standing reason, such as a refused listing, would otherwise do
  that again on every retry of every run.
  """

  import Ecto.Query, only: [from: 2]

  alias BrandoShopify.Config
  alias BrandoShopify.Error
  alias BrandoShopify.Sync
  alias BrandoShopify.Sync.Run
  alias BrandoShopify.Sync.Sweep

  # How long a failed pass keeps the next scheduled one from being due.
  @retry_after 3_600

  @type counts :: %{optional(atom()) => non_neg_integer()}
  @type check :: (Config.t() -> {:ok, counts()} | {:error, term()})

  @doc "The slow checks by name, in the order they run."
  @spec checks() :: [{atom(), check()}]
  def checks do
    [
      deleted: &Sweep.run/1,
      publication: &publication/1
    ]
  end

  # Publishing a product to the storefront's sales channel, or taking it off,
  # does not reliably fire `products/update`, so nothing but asking again finds
  # it. Runs after the sweep, which leaves it fewer products to ask about.
  defp publication(config) do
    with {:ok, summary} <- Sync.refresh_storefront_publication(config: config) do
      {:ok, Map.take(summary, [:changed])}
    end
  end

  @doc """
  Runs every check for the store and records the pass.

  Returns what each check changed, by its name in `checks/0`.
  """
  @spec run(Config.t()) :: {:ok, %{optional(atom()) => counts()}} | {:error, term()}
  def run(%Config{} = config) do
    repo = Config.repo!(config)

    with {:ok, run} <- start(repo, config) do
      results = Enum.map(checks(), fn {name, check} -> {name, run_check(check, config)} end)
      changed = for {name, {:ok, counts}} <- results, into: %{}, do: {name, counts}
      finish(repo, run, changed, Enum.find(results, &match?({_name, {:error, _}}, &1)))
    end
  end

  # Otherwise the run stays `:running` in the list for good, and the job's
  # retry makes the same pass again.
  defp run_check(check, config) do
    check.(config)
  rescue
    exception -> {:error, exception}
  end

  @doc """
  Whether the store's scheduled slow pass is due: none has completed within the
  store's interval, and none has failed within the last hour.
  """
  @spec due?(Config.t(), DateTime.t()) :: boolean()
  def due?(%Config{} = config, now \\ DateTime.utc_now()) do
    due?(last_started_at(config), config.slow_pass_interval, now) and
      not failed_recently?(config, now)
  end

  defp failed_recently?(%Config{slow_pass_interval: interval} = config, now) do
    since = DateTime.add(now, -min(interval, @retry_after))

    from(run in Run,
      where:
        run.store == ^to_string(config.name) and run.kind == :reconcile and
          run.phase == :slow_pass and run.status == :failed and run.started_at > ^since
    )
    |> Config.repo!(config).exists?()
  end

  @doc """
  The first half of `due?/2`: a pass is due when none has completed, or when
  the last that did began at least `interval` seconds before `now`. With
  `:never` none is ever due.
  """
  @spec due?(DateTime.t() | nil, pos_integer() | :never, DateTime.t()) :: boolean()
  def due?(_last_started_at, :never, _now), do: false
  def due?(nil, _interval, _now), do: true

  def due?(%DateTime{} = last_started_at, interval, %DateTime{} = now),
    do: DateTime.diff(now, last_started_at) >= interval

  @doc "When the last slow pass to complete began, or nil."
  @spec last_started_at(Config.t()) :: DateTime.t() | nil
  def last_started_at(%Config{} = config) do
    from(run in Run,
      where:
        run.store == ^to_string(config.name) and run.kind == :reconcile and
          run.phase == :slow_pass and run.status == :completed,
      select: max(run.started_at)
    )
    |> Config.repo!(config).one()
  end

  defp start(repo, config) do
    repo.insert(
      Run.changeset(%Run{}, %{
        store: to_string(config.name),
        kind: :reconcile,
        phase: :slow_pass,
        status: :running,
        started_at: DateTime.utc_now()
      })
    )
  end

  defp finish(repo, run, changed, nil) do
    update!(repo, run, changed, %{status: :completed})
    {:ok, changed}
  end

  defp finish(repo, run, changed, {name, {:error, error}}) do
    update!(repo, run, changed, %{status: :failed, error: error_payload(name, error)})
    {:error, error}
  end

  defp update!(repo, run, changed, attrs) do
    attrs = Map.merge(attrs, %{object_count: total(changed), completed_at: DateTime.utc_now()})

    run
    |> Run.changeset(attrs)
    |> repo.update!()
  end

  defp total(changed) do
    changed
    |> Map.values()
    |> Enum.flat_map(&Map.values/1)
    |> Enum.sum()
  end

  defp error_payload(name, %Error{} = error),
    do: %{check: name, kind: error.kind, message: error.message, status: error.status}

  defp error_payload(name, error), do: %{check: name, message: inspect(error)}
end
