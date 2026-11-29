import { createHmac } from 'node:crypto'
import { test, expect } from '../test-support/setup'

const PRODUCT_ID = 'gid://shopify/Product/1001'
const VARIANT_ID = 'gid://shopify/ProductVariant/2001'
const PRODUCT_PATH = '/shopify-e2e/products/brando-field-boot'
const WEBHOOK_SECRET = 'brando-e2e-webhook-secret'

async function resetShopify(page) {
  const response = await page.request.post('/__shopify/reset')
  expect(response.ok(), await response.text()).toBe(true)
}

async function mockState(page) {
  const response = await page.request.get('/__shopify/state')
  expect(response.ok()).toBe(true)
  return response.json()
}

async function setStorefront(page, data) {
  const response = await page.request.patch('/__shopify/storefront', { data })
  expect(response.ok(), await response.text()).toBe(true)
}

async function catalog(page, { includeUnpublished = false } = {}) {
  const response = await page.request.get(
    `/__shopify/catalog?include_unpublished=${includeUnpublished}`,
  )
  expect(response.ok(), await response.text()).toBe(true)
  return (await response.json()).products
}

async function catalogReads(page, { includeUnpublished = false } = {}) {
  const response = await page.request.get('/__shopify/catalog/product', {
    params: {
      id: PRODUCT_ID,
      handle: 'brando-field-boot',
      include_unpublished: String(includeUnpublished),
    },
  })
  expect(response.ok(), await response.text()).toBe(true)
  return response.json()
}

async function refreshPublication(page, data = {}) {
  return page.request.post('/__shopify/publication/refresh', { data })
}

async function deliverProductWebhook(
  page,
  { id, signature = 'valid', topic = 'products/update', payload = {} },
) {
  const body = JSON.stringify({ admin_graphql_api_id: PRODUCT_ID, ...payload })
  const hmac = createHmac('sha256', WEBHOOK_SECRET).update(body).digest('base64')

  return page.request.post('/shopify/webhooks', {
    data: body,
    headers: {
      'content-type': 'application/json',
      'x-shopify-api-version': '2026-07',
      'x-shopify-hmac-sha256': signature === 'valid' ? hmac : 'invalid',
      'x-shopify-shop-domain': 'brando-e2e.myshopify.com',
      'x-shopify-topic': topic,
      'x-shopify-triggered-at': '2026-07-31T10:30:00Z',
      'x-shopify-webhook-id': id,
    },
  })
}

test.describe('Brando Shopify integration', () => {
  test.skip(
    process.env.SHOPIFY_E2E_LIVE === '1',
    'The deterministic suite uses the local Shopify transport',
  )

  test.beforeEach(async ({ page }) => {
    await resetShopify(page)
  })

  test('renders the complete local projection without a Shopify request', async ({ page }) => {
    await page.goto(PRODUCT_PATH)

    await expect(page.locator('main')).toHaveAttribute('data-catalog-source', 'local')
    await expect(page.locator('main')).toHaveAttribute('data-catalog-context', 'norway')
    await expect(page.locator('[data-product-title]')).toHaveText('Brando feltstøvel')
    await expect(page.locator('[data-product-vendor]')).toHaveText('Brando Goods')
    await expect(page.locator('[data-product-sku]')).toHaveText('BRANDO-BOOT-42')
    await expect(page.locator('[data-product-inventory]')).toHaveText('12')
    await expect(page.locator('[data-selling-plan]')).toHaveText('Monthly delivery')
    await expect(page.locator('[data-product-description]')).toContainText(
      'En lokalt synkronisert markedsvisning',
    )

    expect((await mockState(page)).request_count).toBe(0)

    const mutation = await page.request.patch('/__shopify/product', {
      data: { title: 'Remote title not synchronized yet' },
    })
    expect(mutation.ok()).toBe(true)

    await page.reload()
    await expect(page.locator('[data-product-title]')).toHaveText('Brando feltstøvel')
    expect((await mockState(page)).request_count).toBe(0)
  })

  test('verifies, deduplicates, and synchronizes product webhooks', async ({ page }) => {
    await page.request.patch('/__shopify/product', {
      data: {
        title: 'Brando Field Boot — webhook edition',
        price: '1399.00',
        context_title: 'Brando feltstøvel — webhook-utgave',
        context_price: '1599.00',
      },
    })

    const rejected = await deliverProductWebhook(page, {
      id: 'webhook-invalid-signature',
      signature: 'invalid',
    })
    expect(rejected.status()).toBe(401)

    await page.goto(PRODUCT_PATH)
    await expect(page.locator('[data-product-title]')).toHaveText('Brando feltstøvel')

    const accepted = await deliverProductWebhook(page, { id: 'webhook-product-update-1' })
    expect(accepted.status(), await accepted.text()).toBe(200)
    expect(await accepted.json()).toMatchObject({ accepted: true, result: 'ok' })

    await page.reload()
    await expect(page.locator('[data-product-title]')).toHaveText(
      'Brando feltstøvel — webhook-utgave',
    )
    await expect(page.locator('[data-product-price]')).toContainText('1599.00')

    const duplicate = await deliverProductWebhook(page, { id: 'webhook-product-update-1' })
    expect(duplicate.status()).toBe(200)
    expect(await duplicate.json()).toMatchObject({ accepted: true, result: 'duplicate' })

    const state = await mockState(page)
    expect(state.requests.BrandoShopifyProduct).toBe(1)
    expect(state.requests.StorefrontProductContextById).toBe(1)
  })

  test('tombstones deleted products without calling Shopify', async ({ page }) => {
    const deleted = await deliverProductWebhook(page, {
      id: 'webhook-product-delete-1',
      topic: 'products/delete',
    })

    expect(deleted.status(), await deleted.text()).toBe(200)
    expect(await deleted.json()).toMatchObject({ accepted: true, result: 'ok' })

    const productPage = await page.goto(PRODUCT_PATH)
    expect(productPage.status()).toBe(404)
    expect((await mockState(page)).request_count).toBe(0)
  })

  test('synchronizes location inventory and contextual availability from inventory webhooks', async ({
    page,
  }) => {
    await page.goto(PRODUCT_PATH)
    await expect(page.locator('[data-product-inventory]')).toHaveText('12')

    const mutation = await page.request.patch('/__shopify/product', {
      data: { inventory: 3 },
    })
    expect(mutation.ok()).toBe(true)

    await page.reload()
    await expect(page.locator('[data-product-inventory]')).toHaveText('12')
    expect((await mockState(page)).request_count).toBe(0)

    const accepted = await deliverProductWebhook(page, {
      id: 'webhook-inventory-level-update-1',
      topic: 'inventory_levels/update',
      payload: { inventory_item_id: 4001, location_id: 5001, available: 3 },
    })

    expect(accepted.status(), await accepted.text()).toBe(200)
    expect(await accepted.json()).toMatchObject({ accepted: true, result: 'ok' })

    await page.reload()
    await expect(page.locator('[data-product-inventory]')).toHaveText('3')

    const state = await mockState(page)
    expect(state.requests.BrandoShopifyProduct).toBe(1)
    expect(state.requests.StorefrontProductContextById).toBe(1)
  })

  test('creates, restores, updates, and removes a cart without exposing its ID', async ({ page }) => {
    await page.goto(PRODUCT_PATH)
    await page.getByRole('button', { name: 'Add to cart' }).click()

    const cart = page.locator('brando-shopify-cart')
    await expect(cart).toHaveAttribute('open', '')
    await expect(cart.getByText('Brando Field Boot')).toBeVisible()
    await expect(cart.locator('.brando-cart__quantity-value')).toHaveText('1')

    await cart.getByRole('button', { name: 'Increase quantity' }).click()
    await expect(cart.locator('.brando-cart__quantity-value')).toHaveText('2')

    const publicResponse = await page.request.get('/shopify/cart')
    const publicBody = await publicResponse.text()
    const publicCart = JSON.parse(publicBody).cart

    expect(publicResponse.status()).toBe(200)
    expect(publicBody).not.toContain('gid://shopify/Cart/')
    expect(publicBody).not.toContain('never-expose-this')
    expect(publicCart.id).toBeUndefined()
    expect(publicCart.checkoutUrl).toBeUndefined()
    expect(publicCart.totalQuantity).toBe(2)

    await page.reload()
    await page.getByRole('button', { name: 'Open cart' }).click()
    await expect(cart.locator('.brando-cart__quantity-value')).toHaveText('2')

    await cart.getByRole('button', { name: 'Remove item' }).click()
    await expect(cart.getByText('Your cart is empty.')).toBeVisible()
  })

  test('hands off to a fresh checkout URL only when checkout is clicked', async ({ page }) => {
    await page.goto(PRODUCT_PATH)
    await page.getByRole('button', { name: 'Add to cart' }).click()

    await Promise.all([
      page.waitForURL('**/__shopify/checkout'),
      page.locator('brando-shopify-cart').getByRole('button', { name: 'Checkout' }).click(),
    ])

    await expect(page.getByRole('heading', { name: 'Shopify test checkout' })).toBeVisible()
    await expect(page.getByText('No payment is attempted.')).toBeVisible()
  })

  test('a synced product is recorded as published by the context that returned it', async ({
    page,
  }) => {
    expect(await catalog(page)).toEqual([
      { id: PRODUCT_ID, handle: 'brando-field-boot', on_storefront: true, checked: true },
    ])

    // The context request already said so; asking again would be a second
    // Storefront request for the same answer.
    const accepted = await deliverProductWebhook(page, { id: 'webhook-publication-1' })
    expect(accepted.status(), await accepted.text()).toBe(200)

    const state = await mockState(page)
    expect(state.requests.StorefrontProductContextById).toBe(1)
    expect(state.requests.StorefrontProductPublication).toBeUndefined()
  })

  test('hides a product the Storefront does not return, and says why to whoever asks', async ({
    page,
  }) => {
    await setStorefront(page, { published: [] })

    // Unpublishing fires no webhook, so nothing changes until something syncs.
    expect((await page.goto(PRODUCT_PATH)).status()).toBe(200)

    const accepted = await deliverProductWebhook(page, { id: 'webhook-unpublished-1' })
    expect(accepted.status(), await accepted.text()).toBe(200)

    // No context returned it, so the sync asked once without one. A first
    // "not published" queues one more look at the product, which this app's
    // inline Oban runs at once: two syncs, and the second queues no third.
    const state = await mockState(page)
    expect(state.requests.StorefrontProductContextById).toBe(2)
    expect(state.requests.StorefrontProductPublication).toBe(2)

    expect(await catalog(page)).toEqual([])
    expect(await catalogReads(page)).toEqual({ by_id: false, by_handle: false, in_context: false })
    expect((await page.goto(PRODUCT_PATH)).status()).toBe(404)

    expect(await catalog(page, { includeUnpublished: true })).toEqual([
      { id: PRODUCT_ID, handle: 'brando-field-boot', on_storefront: false, checked: true },
    ])
    expect(await catalogReads(page, { includeUnpublished: true })).toMatchObject({
      by_id: true,
      by_handle: true,
    })
  })

  test('leaves the flag alone when the Storefront answers with errors', async ({ page }) => {
    // Every node null and an error next to them: not an answer.
    await setStorefront(page, { published: [], failing: true })

    const refresh = await refreshPublication(page)
    expect(refresh.status()).toBe(502)
    expect(await refresh.text()).toContain('graphql')

    const sync = await page.request.post('/__shopify/sync')
    expect(sync.status()).toBe(502)

    expect(await catalog(page)).toEqual([
      { id: PRODUCT_ID, handle: 'brando-field-boot', on_storefront: true, checked: true },
    ])

    // The same nulls without the error are an answer.
    await setStorefront(page, { failing: false })
    const answered = await refreshPublication(page)
    expect(answered.status(), await answered.text()).toBe(200)
    expect(await catalog(page)).toEqual([])
  })

  test('refreshes publication for the whole store in batches', async ({ page }) => {
    const created = await page.request.post('/__shopify/products', { data: { count: 5 } })
    expect(created.ok(), await created.text()).toBe(true)
    const extra = (await created.json()).ids

    // Not checked yet is not the same as not published: all six are listed.
    const before = await catalog(page)
    expect(before.map((product) => product.id)).toEqual([PRODUCT_ID, ...extra])
    expect(before.slice(1).every((product) => product.on_storefront === null)).toBe(true)

    await setStorefront(page, { published: [PRODUCT_ID, extra[0], extra[2]] })

    const refresh = await refreshPublication(page, { batch_size: 2 })
    expect(refresh.status(), await refresh.text()).toBe(200)
    expect((await refresh.json()).summary).toEqual({
      checked: 6,
      published: 3,
      unpublished: 3,
      changed: 5,
    })

    // Three batches of two, and the configured context asked about the two
    // batches that had a product missing from the default one.
    expect((await mockState(page)).requests.StorefrontProductPublication).toBe(5)

    expect((await catalog(page)).map((product) => product.id)).toEqual([
      PRODUCT_ID,
      extra[0],
      extra[2],
    ])

    const all = await catalog(page, { includeUnpublished: true })
    expect(all.map((product) => product.on_storefront)).toEqual([
      true,
      true,
      false,
      true,
      false,
      false,
    ])
    expect(all.every((product) => product.checked)).toBe(true)

    const again = await refreshPublication(page, { batch_size: 2 })
    expect((await again.json()).summary).toMatchObject({ checked: 6, changed: 0 })
  })

  test('a refresh hides an unpublished product and brings it back when it is published', async ({
    page,
  }) => {
    await setStorefront(page, { published: [] })

    const hidden = await refreshPublication(page)
    expect((await hidden.json()).summary).toEqual({
      checked: 1,
      published: 0,
      unpublished: 1,
      changed: 1,
    })

    // The refresh writes the flag and nothing else, so the context row is still
    // there. It is the flag that hides it, and the option that shows it.
    expect(await catalogReads(page)).toEqual({ by_id: false, by_handle: false, in_context: false })
    expect(await catalogReads(page, { includeUnpublished: true })).toEqual({
      by_id: true,
      by_handle: true,
      in_context: true,
    })
    expect((await page.goto(PRODUCT_PATH)).status()).toBe(404)

    await setStorefront(page, { published: [PRODUCT_ID] })
    await page.request.patch('/__shopify/product', {
      data: { context_title: 'Brando feltstøvel — tilbake' },
    })

    const shown = await refreshPublication(page)
    expect((await shown.json()).summary).toMatchObject({ published: 1, changed: 1 })

    // Publishing fires no webhook either, so the refresh queued the sync that
    // brings the context up to date.
    expect((await mockState(page)).requests.BrandoShopifyProduct).toBe(1)

    await page.goto(PRODUCT_PATH)
    await expect(page.locator('[data-product-title]')).toHaveText('Brando feltstøvel — tilbake')
  })

  test('tells the buyer a refused variant is not available, and takes it out of the shop', async ({
    page,
  }) => {
    await page.goto(PRODUCT_PATH)

    // Unpublished after the page was rendered: the catalogue still lists it.
    await setStorefront(page, { published: [] })

    await page.getByRole('button', { name: 'Add to cart' }).click()

    const cart = page.locator('brando-shopify-cart')
    await expect(cart.getByRole('alert')).toHaveText('This product is not available.')
    await expect(cart).not.toContainText('gid://shopify')
    await expect(cart).not.toContainText('finnes ikke')

    const error = await cart.evaluate((element, variantId) =>
      element.add(variantId, 1).then(
        () => null,
        (failure) => ({
          status: failure.status,
          code: failure.code,
          message: failure.message,
          shopify: failure.payload.error.errors[0].code,
        }),
      ),
      VARIANT_ID,
    )

    expect(error).toEqual({
      status: 422,
      code: 'merchandise_unavailable',
      message: 'This product is not available.',
      shopify: 'INVALID',
    })

    // The refusal queued a sync of the product, which found it unpublished.
    expect(await catalog(page, { includeUnpublished: true })).toMatchObject([
      { id: PRODUCT_ID, on_storefront: false },
    ])
    expect((await page.goto(PRODUCT_PATH)).status()).toBe(404)
  })

  test('adds a refused variant\'s message to a cart that already has lines', async ({ page }) => {
    await page.goto(PRODUCT_PATH)
    await page.getByRole('button', { name: 'Add to cart' }).click()

    const cart = page.locator('brando-shopify-cart')
    await expect(cart.locator('.brando-cart__quantity-value')).toHaveText('1')

    await setStorefront(page, { published: [] })
    await page.getByRole('button', { name: 'Add to cart' }).click()

    await expect(cart.getByRole('alert')).toHaveText('This product is not available.')
    // The line added before is still drawn: the failed request had no cart to
    // render, so the message joins the last one that did.
    await expect(cart.locator('.brando-cart__quantity-value')).toHaveText('1')
  })

  test('passes synchronized selling-plan selections through the server cart', async ({ page }) => {
    await page.goto(PRODUCT_PATH)

    await page.locator('brando-shopify-cart').evaluate(
      (cart, { variantId }) =>
        cart.add(variantId, 1, [], {
          sellingPlanId: 'gid://shopify/SellingPlan/6001',
        }),
      { variantId: VARIANT_ID },
    )

    const response = await page.request.get('/shopify/cart')
    const { cart } = await response.json()

    expect(cart.lines.nodes[0].sellingPlanAllocation.sellingPlan).toMatchObject({
      id: 'gid://shopify/SellingPlan/6001',
      name: 'Monthly delivery',
    })
  })
})
