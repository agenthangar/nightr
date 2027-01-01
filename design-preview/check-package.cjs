const assert = require('node:assert/strict');

module.exports = async function checkPackage(page, base, capture) {
  const response = await page.goto(base + '/package.html');
  assert.equal(response.status(), 200);
  const next = page.locator('#next');
  const output = () => page.locator('#result').innerText();
  const scenario = page.locator('#scenario');
  await capture(page.locator('main'), 'package-ready');
  for (const owner of ['direct', 'brew']) {
    await page.selectOption('#owner', owner);
    for (const action of ['update', 'reinstall', 'uninstall']) {
      await page.selectOption('#action', action);
      await scenario.selectOption('ready');
      assert.equal(await page.locator('#command').innerText(), '$ nightr ' + action);
      const approve = async () => {
        await next.click();
        if (action === 'uninstall') {
          assert.match(await output(), /credentials will be kept.*y\/N/);
          await next.click();
        }
        assert.match(await output(), /Password:/);
        assert.equal(await page.locator('input').count(), 0);
      };
      await approve();
      await page.click('#cancel');
      assert.match(await output(), /Cancelled.*Protection is still on/);
      await page.click('#reset');
      await approve();
      await next.click();
      assert(!(await page.locator('#cancel').isVisible()));
      if (action !== 'uninstall' && owner === 'brew') await page.click('#stop');
      await next.click();
      if (action === 'uninstall') {
        assert.match(await output(), /Nightr removed.*credentials kept/);
      } else {
        assert((await output()).includes(action === 'update' ? '0.1.6' : '0.1.5'));
        assert.match(await output(), owner === 'brew' ? /Stop was saved/ : /Protection resumed/);
      }
      for (const blocked of ['conflict', 'absent', 'denied', 'power']) {
        await scenario.selectOption(blocked);
        if (blocked === 'denied' || blocked === 'power') { await approve(); await next.click(); }
        assert(!(await next.isVisible()));
        assert.match(await output(), {conflict:/Nothing changed/, absent:/install/i, denied:/Approval denied/, power:/still installed/}[blocked]);
      }
    }
  }
  const prior = page.viewportSize();
  await page.setViewportSize({width:375, height:800});
  await scenario.selectOption('ready');
  await next.click();
  assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  await capture(page.locator('main'), 'package-confirm-narrow');
  await page.setViewportSize(prior);
  console.log('Package proposal: both owners, approval, cancellation, Stop and blocked scenarios passed.');
};
