const { test, expect } = require('@playwright/test');
const { randomUUID } = require('node:crypto');

test('two identities can request, approve, and verify removal of a temporary grant', async ({ browser, baseURL }) => {
  const requesterContext = await browser.newContext({ baseURL, viewport: { width: 390, height: 844 } });
  const approverContext = await browser.newContext({ baseURL });
  const requester = await requesterContext.newPage();
  const approver = await approverContext.newPage();
  const reference = `DEMO-${randomUUID().slice(0, 8)}`;
  try {
    await requester.goto('/');
    await requester.getByRole('button', { name: 'Sign in as requester' }).click();
    await expect(requester.getByRole('heading', { name: 'App directory' })).toBeVisible();
    const protectedRow = requester.getByRole('row').filter({ hasText: 'apppass-control-plane' });
    await expect(protectedRow.getByRole('button', { name: 'Request access' })).toBeDisabled();

    await requester.getByPlaceholder('Search apps').fill('jit-demo-production');
    await requester.getByRole('button', { name: 'Apply filters' }).click();
    await expect(requester.getByRole('row').filter({ hasText: 'checkout-api' })).toHaveCount(0);
    await requester.getByRole('row').filter({ hasText: 'jit-demo-production' })
      .getByRole('link', { name: 'Request access' }).click();

    let drawer = requester.getByRole('dialog');
    await expect(drawer).toBeVisible();
    await requester.keyboard.press('Escape');
    await expect(requester.getByRole('heading', { name: 'App directory' })).toBeVisible();
    await requester.getByRole('row').filter({ hasText: 'jit-demo-production' })
      .getByRole('link', { name: 'Request access' }).click();

    drawer = requester.getByRole('dialog');
    await drawer.getByRole('checkbox', { name: /Deploy/ }).check();
    await drawer.getByRole('checkbox', { name: /Operate/ }).check();
    await drawer.getByLabel('Duration').selectOption('180');
    await drawer.getByLabel('Reason').fill('Investigating failed checkout requests in the demo environment.');
    await drawer.getByLabel(/Reference/).fill(reference);
    await expect(drawer.locator('[data-summary-permissions]')).toHaveText('Deploy, Operate');
    await drawer.getByRole('button', { name: 'Request access', exact: true }).click();
    await expect(requester.getByText('Pending approval', { exact: true }).first()).toBeVisible();
    const requestUrl = requester.url();

    await approver.goto('/');
    await approver.getByRole('button', { name: 'Sign in as approver' }).click();
    await approver.getByRole('link', { name: 'Approvals' }).click();
    await expect(approver.getByText('jit-demo-production').first()).toBeVisible();
    await approver.goto(requestUrl);
    await expect(approver.getByText('Permissions to add')).toBeVisible();
    await approver.getByRole('button', { name: 'Approve', exact: true }).click();

    await expect.poll(async () => {
      await requester.goto(requestUrl, { waitUntil: 'domcontentloaded' });
      return requester.getByText('Access active', { exact: true }).count();
    }, { timeout: 20_000 }).toBeGreaterThan(0);
    await expect(requester.locator('[data-expires]').first()).toBeVisible();
    await requester.getByText('Revoke my access', { exact: true }).click();
    await Promise.all([
      requester.waitForResponse((response) => response.request().method() === 'POST' &&
        /\/grants\/\d+\/revoke$/.test(new URL(response.url()).pathname) && response.status() === 303),
      requester.getByRole('button', { name: 'Confirm revocation' }).click(),
    ]);

    await expect.poll(async () => {
      await requester.goto(requestUrl, { waitUntil: 'domcontentloaded' });
      return requester.getByText('Revoked', { exact: true }).count();
    }, { timeout: 20_000 }).toBeGreaterThan(0);

    await approver.goto(`/audit?reference=${reference}`);
    await expect(approver.getByRole('heading', { name: 'Audit', exact: true })).toBeVisible();
    await expect(approver.getByRole('row').filter({ hasText: reference }).first()).toBeVisible();
  } finally {
    await requesterContext.close();
    await approverContext.close();
  }
});
