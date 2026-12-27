// Run with node and Playwright against the bundled, offline editor. No desktop or daemon.
const { chromium } = require('playwright');
const assert = require('node:assert/strict');
const { pathToFileURL } = require('node:url');
const path = require('node:path');
const pageURL = pathToFileURL(path.resolve('tools/screens/show/built/screen-layer-host.html'));
const ring = (x, y, radius) => Array.from({length: 121}, (_, i) =>
  [x + radius * Math.cos(i * Math.PI / 60), y + radius * Math.sin(i * Math.PI / 60)]);
const ink = (id, points, color = '#3478ea') => ({id, by:'pen-a', name:'Blue', color, width:5, lines:[points], part:1, alpha:1, save:true});
const scene = [
  ink('left', ring(310,300,128)), ink('right',ring(810,300,128),'#e07537'),
  ink('cord', Array.from({length:301},(_,i)=>[438+i*244/300+7*Math.sin(i*.28),300+15*Math.sin(Math.PI*i/300)+10*Math.cos(i*.28)]),'#9561da'),
  ...['🙂','😊','😀','You','speak','I','listen','We','connect'].map((text,i)=>({
    ...ink('word'+i,[],i%2?'#3478ea':'#e07537'), lines:[], labels:[[text,...[[271,247],[770,247],[524,160],[245,339],[300,339],[768,339],[784,339],[490,359],[536,359]][i],i<3?76:26]]
  }))
];
(async () => {
  const browser = await chromium.launch({headless:true, args:['--mute-audio']});
  try {
    for (const mode of ['light','dark','together','hand']) {
      const page = await browser.newPage({viewport:{width:1120,height:620},colorScheme:mode==='dark'?'dark':'light'});
      const errors = [];
      page.on('pageerror', e=>errors.push(e.message));
      await page.goto(pageURL.href+'?offline=1&interactive=1');
      await page.addStyleTag({content:'body {background:'+(mode==='dark'?'#191b21':'#faf9f6')+' !important}'});
      const face = await page.evaluate(()=>{
        const canvas = document.createElement('canvas');
        canvas.width = canvas.height = 64;
        const pen = canvas.getContext('2d');
        pen.font = '54px sans-serif';
        pen.fillText('🙂', 3, 51);
        const face = canvas.toDataURL();
        window.xdiveLayerBridge.setMakers({others:true,by:{},people:[
          {id:'pen-a',name:'Blue',isYou:false,face,shown:true,makers:['pen-a']}
        ]});
        return face;
      });
      const frame = updates=>page.evaluate(rows=>window.xdiveLayerBridge.inkFrame(rows),updates);
      const snap = async name=>{
        if (process.env.PICTURES && ['light','dark'].includes(mode))
          await page.screenshot({path:path.join(process.env.PICTURES,mode+'-'+name+'.png')});
      };
      const by = name=>page.locator('[data-mark-ref^="'+name+':set:"]');
      const click = id=>page.locator('[data-testid="'+id+'"]').first().click({timeout:2000});
      const tool = async id=>{await click('open-pens'); await page.locator('[data-tool-id="tool:'+id+'"]').click({timeout:2000})};
      const drag = async (x,y,u,v)=>{
        await page.mouse.move(x,y); await page.mouse.down(); await page.mouse.move(u,v,{steps:10}); await page.mouse.up();
      };
      const edit = (action, more = {}) => page.evaluate(args => window.xdiveLayerBridge.editInk('pen-a', args), {action,...more});
      if(mode==='hand') {
        await drag(190,490,920,490);
        const [line] = await edit('read');
        assert.ok(line.by !== 'pen-a' && line.ref);
        assert.equal(await edit('move',{refs:[line.ref],dx:8,dy:5}),true);
        assert.equal((await edit('read'))[0].box[0],line.box[0]+8);
        assert.equal(await edit('undo'),true);
        assert.equal((await edit('read'))[0].box[0],line.box[0]);
      }
      await frame([{...scene[0],part:.65,save:false}]);
      await snap('1-drawing');
      await frame(scene);
      assert.equal(await page.locator('[data-made-by="pen-a"][data-mark-ref]').count(),12);
      await tool('select-move');
      await page.mouse.click(182,300);
      assert.equal(await by('left').getAttribute('class'),'sl-mark-selected');
      await page.mouse.move(181,300);
      await page.locator('.sl-ink-actions').waitFor({timeout:1500});
      await snap('2-picked');
      const menu = await page.locator('.sl-ink-actions').boundingBox();
      assert.ok(menu.x + menu.width <= 182 || menu.y + menu.height <= 172);
      await page.mouse.move(182,300); await page.mouse.down();
      if(mode==='together') await frame([{...ink('other',ring(560,490,32)),by:'pen-b',name:'Gold'}]);
      await page.mouse.move(155,300,{steps:8}); await page.mouse.up();
      assert.ok((await by('left').boundingBox()).x<160);
      const line = by('left').locator('path').last();
      const before = await line.getAttribute('stroke');
      await page.locator('[data-style-id]').first().click();
      assert.notEqual(await line.getAttribute('stroke'),before);
      await page.mouse.move(60,50);
      await snap('3-moved');
      await tool('erase'); await drag(249,348,267,348);
      assert.equal(await by('word3').count(),0);
      await page.keyboard.press('Meta+z');
      assert.equal(await by('word3').count(),1);
      const layer = await by('left').getAttribute('data-layer-path');
      assert.equal(await edit('canDraw',{layer}),true);
      assert.equal(await edit('canDraw'),true);
      assert.equal(await edit('canDraw',{layer:'unknown'}),false);
      await page.mouse.move(155,300);
      await page.getByRole('button',{name:'Hide layer',exact:true}).click({timeout:1500});
      assert.equal(await by('left').count(),0);
      assert.equal(await edit('canDraw',{layer}),false);
      assert.equal(await edit('canDraw'),false);
      assert.ok(await page.evaluate(()=>window.xdiveLayerBridge.whose().some(item=>item.by==='pen-a')));
      if(mode==='together') assert.equal(await by('other').count(),1);
      assert.ok(!(await edit('read')).some(p=>p.by==='pen-a'));
      await click('open-more'); await click('open-layers');
      assert.ok((await page.locator('[data-testid=layers-list]').innerText()).includes('Blue'));
      assert.equal(await page.locator('.sl-layer-face').getAttribute('src'),face);
      await snap('4-hidden');
      await click('layers-hide-all');
      await frame([{...scene[0],id:'pointer',by:'new',save:false}]);
      assert.equal(await page.locator('[data-mark-ref]').count(),0);
      await frame([{id:'pointer',by:'new',gone:true}]);
      await click('layers-view-all');
      await click('open-more'); await click('open-more');

      assert.equal(await by('left').count(),1);
      const refs=['left:set:0','right:set:0'];
      const rightBefore=(await by('right').boundingBox()).x;
      assert.equal(await edit('group',{refs}),true);
      assert.equal(await edit('move',{refs:refs.slice(0,1),dx:4,dy:0}),true);
      assert.equal((await by('right').boundingBox()).x,rightBefore+4);
      assert.equal(await edit('undo'),true);
      assert.equal(await edit('change',{refs:['word4:set:0'],content:'sing'}),true);
      assert.equal(await by('word4').textContent(),'sing');
      assert.equal(await edit('undo'),true);
      assert.equal(await by('word4').textContent(),'speak');
      await click('mark-clear');
      assert.equal(await page.locator('[data-mark-ref]').count(),0);
      await snap('5-removed');
      await frame([{...scene[0],id:'take-off'}]);
      await page.mouse.move(182,300);
      await page.getByRole('button',{name:'Take it off',exact:true}).click({timeout:1500});
      assert.equal(await by('take-off').count(),0);
      await page.keyboard.press('Meta+z');
      assert.equal(await by('take-off').count(),1);
      await page.evaluate(()=>window.xdiveLayerBridge.clearInk('pen-a',['take-off']));
      assert.equal(await by('take-off').count(),0);
      await frame([{...scene[0],id:'temp',save:false}]);
      await frame([{id:'temp',by:'pen-a',part:1,alpha:0,gone:true}]);
      assert.equal(await by('temp').count(),0);
      await frame([{...scene[0],id:'covered',save:false,alpha:0}]);
      assert.equal(await by('covered').count(),0);
      for(const action of ['note','face','picture','sticker']) {
        const id=await edit(action,{x:30,y:40,content:'Hi',src:face,sticker_id:'y2k-soap-bubble'});
        assert.equal(typeof id,'string');
        assert.equal(await edit('undo'),true);
        assert.equal(await page.locator('.sl-item-card').count(),0);
      }
      assert.deepEqual(errors,[]);
      console.log(mode,'ok');
      await page.close();
    }
  } finally { await browser.close() }
})().catch(error=>{console.error(error);process.exitCode=1});
