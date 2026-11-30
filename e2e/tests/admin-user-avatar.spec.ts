import { expect, test, type Page, type Route } from '@playwright/test'

const ADMIN_ORIGIN = 'http://127.0.0.1:4173'

async function fulfill(route: Route, data: unknown) {
  await route.fulfill({
    status: 200,
    contentType: 'application/json',
    body: JSON.stringify({ code: 200, message: 'ok', data })
  })
}

async function installAdminApi(page: Page) {
  const levels = [
    { id: 1, name: '零售', isRetail: 1, sortOrder: 100, status: 1, userCount: 2 }
  ]
  const avatarSvg = encodeURIComponent(
    "<svg xmlns='http://www.w3.org/2000/svg' width='80' height='80'><rect width='80' height='80' fill='%23e08a3c'/></svg>"
  )

  await page.route('**/api/**', async route => {
    const url = new URL(route.request().url())

    if (url.pathname === '/api/admin/user-level/list') {
      await fulfill(route, levels)
      return
    }
    if (url.pathname === '/api/admin/user/list') {
      const records = [
        {
          id: 2,
          nickname: '有头像用户',
          avatarUrl: `data:image/svg+xml,${avatarSvg}`,
          role: 0,
          status: 1,
          levelId: 1,
          levelName: '零售'
        },
        {
          id: 3,
          nickname: '无头像用户',
          avatarUrl: null,
          role: 0,
          status: 1,
          levelId: 1,
          levelName: '零售'
        }
      ]
      await fulfill(route, { records, total: records.length })
      return
    }

    await fulfill(route, null)
  })
}

test.beforeEach(async ({ context }) => {
  await context.addInitScript(() => {
    localStorage.setItem('token', 'e2e-admin-token')
    localStorage.setItem('userInfo', JSON.stringify({
      id: 1,
      username: 'release-admin',
      role: 1
    }))
  })
})

test('user list keeps avatar fallback at 40px and nickname visible', async ({ page }) => {
  await installAdminApi(page)
  await page.goto(`${ADMIN_ORIGIN}/user`)

  const rows = page.locator('.user-table .el-table__row')
  const withAvatar = rows.filter({ hasText: '有头像用户' })
  const withoutAvatar = rows.filter({ hasText: '无头像用户' })
  await expect(withAvatar).toBeVisible()
  await expect(withoutAvatar).toBeVisible()

  const imageAvatar = withAvatar.locator('.user-avatar')
  await expect(imageAvatar).toBeVisible()
  const imageBox = await imageAvatar.boundingBox()
  expect(imageBox).not.toBeNull()
  expect(imageBox!.width).toBeGreaterThanOrEqual(36)
  expect(imageBox!.width).toBeLessThanOrEqual(44)

  const fallbackAvatar = withoutAvatar.locator('.user-avatar')
  await expect(fallbackAvatar).toBeVisible()
  const fallbackBox = await fallbackAvatar.boundingBox()
  expect(fallbackBox).not.toBeNull()
  expect(fallbackBox!.width).toBeGreaterThanOrEqual(36)
  expect(fallbackBox!.width).toBeLessThanOrEqual(44)

  await expect(withoutAvatar.getByText('无头像用户', { exact: true })).toBeVisible()
  await expect(withoutAvatar.getByText('ID: 3', { exact: true })).toBeVisible()

  const rowBox = await withoutAvatar.boundingBox()
  const nameBox = await withoutAvatar.getByText('无头像用户', { exact: true }).boundingBox()
  expect(rowBox).not.toBeNull()
  expect(nameBox).not.toBeNull()
  expect(nameBox!.x).toBeGreaterThanOrEqual(rowBox!.x)
  expect(nameBox!.x + nameBox!.width).toBeLessThanOrEqual(rowBox!.x + rowBox!.width)
})
