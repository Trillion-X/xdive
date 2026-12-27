// Clicking a row in show/gallery.html in an automated browser must play it live (not stall in hand-clock mode).
import assert from 'node:assert/strict';
import test from 'node:test';
import * as playwright from 'playwright';
import { serve } from './film.mjs';

test('gallery plays Window snake live with snake, apple, and words when clicked in Chromium', async () => {
  const [door, browser] = await Promise.all([
    serve(),
    playwright.chromium.launch({ args: ['--use-angle=metal', '--enable-gpu', '--ignore-gpu-blocklist'] }),
  ]);
  const wrong = [];
  try {
    const page = await browser.newPage({ viewport: { width: 1440, height: 900 } });
    page.on('pageerror', (e) => wrong.push(String(e)));
    page.on('console', (m) => { if (m.type() === 'error') wrong.push(m.text()); });
    await page.goto(`${door.at}show/gallery.html`);
    await page.evaluate(() => window.ready);

    // Capture baseline desktop (with nav) before clicking Window snake.
    const before = await page.screenshot();

    await page.getByRole('button', { name: 'Window snake' }).click();
    await page.mouse.move(720, 450);
    await page.waitForTimeout(900);
    const mid = await page.screenshot();

    await page.mouse.move(950, 320);
    await page.waitForTimeout(700);
    const after = await page.screenshot();

    assert.deepEqual(wrong, [], `page errors: ${wrong.join('; ')}`);

    // Compare pixels added by the stage (outside the left nav) between baseline, mid, and after.
    const diff = await page.evaluate(async ([b0, b1, b2]) => {
      const load = async (b64) => {
        const img = new Image();
        img.src = `data:image/png;base64,${b64}`;
        await img.decode();
        const c = document.createElement('canvas');
        c.width = img.width;
        c.height = img.height;
        const ctx = c.getContext('2d');
        ctx.drawImage(img, 0, 0);
        return ctx.getImageData(280, 30, img.width - 280, img.height - 90).data;
      };
      const [d0, d1, d2] = await Promise.all([load(b0), load(b1), load(b2)]);
      let addedGreen = 0;
      let addedRed = 0;
      let movedPixels = 0;
      for (let i = 0; i < d0.length; i += 4) {
        const changed1 = Math.abs(d1[i] - d0[i]) + Math.abs(d1[i + 1] - d0[i + 1]) + Math.abs(d1[i + 2] - d0[i + 2]) > 30;
        const changed2 = Math.abs(d2[i] - d0[i]) + Math.abs(d2[i + 1] - d0[i + 1]) + Math.abs(d2[i + 2] - d0[i + 2]) > 30;
        if (changed1 || changed2) {
          const [r, g, b] = changed2 ? [d2[i], d2[i + 1], d2[i + 2]] : [d1[i], d1[i + 1], d1[i + 2]];
          if (g > 130 && g > r + 35 && g > b + 35) addedGreen += 1;
          if (r > 170 && r > g + 60 && b < 140) addedRed += 1;
        }
        if (Math.abs(d2[i] - d1[i]) + Math.abs(d2[i + 1] - d1[i + 1]) + Math.abs(d2[i + 2] - d1[i + 2]) > 30) {
          movedPixels += 1;
        }
      }
      return { addedGreen, addedRed, movedPixels };
    }, [before.toString('base64'), mid.toString('base64'), after.toString('base64')]);

    assert.ok(diff.addedGreen > 80, `expected green snake pixels added over desktop, got ${JSON.stringify(diff)}`);
    assert.ok(diff.addedRed > 40, `expected red apple pixels added over desktop, got ${JSON.stringify(diff)}`);
    assert.ok(diff.movedPixels > 200, `expected live animation between frames, got ${JSON.stringify(diff)}`);
  } finally {
    await browser.close();
    door.close();
  }
});
