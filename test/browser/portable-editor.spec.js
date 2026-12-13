const { test, expect } = require('@playwright/test');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { createServer } = require('node:net');
const { resolve } = require('node:path');

test('an owned preview edit preserves the source and survives a concurrent REPL update', async ({ page, request }) => {
  test.setTimeout(45_000);
  const portProbe = createServer();
  portProbe.listen(0, '127.0.0.1');
  await once(portProbe, 'listening');
  const { port } = portProbe.address();
  await new Promise(resolve => portProbe.close(resolve));
  const root = resolve(__dirname, '../..');
  const server = spawn('./bin/ec', ['run', 'examples/org_studio.ec', '--', '--target', 'web', '--port', String(port)], {
    cwd: root, stdio: ['ignore', 'ignore', 'inherit'],
  });
  const exited = once(server, 'exit');
  const url = 'http://127.0.0.1:' + port;
  const repl = async code => {
    const response = await request.post(url + '/repl', { headers: { 'content-type': 'text/plain' }, data: code });
    expect(await response.json()).toMatchObject({ ok: true });
  };
  const packets = [];
  page.on('websocket', ws => ws.on('framereceived', ({ payload }) => packets.push(JSON.parse(payload))));
  try {
    await expect.poll(async () => {
      if (server.exitCode !== null) throw Error('Org Studio exited with ' + server.exitCode);
      return (await request.get(url).catch(() => null))?.status();
    }).toBe(200);
    await page.goto(url);
    await expect.poll(() => packets.length).toBeGreaterThan(0);
    const source = page.locator('textarea').first();
    const heading = page.getByRole('textbox', { name: 'Heading', exact: true }).first();
    const para = page.getByRole('textbox', { name: 'Paragraph', exact: true }).first();
    const original = '* TODO  Before :work:\nFirst paragraph\n' + 'More text\n'.repeat(60);
    await source.fill(original);
    await expect(heading).toHaveText('Before');
    await source.evaluate(el => {
      window.originalField = el;
      el.focus();
      el.setSelectionRange(4, 9);
      el.scrollTop = 48;
    });
    await repl('(gui/swap-state! assoc :save-msg "REPL check")');
    await expect(page.getByText('REPL check', { exact: true })).toBeVisible();
    expect(await source.evaluate(el => [el === window.originalField, el === document.activeElement,
      el.selectionStart, el.selectionEnd, el.scrollTop])).toEqual([true, true, 4, 9, 48]);
    await repl('(do (ec.display.keymap/unbind! :global "ctrl-k") (gui/bind-key! :global "ctrl-j" :palette/toggle))');
    const shortcuts = page.locator('[data-shortcuts]').first();
    await expect(shortcuts).toHaveAttribute('data-shortcuts', /ctrl-j/);
    await expect(page.getByText('Ctrl-J', { exact: true })).toBeVisible();
    await expect(page.getByText('Ctrl-K', { exact: true })).toHaveCount(0);
    await source.press('Control+k');
    await expect(page.locator('#palette-input')).toHaveCount(0);
    await source.press('Control+j');
    const search = page.locator('#palette-input');
    await expect(search).toBeFocused();
    await search.fill('Save Org Document');
    await expect(page.getByText('Save Org Document', { exact: true })).toBeVisible();
    await search.press('Escape');
    await expect(search).toHaveCount(0);
    await expect(source).toBeFocused();
    await heading.fill('Renamed');
    await heading.press('Enter');
    await expect(source).toHaveValue(original.replace('Before', 'Renamed'));
    await para.fill('Discard');
    await para.press('Escape');
    await expect(para).toHaveText('First paragraph');
    await para.fill('Revised');
    await para.press('Control+Enter');
    await expect(source).toHaveValue(/Revised/);
    await heading.fill('Stale');
    await repl('(gui/swap-state! update :src str "Remote change")');
    await expect(source).toHaveValue(/Remote change$/);
    await heading.press('Enter');
    await expect(page.getByText('The document changed.', { exact: false }).first()).toBeVisible();
    await expect(source).toHaveValue(/^\* TODO {2}Renamed :work:/);
    expect(packets.some(p => p.html != null)).toBe(false);
    await page.setViewportSize({ width: 390, height: 844 });
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBe(390);
  } finally {
    server.kill();
    await exited;
  }
});
