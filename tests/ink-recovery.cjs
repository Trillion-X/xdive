const {chromium} = require('playwright');
const assert = require('node:assert/strict');
const {pathToFileURL} = require('node:url');
const url = pathToFileURL('tools/screens/show/built/screen-layer-host.html');
(async () => {
  const browser = await chromium.launch({headless:true,args:['--mute-audio']});
  try {
    const page = await browser.newPage();
    await page.goto(url.href+'?offline=1&interactive=0');
    const result = await page.evaluate(() => {
      const b = window.xdiveLayerBridge;
      const line = {id:'pair',by:'a',name:'Pen',color:'#ff8800',width:4,lines:[[[50,50],[100,100]],[[100,50],[50,100]]],part:1,alpha:1,save:true};
      b.inkFrame([line,{...line,id:'second',by:'b',lines:[[[200,200],[350,200]]]}]);
      const edit = (action,more={}) => b.editInk('b',{action,...more});
      edit('erase',{refs:['pair:set:0']});
      const erased = edit('read').map(p=>p.ref);
      edit('undo');
      b.toggleLayer('/workspace/pen/a');
      return {erased,save:b.unsaved()};
    });
    await page.reload();
    const after = await page.evaluate(save=>{
      const b = window.xdiveLayerBridge;
      b.save(save);
      return b.editInk('b',{action:'read'}).map(p=>p.ref);
    },result.save);
    assert.deepEqual({erased:result.erased,after},{erased:['second:set:0'],after:['second:set:0']});
    console.log('two pens, compound erase and hidden layer on reload ok');
  } finally { await browser.close() }
})().catch(error=>{console.error(error);process.exitCode=1});
