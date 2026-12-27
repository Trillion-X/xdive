// Offline renderer benchmark. Timing begins inside the page after the native pen arrives.
const { chromium } = require('playwright');
const assert = require('node:assert/strict');
const { pathToFileURL } = require('node:url');
const path = require('node:path');
(async () => {
  const browser = await chromium.launch({headless:true,args:['--mute-audio']});
  try {
    const page = await browser.newPage({viewport:{width:1280,height:800}});
    const url = pathToFileURL(path.resolve('tools/screens/show/built/screen-layer-host.html'));
    await page.goto(url.href+'?offline=1&interactive=0');
    const result = await page.evaluate(async () => {
      const frame = () => new Promise(resolve=>requestAnimationFrame(resolve));
      const ink = rows=>window.xdiveLayerBridge.inkFrame(rows);
      const strokes = Array.from({length:500},(_,i)=>({
        by:'blue', id:'line'+i, name:'Blue', color:'#3478ea', width:3, alpha:1, save:true, part:1,
        lines:[Array.from({length:32},(_,n)=>[16+(i%25)*50+n,20+Math.floor(i/25)*38+Math.sin(n/4)*12])],
      }));
      await frame();
      const start = performance.now();
      ink([strokes[0]]);
      const element = document.querySelector('g[data-mark-ref] path');
      if (!element || element.getBoundingClientRect().width<25) throw Error('No ink');
      const ready = performance.now();
      await frame();
      const paint = performance.now();
      ink(strokes.slice(1));
      const path = document.querySelectorAll('g[data-mark-ref]');
      ink([{...strokes[0],id:'pen',save:false,part:0}]);
      const begin = await frame();
      let end;
      for (let n=1;n<=120;n++) {
        ink([{id:'pen',by:'blue',alpha:1,save:false,part:n/120}]);
        end=await frame();
      }
      ink([{id:'pen',by:'blue',gone:true}]);
      return {count:path.length, firstLayoutMs:ready-start, nextFrameMs:paint-start, fps:120000/(end-begin)};
    });
    assert.equal(result.count,500);
    await page.waitForTimeout(1500);
    const session=await browser.newBrowserCDPSession();
    const rendererCPU=async()=> (await session.send('SystemInfo.getProcessInfo')).processInfo
      .filter(p=>p.type==='renderer').reduce((total,p)=>total+p.cpuTime,0);
    const pageSession=await page.context().newCDPSession(page);
    await pageSession.send('Performance.enable');
    const scriptTime=async()=> (await pageSession.send('Performance.getMetrics')).metrics
      .find(metric=>metric.name==='ScriptDuration').value;
    const script=await scriptTime();
    const start=await rendererCPU();
    await page.waitForTimeout(3000);
    console.log(JSON.stringify({...result,idleSeconds:3,idlePageScriptMs:1000*(await scriptTime()-script),idleRendererCPUPercent:100*(await rendererCPU()-start)/3}));
  } finally {await browser.close()}
})().catch(e=>{console.error(e);process.exitCode=1});
