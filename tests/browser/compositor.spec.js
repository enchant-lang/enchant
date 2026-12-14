const { test, expect } = require('@playwright/test');
const { execFileSync } = require('node:child_process');
const { resolve } = require('node:path');

test('the compositor viewer renders accessible Loom controls and returns their Enchant actions', async ({ page }) => {
  const root = resolve(__dirname, '../..');
  const { html, css, frame, flat } = JSON.parse(execFileSync('./bin/ec',
    ['-p', 'apps/enchantos/ecwm/src', '-p', 'apps/enchantos/ecinit/src', 'run', 'tests/browser/compositor_fixture.ec'], { cwd: root, encoding: 'utf8' }));
  const sent = [];
  await page.route('http://bridge.test/**', route => {
    const path = new URL(route.request().url()).pathname;
    if (path === '/ecwm/ui.css') return route.fulfill({ contentType: 'text/css', body: css });
    if (path === '/') return route.fulfill({ contentType: 'text/html', body: html });
    return route.fulfill({ status: 204 });
  });
  await page.routeWebSocket('ws://bridge.test:6080/**', socket => {
    socket.onMessage(message => {
      sent.push(message);
      if (message === 'SHELL [:toggle-shader :glass?]') socket.send(JSON.stringify(flat));
    });
    socket.send(JSON.stringify(frame));
  });
  await page.goto('http://bridge.test/');
  for (const layer of frame.layers) {
    const body = page.frameLocator('iframe[title="Compositor ' + layer.id + '"]').locator('body');
    await expect(body.getByRole('button').first()).toBeVisible();
    await expect.poll(() => body.evaluate(el => [...el.querySelectorAll('button')].every(button => {
      const r = button.getBoundingClientRect();
      return r.bottom <= el.ownerDocument.defaultView.innerHeight && r.top >= 0;
    }))).toBe(true);
  }
  const bar = page.frameLocator('iframe[title="Compositor bar"]');
  await bar.getByRole('button', { name: 'Apps', exact: true }).click();
  await expect.poll(() => sent).toContain('SHELL [:ws :apps]');
  const controls = page.frameLocator('iframe[title="Compositor control"]');
  const glass = controls.getByRole('button', { name: 'Glass', exact: true });
  await glass.click();
  await expect(glass).toHaveAttribute('aria-pressed', 'false');
  await expect(glass).toBeFocused();
  await expect(controls.locator('[data-part="shell-panel"]')).toHaveCSS('backdrop-filter', 'blur(0px)');
});
