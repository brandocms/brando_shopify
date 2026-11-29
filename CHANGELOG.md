# Changelog

## 0.2.0-dev

- Stop listing products that cannot be bought. A product that is `ACTIVE` in
  Shopify but not published to the sales channel the storefront token belongs
  to (usually Headless) was synced, listed and rendered, and then failed when
  added to a cart. The sync now asks the Storefront API, which returns only
  what its channel publishes, and records the answer in
  `shopify_products.on_storefront`: `NULL` not checked yet, `true` published,
  `false` not published. No Admin scope is added, so no store has to approve
  the app again.
  - `Catalog.list_products/1`, `get_product/2`, `get_product_by_handle/2` and
    `get_contextual_product_by_handle/3` hide a product whose flag is `false`.
    Pass `include_unpublished: true` to include them. A product not checked yet
    is shown, so the upgrade hides nothing until a check has answered.
  - `Catalog.hide_unpublished/1` applies the same rule to a query written by
    hand. `mix brando_shopify.gen.shop` pipes its three product queries through
    it, and `mix brando_shopify.gen.admin` lists every product with a sales
    channel column, so an editor sees why one is missing from the shop.
  - The flag is written by `Sync.sync_product/2`, by a full import before it
    completes, and by the new `Sync.refresh_storefront_publication/1`, which
    checks a whole store in batches of 250 and returns
    `{:ok, %{checked:, published:, unpublished:, changed:}}`. Publishing and
    unpublishing do not reliably fire `products/update`, so the reconcile job's
    daily slow pass (below) runs it as its second check; a host that schedules
    `BrandoShopify.Workers.Reconcile` has nothing more to schedule. Only a
    `null` the Storefront API answered for a product marks it as not published.
    An error, or a response carrying `errors`, leaves the flag as it was.
  - Adding a variant Shopify refuses (`INVALID` on `cartCreate` or
    `cartLinesAdd`) now gives the buyer "This product is not available."
    (`Cart.Labels.add_unavailable/0`, the `addUnavailable` label, translated to
    `nb`) instead of Shopify's message naming a GID. The error has
    `details.code == :merchandise_unavailable`, the Cart Plug's JSON has
    `error.code`, and `<brando-shopify-cart>` shows the message in the drawer.
    The refusal also queues a sync of the product (`Sync.recheck_variants/2`).

  **Upgrading.** The release reads the new columns in every product query, so
  the migration has to run in the same deploy:

  1. Run `mix brando_shopify.install` again, then `mix ecto.migrate`. It adds
     `on_storefront` and `storefront_checked_at` to `shopify_products` and
     skips the migrations already installed.
  2. In the shop context `mix brando_shopify.gen.shop` generated (by default
     `lib/<app>/shop.ex`), pipe the queries in `list_products/1`,
     `list_products_in_collection/2` and `get_product/2` through
     `BrandoShopify.Catalog.hide_unpublished()` before `Repo.all()` or
     `Repo.one()`. These queries do not go through `Catalog`, so its default
     does not reach them and the shop keeps listing unpublished products until
     this is done. Do the same for any other query of your own against
     `BrandoShopify.Catalog.Product` that feeds a buyer-facing page. Do not
     write the condition yourself as `on_storefront != false`: that is NULL for
     a product not checked yet, and SQL drops the row.
  3. Optional, in the admin `mix brando_shopify.gen.admin` generated: copy
     `publication/1` and its helpers from the new `components.ex` template into
     `<Admin>.Shopify.Components`, add the "Sales channel" column to
     `ProductListLive`, and add the `public_path(%Product{on_storefront:
     false})` clause to `Catalogue`. The generated admin queries the table
     directly and keeps listing every product either way.
  4. Nothing to do where `BrandoShopify.Workers.Reconcile` is scheduled: its
     first run after the deploy makes a slow pass, which checks every product,
     and a pass follows about daily. Elsewhere, run
     `BrandoShopify.Sync.refresh_storefront_publication(store: :default)` after
     deploying and then periodically. Until a product has been checked it is
     shown as before.
  5. Pass `include_unpublished: true` wherever your own code calls the `Catalog`
     reads above and should still find a product that is not on the channel:
     an admin or editor screen, or a site that lists products without selling
     them through this store's Storefront API.

  `Sync.sync_product/2` and a full import now make a Storefront request even in
  a store with no `catalog_contexts`, and fail and retry while the Storefront
  API is unreachable. A store with `storefront_token_type: :none` is not asked:
  its products stay unchecked and listed. The first time a product sync finds a
  product not published it queues one more sync of it five minutes later, in
  case the webhook outran the Storefront API.
- Remove products and collections that were deleted in Shopify without the
  delete webhook arriving. Reconciliation asks for what changed, and a deleted
  product is in no such list, so a lost `products/delete` left it in the
  catalog for good. `BrandoShopify.Workers.Reconcile` now also makes a *slow
  pass* about once a day: it lists every product and collection ID in the store
  and tombstones the local rows that are gone, as the delete webhooks would
  have. Hosts that already schedule the worker need no new crontab entry; the
  first pass runs on the first reconcile run after upgrading. Set the cadence
  with the store's `:slow_pass_interval` (seconds, default `86_400`, or
  `:never`), or ask for a pass with `slow_pass: true` in the job's args or
  `BrandoShopify.Sync.slow_pass/1`. A pass removes nothing if a page of the
  listing fails, spares rows synced while it ran, and refuses a listing with no
  products while the catalog has some
  (`BrandoShopify.Sync.sweep_deleted(store: ..., allow_empty: true)` overrides
  that). After a failed pass the next scheduled one waits an hour, and a
  refused pass cancels the job instead of retrying it. It is recorded in `shopify_sync_runs` as a `:reconcile` run in the new
  `:slow_pass` phase, so no migration is needed. `BrandoShopify.Sync.SlowPass`
  is where further whole-catalog checks go; the Storefront publication check
  above is its second.
- A full import also tombstones collections deleted in Shopify, by the same ID
  listing, and fails rather than tombstoning the whole catalog when Shopify's
  product export comes back empty.
- Fix `Workers.Reconcile` being skipped for an hour after any run. Its
  uniqueness counted completed jobs, as Oban's default `states` do, so a run
  inserted within the hour of another was folded into the one that had already
  finished. "Fetch changes" in the admin did nothing after a recent run, and a
  `*/15` crontab entry ran about once an hour. It now dedupes against unfinished
  jobs only, so the scheduled job runs as often as its crontab says: with the
  documented entry, four times as often as before.
- `mix brando_shopify.gen.admin`: "Fetch changes" asks for a slow pass, so the
  catalogue matches Shopify afterwards, and the run list names the pass "Check
  against Shopify" and always lists it. In screens generated earlier, change
  `fetch_changes/0` in `Shopify.Catalogue` to enqueue
  `%{store: @store, slow_pass: true}`; until then a pass shows as "Fetch
  changes" there, and only when it removed something or failed.
- `BrandoShopify.Sync.last_completed_at/1` ignores slow passes: it is where
  reconciliation resumes from, and a pass fetches no changes.
- Add `BrandoShopify.Settings`: a store's launch state and its partner
  collections, saved in `shopify_settings` so an administrator changes them
  without a deploy. Make it the store's `:visibility` source with
  `{BrandoShopify.Settings, :visibility, [:default, :preview]}`; read partner
  collections with `partner_collections/2`, in order (a product in two belongs
  to the first). A store with no saved row, an unconfigured store, or a host
  that has not run the migration yet all read as unsaved and use the fallback.
  Reads are cached for 30 seconds. Run `mix brando_shopify.install` again to add
  the migration; it skips the ones already installed.
- `mix brando_shopify.gen.admin` also generates a settings screen
  (`SettingsLive`): visibility, partner shops, fetching the legal policies, and
  the store's connection. It prints a `config_item` line for Brando's
  Configuration menu, and the `menu_subitem` to use on a Brando without it.
- `mix brando_shopify.gen.shop` reads partner collections from the settings,
  with `--partner-collections` as the fallback until any are saved.
- Add `mix brando_shopify.gen.admin`, which generates Brando admin screens
  for the synced catalogue into the host: products, collections and sync runs,
  read-only with links to the Shopify admin, plus "Fetch changes" and "Full
  import". Generated rather than shipped so the package keeps no Brando
  dependency. Change fetches that found nothing are left out of the run list;
  the scheduled one runs every quarter of an hour.
- `mix brando_shopify.gen.shop` no longer writes a `use Phoenix.Component` the
  host's `:html` already brings.
- Add a store launch state — `:off`, `:preview`, `:live` — as the `:visibility`
  config key, with `BrandoShopify.visibility/1`, `BrandoShopify.live?/1` and
  `BrandoShopify.Plug.Visibility` to enforce it. A store is filled with products
  long before it opens; `:preview` lets the people doing that work see it on the
  real site while everyone else is redirected or 404'd. The key takes the same
  literal/function/MFA sources as secrets, so the state can live in a CMS and be
  flipped without a deploy. Defaults to `:live`, so existing stores are
  unaffected. Sync is deliberately not gated — the catalog stays warm while the
  store is closed.
- Fix webhook sync workers silently dropping changes. Product, collection, and
  inventory uniqueness relied on Oban's default `states`, which include
  `:completed`, so one finished sync suppressed every later change to the same
  resource for the whole period — 24 hours for products and collections. All
  three now dedupe against `:incomplete` states only, with a 30 second window,
  and the webhook handler logs debounced inserts instead of discarding them
  without trace.
- Replace the legacy REST-era scaffold with versioned Admin and Storefront
  GraphQL clients targeting Shopify `2026-07`.
- Add local base and configured country/language product projections, including
  translations, contextual prices/availability, optional selling plans, and
  per-variant allocations.
- Add normalized inventory items and location levels, inventory webhook workers,
  and explicit freshness helpers.
- Add two-phase streamed product/inventory Bulk Operation imports,
  transactional incremental sync, tombstones, and reconciliation.
- Add verified/idempotent webhook handling with Oban workers.
- Add a session-backed Cart API and optional accessible cart custom element,
  including selling-plan line selection.
- Add multi-store/runtime-secret configuration and GraphQL telemetry.
- Add a store-level injectable HTTP boundary, deterministic Brando Playwright
  integration suite, and opt-in live development-store contract.
- Normalize webhook timestamps to microsecond precision and log handler
  failures without disclosing request secrets.
- Harden the cart UI against host image styles and document the dedicated JSON
  pipeline and CSRF meta-tag requirements.
- Document architecture, Brando integration, Shopify setup, platform research,
  ownership boundaries, and upgrade strategy.
