# Architecture

## Design goal

Product content must be available to Brando templates, editor tooling, search,
and page caches without a Shopify network dependency on every request. At the
same time, Brando must not become a second commerce authority.

The integration therefore uses a **local read projection with live commerce
edges**:

| Concern | Authority | Request-time Shopify call? |
|---|---|---:|
| Title, handle, descriptions, vendor, tags, options, SEO | Local synchronized catalog | No |
| Variant identity, SKU, barcode, base price | Local synchronized catalog | No |
| Product media, product metafields, collections | Local synchronized catalog | No |
| Inventory items and per-location levels | Local synchronized catalog | No |
| Whether a product is published to the storefront's sales channel | Local synchronized catalog | No |
| Configured country/language price, translation, availability | Local contextual projection | No |
| Optional selling plans for a configured context | Local contextual projection | No |
| Cart lines, discounts, calculated totals | Storefront Cart API | Yes |
| Checkout | Shopify checkout | Yes |
| Customer identity/order history | Customer Account API, future module | Yes |
| Brando storytelling/layout/editorial fields | Application Blueprint | No |

## Catalog projection

The base product tables, contextual product tables, inventory tables, collection
tables, and joins are read-only from the CMS perspective. Sync owns commerce
fields. Application Blueprints should relate to the local product row for
Brando-authored content rather than writing into Shopify-owned columns.

The projection has three deliberate layers:

- `shopify_products` and `shopify_product_variants` contain the shop-wide Admin
  graph and base prices;
- `shopify_product_contexts` and `shopify_product_context_variants` contain the
  Storefront view for each configured country/language key; and
- `shopify_inventory_items` and `shopify_inventory_levels` preserve the
  inventory-item/location model instead of collapsing every location into one
  ambiguous integer.

`Catalog.get_contextual_product_by_handle/3` returns only an exact synchronized
context. There is intentionally no fallback to the base product: a fallback can
show the wrong currency, publication state, or translated content while looking
plausibly correct. Sync also checks Shopify's Storefront response `context`
extension and rejects the write when Shopify applied a different country or
language than requested.

Records are tombstoned on delete. That preserves a product's database identity
and prevents an existing CMS relation from suddenly pointing at an unrelated
record. Public catalog queries hide tombstones by default.

### Storefront publication

The Admin API reports a product as `ACTIVE` whether or not it is published to
the sales channel the storefront token belongs to, usually Headless. A product
missing from that channel renders from the local catalog like any other and
then cannot be added to a cart. Reading publication from the Admin API needs
the `read_publications` scope, and a new scope makes every installed store
approve the app again, so the projection asks the Storefront API instead: it
returns only what its channel publishes.

`shopify_products.on_storefront` holds the answer, with three states:

| Value | Meaning | Catalog reads |
|---|---|---|
| `NULL` | Not checked yet | Shown |
| `true` | The Storefront API returned the product | Shown |
| `false` | The Storefront API answered `null` for it | Hidden |

`NULL` is shown on purpose. Applying the migration that adds the column hides
nothing, and neither does a product synced a moment before its first check.
`storefront_checked_at` records when the answer was last written.

"Published" means the Storefront API returns the product in its default context
or in any configured catalog context: a product can be left out of one market
and sold in another. `Catalog.list_products/1`, `get_product/2`,
`get_product_by_handle/2` and `get_contextual_product_by_handle/3` hide a
product whose flag is `false` unless `include_unpublished: true` is given, and
`Catalog.hide_unpublished/1` applies the same rule to a query written by hand.
An admin listing should include them and show the flag, so a merchant can see
why an active product is missing from the shop.

Every projected record includes:

- normalized, typed columns for common queries and templates;
- `remote_updated_at`, `synced_at`, and `deleted_at` lifecycle timestamps; and
- `source_data`, preserving the returned Shopify node for forward-compatible
  access to fields already present in the query.

Adding a new Shopify field is deliberate: add it to the Admin selection,
migration/schema, mapper, tests, and documentation. GraphQL has no safe
“select everything” operation, and an unbounded product graph includes
buyer-specific or separately permissioned resources that should not be cached
as a single global value.

## Synchronization

There are four complementary paths:

1. Initial/full import uses two sequential Admin Bulk Operations: one for the
   five-connection product graph and one for inventory items/levels. Their JSONL
   responses are streamed one root resource at a time. Splitting the phases
   respects Shopify's five-connection bulk-query limit.
2. HTTPS webhooks provide low-latency create, update, and delete signals. The
   raw body is HMAC-verified, the shop domain is checked, and the webhook ID is
   stored before an Oban job is acknowledged.
3. Reconciliation queries product IDs changed since the last completed run and
   re-fetches each complete product. This repairs delayed, missed, duplicated,
   or out-of-order delivery.
4. The slow pass, made by the reconciliation job about once a day, checks the
   catalog as a whole for what a list of changes cannot show. It makes two
   checks. First the ID of every product and collection in the store is listed,
   and local rows whose ID is gone are tombstoned. A deleted product is in no
   list of changes, so without this a lost `products/delete` webhook leaves it
   in the catalog for good. Then the Storefront API is asked which of the
   remaining products its sales channel publishes, because publishing or
   unpublishing a product does not reliably fire `products/update`.

The slow pass is `BrandoShopify.Sync.SlowPass`, and `checks/0` there is where
another whole-catalog check goes. When the last pass ran is read from
`shopify_sync_runs`, where a pass is a `:reconcile` run in the `:slow_pass`
phase; it is not a kind of its own because host applications' generated admin
screens match on the kind.

Tombstoning from an absence is the one place where sync can destroy data on
Shopify's say-so without Shopify having said it, so absence has to be proven.
The ID listing is all-or-nothing: an error, a throttled page, or a page that
does not state whether more follows discards the whole listing. A row synced
after the listing began is spared, because a product created mid-listing may
not be in it. And a listing with no products at all is refused while the
catalog has some (`allow_empty: true` overrides it): the response cannot tell
an emptied store from the wrong one, and the two mistakes do not cost the same.
A full import applies the same rules to its export. It tombstones products by
`synced_at`, sparing those a webhook synced after the import began, refuses an
empty export, and checks collections against the ID listing rather than the
export, which names a collection only under its products.

Product updates are transactionally upserted. Missing variants, inventory
items/levels, and contextual variants are tombstoned. Collection memberships
are replaced only after all pages of the relevant Shopify connection have been
fetched. Product variant and inventory-level pagination is followed explicitly.

After the Admin projection commits, sync fetches every configured Storefront
context. That request is synchronization work, not template-side hydration.
The context stores localized presentation, contextual price/currency and
availability, and optionally selling-plan groups plus variant allocations.
Full bulk imports hydrate the same contexts before the run is marked complete.

Inventory-level and inventory-item webhooks enqueue a sync of the owning
product. This deliberately re-fetches current Admin and contextual state instead
of trusting a partial webhook body. Product reconciliation remains the repair
path for missed signals, and the slow pass for missed deletions.

Storefront publication is recorded in three places:

- `Sync.sync_product/2`, for the one product. A configured context that returns
  the product has answered the question already, so only a product no context
  returned costs a request of its own: an ID-only `nodes(ids:)` lookup.
- A full import, for the whole store, before the run is marked complete.
- `Sync.refresh_storefront_publication/1`, for the whole store, in batches of
  at most 250 IDs. Publishing or unpublishing a product does not reliably fire
  `products/update`, so the slow pass runs this about once a day. When
  it finds a hidden product published again and the store has catalog contexts,
  it queues that product's sync, since nothing else would refresh its context
  rows.

Only a `null` the Storefront API answered for a product marks it as not
published. A transport, HTTP or GraphQL error, a response carrying `errors` next
to its data, and a response whose nodes do not line up with the IDs asked for
are all errors, and an error writes nothing: the flag stays as it was. Both
`sync_product/2` and a full import therefore depend on the Storefront API even
in a store with no catalog contexts, and fail and retry while it is
unreachable. The exception is a store whose `storefront_token_type` is `:none`:
it has nothing to ask with, so nothing is asked and its products stay unchecked.

A product webhook can arrive before the Storefront API has caught up with the
publish that caused it. The first time `sync_product/2` finds a product not
published, it therefore queues one more sync of it five minutes later
(`Workers.Product`, action `recheck`), so a `null` that was only true for a few
seconds does not hide the product until the next slow pass.

`synced_at` is the local freshness watermark. `Catalog.fresh?/2` and
`Catalog.stale?/2` make page-level freshness policies explicit. A local
inventory or availability value is a display snapshot, never a reservation;
the live Cart API remains authoritative when a buyer acts.

Webhooks are signals, not authoritative product payloads. Workers re-fetch the
current product graph, so an older webhook processed after a newer one cannot
overwrite the database with stale event data.

## Cart security

Shopify cart IDs contain a secret query component. `Plug.Cart` stores the
complete ID only after encrypting it with the endpoint's `secret_key_base`.
Consequently, a signed-but-readable cookie session still doesn't disclose it.
JSON returned to the browser removes both `id` and `checkoutUrl`; checkout
obtains a fresh URL only after a same-origin, CSRF-protected action.

Private Storefront tokens stay on the server. The buyer IP is forwarded for
buyer-originated private-token requests as Shopify requires. The optional web
component contains no Shopify credentials and can be replaced by any frontend
that follows the same JSON endpoint.

## A variant Shopify will not sell

The publication flag is refreshed in the background, so there is a window in
which the catalog offers a product the channel has stopped publishing, and a
page cache can stretch it. `cartCreate` and `cartLinesAdd` then return an
`INVALID` user error whose message names the variant's GID. `BrandoShopify.Cart`
recognizes it and returns a `:user` error with a translated "not available"
message and `details.code == :merchandise_unavailable`; Shopify's own error is
kept in `errors`. `Plug.Cart` sends that message and code to the browser, and
queues a sync of the product through `Sync.recheck_variants/2`, which repairs
an unpublished product and a deleted variant alike.

## Failure model

- Admin and Storefront operations return structured `BrandoShopify.Error`
  values. Tokens and request headers are never included.
- Mutations are not automatically retried at the HTTP layer. Oban retries the
  complete idempotent sync operation instead.
- Bulk files are streamed to a temporary file and deleted after import.
- `shopify_webhook_receipts` provides durable delivery idempotency.
- Telemetry events bracket every GraphQL call:
  `[:brando_shopify, :graphql, :request, :start | :stop]`.

## Extension points

- multiple named stores in `config :brando_shopify, :stores`;
- runtime secret functions or MFA values for rotation;
- `BrandoShopify.Webhook.Handler` for custom topic handling;
- custom Req options and a store-level or per-call injectable HTTP module;
- a headless or fully custom cart renderer;
- application-owned Brando Blueprints related to local product IDs.
