defmodule BrandoShopify.Workers.Reconcile do
  @moduledoc """
  The scheduled repair job: fetches what changed, and now and then checks the
  whole catalog.

  Every run re-fetches the products Shopify reports as updated since the last
  completed sync (`BrandoShopify.Sync.reconcile/2`). A run also makes a slow
  pass (`BrandoShopify.Sync.SlowPass`), which among other things finds what was
  deleted in Shopify, when either holds:

    * the last completed slow pass is older than the store's
      `:slow_pass_interval`, a day by default; or
    * the job's args say `slow_pass: true`, as a run started by a person should.
      Someone who asks for the changes expects the catalog to match Shopify
      afterwards.

  A slow pass that fails fails the job, and the retry only fetches changes: the
  next scheduled pass waits an hour. A pass that was refused, as an empty
  product listing is, cancels the job instead.

  Args: `store` (required), `since` (an ISO 8601 time to fetch changes from,
  instead of the last completed sync) and `slow_pass`.
  """

  # Unique among jobs that have not finished, so a second click, or a tick that
  # arrives while the queue is behind, adds nothing. Not among completed ones:
  # Oban counts those by default, and a run that finished within the hour would
  # then swallow every later one, a person's click and the next three scheduled
  # ticks alike.
  #
  # `slow_pass` is a key so that a run asked to make one is never folded into a
  # waiting run that will not.
  use Oban.Worker,
    queue: :shopify,
    max_attempts: 5,
    unique: [period: 3_600, keys: [:store, :slow_pass], states: :incomplete]

  alias BrandoShopify.Error
  alias BrandoShopify.Sync

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"store" => store} = args}) do
    since =
      case args["since"] do
        nil -> Sync.last_completed_at(store: store) || DateTime.add(DateTime.utc_now(), -86_400)
        iso8601 -> iso8601
      end

    changes = Sync.reconcile(since, store: store)

    # Whatever the fetch returned: a product that cannot be synced must not keep
    # deleted ones in the catalog.
    slow_pass =
      if args["slow_pass"] == true or Sync.slow_pass_due?(store: store),
        do: Sync.slow_pass(store: store),
        else: {:ok, :not_due}

    with {:ok, _changed} <- changes, {:ok, _checked} <- slow_pass do
      changes
    else
      # A refusal is a decision, and asking again gets the same one.
      {:error, %Error{kind: :refused} = error} -> {:cancel, error}
      error -> error
    end
  end
end
