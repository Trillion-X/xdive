// The editor lies over a real button. Only the little controls get a click.
const { chromium } = require('playwright');
const assert = require('node:assert/strict');
const { pathToFileURL } = require('node:url');
const url = pathToFileURL('tools/screens/show/built/screen-layer-host.html');
(async () => {
  const browser = await chromium.launch({headless:true, args:['--mute-audio']});
  try {
    for (const colorScheme of ['light','dark']) {
      const page = await browser.newPage({viewport:{width:900,height:600},colorScheme});
      page.setDefaultTimeout(1800);
      await page.goto(url.href+'?offline=1&interactive=0');
      await page.evaluate(() => {
        const app = document.createElement('button');
        app.style.cssText = 'position:absolute;left:200px;top:280px;width:240px;height:40px';
        app.id = 'app';
        app.textContent = 'Save';
        app.onclick = () => app.textContent = 'Saved';
        document.body.prepend(app);
        window.bridge = window.xdiveLayerBridge;
        window.line = {id:'line',by:'one',name:'Blue',color:'#3478ea',width:5,lines:[[[150,300],[550,300]]],part:1,alpha:1,save:true};
        bridge.inkFrame([line]);
      });
      const hover = (x=320,y=300) => page.mouse.move(x,y);
      const action = name => page.locator('.sl-ink-actions').getByRole('button',{name,exact:true});
      const marks = page.locator('[data-mark-ref]');
      const count = async n => assert.equal(await marks.count(),n);
      await hover();
      await action('Remove').waitFor();
      await page.mouse.click(320,300);
      assert.equal(await page.locator('#app').textContent(),'Saved');
      await hover(330);
      await action('Remove').click();
      await count(0);
      await page.evaluate(()=>bridge.inkFrame([{...line,id:'two',by:'two',lines:[[[30,40],[90,40]]]}]));
      await action('Undo').click();
      await count(2);
      await hover();
      await action('Hide layer').click();
      await count(1);
      await action('Undo').click();
      await count(2);
      assert.equal(await page.evaluate(()=>bridge.getInteractive()),false);
      await hover(322);
      await action('Edit').click();
      assert.equal(await page.evaluate(()=>bridge.getInteractive()),true);
      assert.equal(await page.locator('.sl-mark-selected').count(),1);
      await page.evaluate(()=>bridge.setInteractive(false));
      await hover(320);
      await action('Remove').waitFor();
      await page.evaluate(()=>bridge.clearInk('one',['line']));
      await action('Remove').waitFor({state:'detached'});
      await page.evaluate(()=>bridge.inkFrame([{...line,id:'cross',lines:[[[300,260],[360,320]],[[300,320],[360,260]]]}]));
      await hover(333,293);
      await action('Remove').click();
      await count(1);
      await action('Undo').click();
      await count(3);
      // A live target leaves the pointer. Its buttons must not stay above an unrelated app.
      await page.evaluate(()=>bridge.inkFrame([{...line,id:'live',save:false,lines:[[[400,410],[610,410]]]}]));
      await hover(455,410);
      await action('Remove').waitFor();
      await page.evaluate(()=>bridge.inkFrame([{...line,id:'live',save:false,lines:[[[400,510],[610,510]]]}]));
      await action('Remove').waitFor({state:'detached'});
      await hover(455,510);
      await action('Remove').waitFor();
      await page.evaluate(()=>bridge.inkFrame([{id:'live',by:'one',alpha:0,part:1,save:false}]));
      await action('Remove').waitFor({state:'detached'});
      await page.close();
      console.log('resting',colorScheme,'ok');
    }
  } finally { await browser.close() }
})().catch(error=>{console.error(error);process.exitCode=1});
