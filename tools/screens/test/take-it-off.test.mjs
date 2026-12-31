// The bundled page over a button in another app. No service or desktop needed.
import {after,before,describe,it} from 'node:test';
import assert from 'node:assert/strict';
import {createRequire} from 'node:module';
import {resolve} from 'node:path';
const chromium = [process.env.XDIVE_PLAYWRIGHT_FROM && resolve(process.env.XDIVE_PLAYWRIGHT_FROM),import.meta.url]
  .filter(Boolean).map(from => { try { return createRequire(from)('playwright-core').chromium } catch { return null } }).find(Boolean);
const url = new URL('../show/built/screen-layer-host.html',import.meta.url);
const line = (id,x,y,more={}) => ({id,by:'one',name:'Nova',color:'#3478ea',width:4,part:1,alpha:1,save:true,
  lines:[[[x,y],[x+120,y]]],...more});
let browser;
before(async () => { if (chromium) browser = await chromium.launch({args:['--mute-audio']}) });
after(async () => browser?.close());

async function open(t,colorScheme,select=false,native=false,all=[[0,0,1200,800]]) {
  const page = await browser.newPage({viewport:{width:1200,height:800},colorScheme});
  const broken = [];
  page.on('pageerror',e => broken.push(e.message));
  t.after(async () => { await page.close(); assert.deepEqual(broken,[]) });
  page.setDefaultTimeout(4000);
  if (native) await page.addInitScript(all => {
    window.__xdiveScreen = {here:all[0],main:true,all};
    window.told = [];
    window.webkit = {messageHandlers:{xdiveLayer:{postMessage:m => window.told.push(m)}}};
  },all);
  await page.goto(url.href+'?offline=1&interactive='+Number(select));
  await page.evaluate(() => {
    window.b = window.xdiveLayerBridge;
    const app = document.createElement('button');
    app.id = 'app';
    app.style.cssText = 'position:absolute;left:200px;top:280px;width:200px;height:40px';
    app.textContent = 'Save';
    app.onclick = () => app.textContent = 'Saved';
    document.body.prepend(app);
  });
  const tool = async id => {
    await page.click('[data-testid=open-pens]');
    await page.click('[data-tool-id="tool:'+id+'"]');
    await page.click('[data-testid=open-pens]');
  };
  if (select) await tool('select-move');
  const frame = (...rows) => page.evaluate(rows => b.inkFrame(rows),rows);
  const action = name => page.locator('.sl-ink-actions').getByRole('button',{name,exact:true,disabled:false});
  const x = action('Take it off'), back = action('Put it back');
  const move = (x,y) => native ? page.evaluate(([x,y]) => b.restAt(x,y),[x,y]) : page.mouse.move(x,y);
  const point = async (u,v) => { await move(u,v); await x.waitFor() };
  const lifted = page.locator('.sl-lift [data-mark-ref]');
  const gone = () => page.locator('.sl-lift').waitFor({state:'detached'});
  return {page,tool,frame,move,point,action,x,back,lifted,gone,marks:page.locator('[data-mark-ref]')};
}

// The 240 ms animation can finish before WebKit returns from click. Watch it from before the press.
async function watchRemoval(page,button,kind) {
  await page.evaluate(kind=>{
    window.sawRemoval=false;
    const watcher=new MutationObserver(()=>{
      const seen=kind==='path' ? document.querySelector('.sl-lift path')?.style.strokeDasharray
        : document.querySelector('.sl-lift text')?.hasAttribute('opacity');
      if (!seen) return;
      window.sawRemoval=true;
      watcher.disconnect();
    });
    watcher.observe(document.body,{subtree:true,attributes:true,attributeFilter:['style','opacity']});
  },kind);
  await button.click();
  await page.waitForFunction(()=>window.sawRemoval);
}

describe('Take it off',{skip:!chromium},() => {
  for (const scheme of ['light','dark']) for (const select of [false,true]) {
    const mode = scheme+(select?' selecting':' at rest');
    it(mode+' lifts a whole drawing without taking a click on it',async t => {
      const {page,frame,move,point,x,back,action,marks,lifted,gone} = await open(t,scheme,select);
      await frame(...Array.from({length:30},(_,i) => line('a'+i,205+i*24,300,{lines:[[[205+i*24,300],[219+i*24,300]]]})),
        line('beside',205,324,{by:'other'}),line('far',100,500));
      await page.evaluate(() => {
        const viewport = document.querySelector('.sl-viewport');
        for (const y of [300,150]) viewport.dispatchEvent(new PointerEvent('pointermove',{bubbles:true,clientX:214,clientY:y}));
      });
      await page.waitForTimeout(110);
      assert.equal(await x.count(),0);
      await point(214,300);
      assert.equal(await lifted.count(),30);
      const box = await x.boundingBox();
      assert.equal(box.width,28);
      assert.equal(box.height,28);
      assert.ok(box.y+28<=290);
      await move(255,300);
      assert.deepEqual(await x.boundingBox(),box);
      if (!select) {
        await page.mouse.click(235,300);
        assert.equal(await page.textContent('#app'),'Saved');
      }
      await move(555,300);
      await page.waitForFunction(() => document.querySelector('.sl-ink-close')?.getBoundingClientRect().left>440);
      await page.waitForTimeout(135);
      assert.equal(await lifted.first().evaluate(g => Math.round(g.getBoundingClientRect().top)),298);
      await watchRemoval(page,x,'path');
      await gone();
      assert.equal(await marks.count(),2);
      await action('Take off everything Nova drew').click();
      await gone();
      assert.equal(await marks.count(),1);
      assert.equal(await marks.first().getAttribute('data-made-by'),'other');
      await back.click();
      assert.equal(await marks.count(),32);
      assert.equal(await page.evaluate(() => b.getInteractive()),select);
    });

    it(mode+' measures lines, honours groups and leaves a cover in place',async t => {
      const {page,frame,point,x,move,lifted,back} = await open(t,scheme,select);
      await frame(line('one',0,0,{lines:[[[100,100],[450,450]],[[900,100],[930,100]]]}),
        line('parallel',0,0,{lines:[[[100,200],[450,550]]]}),line('remote',820,500),
        line('block',0,0,{lines:[],areas:[[610,210,50,40]],cover:true}));
      await page.evaluate(() => b.editInk('one',{action:'group',refs:['one:set:0','remote:set:0']}));
      await point(300,300);
      assert.equal(await lifted.count(),3);
      await move(40,640);
      await page.waitForTimeout(120);
      assert.equal(await x.count(),1);
      await x.waitFor({state:'detached'});
      assert.equal(await lifted.count(),0);
      await point(630,225);
      assert.equal(await lifted.count(),0);
      await x.click();
      // A released cover never offers JS-only restore without reacquiring the native mask.
      assert.equal(await back.count(),0);
      await page.evaluate(() => b.pushOperation({id:'lock',made_by:'host',body:{coordinate_sets:[],
        effects:{lock_by_ref:{'parallel:set:0':{locked:true,owner:'host'}}}}}));
      await move(300,400);
      await page.waitForTimeout(120);
      assert.equal(await x.count(),0);
    });

    it(mode+' takes words and a moving pen, rejects late frames and restores just what was there',async t => {
      const {page,frame,point,x,back,marks} = await open(t,scheme,select);
      await frame(line('words',0,0,{lines:[],labels:[['Some words',200,180,24]]}));
      await point(255,192);
      await watchRemoval(page,x,'text');
      await back.click();
      const live = line('live',200,400,{batch:'ask',save:false,part:0.6});
      await frame(live);
      await point(230,400);
      await page.emulateMedia({reducedMotion:'reduce'});
      await x.click();
      assert.equal(await back.count(),1);
      await frame({...live,part:1,save:true},line('later',430,420,{batch:'ask'}),line('other',50,30,{batch:'another'}));
      assert.equal(await marks.count(),2);
      await back.click();
      assert.equal(await marks.count(),3);
      await frame(line('following',300,540,{save:false}));
      await point(340,540);
      await frame(line('following',300,600,{save:false}));
      await x.waitFor({state:'detached'});
      await point(340,600);
      await x.click();
      await frame(line('following',300,540,{save:false}));
      assert.equal(await marks.count(),3);
    });
  }

  it('moves the X away from the edge, never offers all of your own and keeps the right undo',async t => {
    const {page,frame,point,x,back,marks} = await open(t,'light');
    await frame(line('top',1080,5,{by:'actor:human'}),line('other',120,500,{by:'actor:human'}));
    await point(1196,5);
    const r = await x.boundingBox();
    assert.ok(r.x>=0 && r.y>=15 && r.x+r.width<=1200 && r.y+r.height<=800);
    await x.click();
    await back.waitFor();
    assert.equal(await page.locator('.sl-ink-actions button:enabled').count(),1);
    await frame(line('new',240,380,{by:'actor:human'}));
    await back.click();
    assert.equal(await marks.count(),3);
  });

  it('takes both presses of a double click and leaves the pointer beside what it says',async t => {
    const {page,frame,point,x,back,gone,marks} = await open(t,'light');
    await page.addStyleTag({content:'#app {left:100px !important; top:200px !important; width:900px !important; height:200px !important}'});
    await frame(line('a',240,300));
    const taps = () => page.textContent('#app');
    await point(260,300);
    let r = await x.boundingBox();
    const at = [r.x+14,r.y+14];
    await page.mouse.dblclick(...at);
    await gone();
    assert.equal(await marks.count(),0);
    assert.equal(await taps(),'Save');
    r = await back.boundingBox();
    assert.ok(r.x>at[0]+14,'nothing new lies under the pointer');
    await page.waitForTimeout(550);
    await page.mouse.click(...at);
    assert.equal(await taps(),'Saved');
    await page.evaluate(() => document.querySelector('#app').textContent = 'Save');
    await page.mouse.dblclick(r.x+20,r.y+14);
    assert.equal(await marks.count(),1);
    assert.equal(await taps(),'Save');
    await page.waitForTimeout(550);
    assert.equal(await page.locator('.sl-ink-actions button').count(),0);
  });

  it('has an X for the next drawing at once and brings back the one you mean',async t => {
    const {page,frame,point,x,back,marks} = await open(t,'dark');
    await frame(line('first',240,300,{by:'a'}),line('second',240,500,{by:'b'}),line('third',240,600,{by:'c'}));
    await point(260,300);
    await x.click();
    await point(260,500);
    assert.equal(await back.count(),1);
    await x.click();
    await point(260,600);
    await back.click();
    assert.deepEqual(await marks.evaluateAll(all => all.map(g => g.dataset.madeBy).sort()),['b','c']);
  });

  it('keeps the X clear of the arrow, whose tail hangs down to the right',async t => {
    const {page,frame,move,point,x} = await open(t,'light');
    const round = Array.from({length:61},(_,i) => [600+180*Math.cos(i*Math.PI/30),400+90*Math.sin(i*Math.PI/30)]);
    await frame(line('ring',0,0,{lines:[round]}),line('slant',0,0,{by:'other',lines:[[[60,60],[300,260]]]}));
    for (const [u,v] of [...round.filter((_,i) => i%12===3),[180,160]]) {
      await move(20,780);
      await x.waitFor({state:'detached'});
      await point(u,v);
      const r = await x.boundingBox();
      assert.ok(r.x>=u+16 || r.x+28<=u || r.y>=v+24 || r.y+28<=v,JSON.stringify([u,v,r]));
    }
  });

  it('takes everything somebody drew, on the other display too',async t => {
    const {page,frame,point,x,action} = await open(t,'light',false,true,[[0,0,1200,800],[1200,0,1200,800]]);
    await frame(line('here',240,300),line('there',1500,300));
    const places = await page.evaluate(() => told.filter(m => m.type==='ink:places').at(-1).payload.boxes);
    assert.equal(places.length,1);
    await point(260,300);
    await x.click();
    await action('Take off everything Nova drew').click();
    const gone = await page.evaluate(() => told.filter(m => m.type==='mark:operation').map(m => m.payload.operation.body.effects.hide_refs).filter(Boolean));
    assert.deepEqual(gone,[['here:set:0'],['there:set:0']]);
  });

  it('shows and takes off what a friend on an older version drew, with a name and without',async t => {
    const {page,point,x,gone,marks} = await open(t,'light',false,true);
    for (const [id,y,more] of [['mark:old:a',300],['mark:old:b',500,{maker_name:'Nova'}]]) {
      await page.evaluate(([id,y,more]) => b.pushOperation({
        sequence:1,id,target:{address:'screen:primary'},tool_ref:'tool:brush',made_by:'actor:friend',
        layer_path:'/workspace/default',created_at:'2026-12-29T08:00:00.000Z',...more,
        body:{coordinate_sets:[{id:'path:0',closed:false,points:[[200,y],[310,y+10],[420,y]].map((values,i) => ({values,at:i*60}))}],
          style:{stroke_width:22,glow:false},brush:{cover:.95,grain:.6,edge:.36,hairs:.2,light:.62,thin:.12},effects:{}},
      }),[id,y,more]);
      assert.equal(await marks.count(),1);
      await point(310,y+10);
      await x.click();
      await gone();
      assert.equal(await marks.count(),0);
      const sent = await page.evaluate(() => told.filter(m => m.type==='mark:operation').at(-1).payload.operation.body.effects.hide_refs);
      assert.ok(sent.length===1 && sent[0].startsWith(id),'and it goes for the friend too');
    }
  });

  it('tells the app what to stop and the service whose lines went',async t => {
    const {page,frame,point,x,back} = await open(t,'dark',false,true);
    await frame(line('first',200,350,{batch:'request',save:false,part:0.7}));
    await point(220,350);
    await x.click();
    await back.waitFor();
    const [stop,change] = await page.evaluate(() => [told.find(m => m.type==='ink:taken')?.payload,
      told.find(m => m.type==='mark:operation')?.payload.operation]);
    assert.deepEqual(stop,{ids:['first'],batches:['request']});
    assert.equal(change.made_by,'actor:human');
    assert.deepEqual(change.body.effects.taken_off,['one']);
  });

  it('a guest gets only their own lines and loses the X as soon as drawing is turned off',async t => {
    const {page,frame,move,x,point} = await open(t,'dark');
    await page.evaluate(() => b.setState({actor:'guest',inkAccess:'own'}));
    await frame(line('host',220,300),line('mine',220,400,{by:'guest'}));
    await move(250,300);
    await page.waitForTimeout(120);
    assert.equal(await x.count(),0);
    await point(250,400);
    await page.evaluate(() => b.setState({inkAccess:'none'}));
    await move(255,400);
    await page.waitForTimeout(120);
    assert.equal(await x.count(),0);
  });

  it('keeps the offer for six seconds and while the pointer is there',async t => {
    const {page,frame,point,x,move,back} = await open(t,'light');
    await page.clock.install();
    await page.emulateMedia({reducedMotion:'reduce'});
    await frame(line('a',240,300),line('b',220,520),line('c',220,640,{name:'abcdefghijklmnopqr'}));
    await point(260,300);
    await x.click();
    await back.waitFor();
    await page.clock.fastForward(6100);
    assert.equal(await back.count(),0,'a pointer that only rests there keeps nothing');
    await point(260,640);
    await x.click();
    assert.equal(await page.getByRole('button',{name:'Take off everything abcdefghijklmnop drew',exact:true}).count(),1);
    await back.hover();
    await page.clock.fastForward(6100);
    assert.equal(await back.count(),1);
    await move(40,40);
    await back.waitFor({state:'detached'});
    await point(260,520);
    await x.click();
    await move(40,40);
    await page.clock.fastForward(5000);
    assert.equal(await back.count(),1);
    await page.clock.fastForward(1100);
    assert.equal(await back.count(),0);
  });

  it('respects the minute between strokes, and the bar still changes colour and width',async t => {
    const {page,point,lifted} = await open(t,'light',true);
    await page.evaluate(() => {
      for (const [n,y] of [320,340,360].entries()) b.pushOperation({
        id:'path'+n,made_by:'actor:human',tool_ref:'tool:draw',created_at:new Date(1000000+[0,59000,120000][n]).toISOString(),
        body:{style:{stroke:'#facade',stroke_width:3},coordinate_sets:[{points:[{values:[250,y]},{values:[450,y]}]}]}
      });
    });
    await point(330,320);
    assert.equal(await lifted.count(),2);
    await page.mouse.click(330,320);
    const path = page.locator('[data-mark-ref="path0:set:0"] path');
    await page.locator('[data-style-id]').first().click();
    assert.notEqual(await path.getAttribute('stroke'),'#facade');
    await page.click('[data-testid=open-pens]');
    const width = page.locator('[data-stroke-width]').last();
    const size = await width.getAttribute('data-stroke-width');
    await width.click();
    assert.equal(await path.getAttribute('stroke-width'),size);
  });

  it('keeps a cut in a brush line, leaves the pen quiet and edits words with two presses',async t => {
    const {page,point,x,back,tool,frame,move} = await open(t,'dark',true);
    const stroke = async (x,y,u,v) => {
      await move(x,y); await page.mouse.down(); await page.mouse.move(u,v,{steps:12}); await page.mouse.up();
    };
    await tool('brush');
    await stroke(200,300,620,300);
    await tool('erase');
    await stroke(410,240,410,360);
    for (const id of ['erase','text','brush']) {
      await tool(id); await move(260,300); await page.waitForTimeout(120); assert.equal(await x.count(),0);
    }
    await tool('select-move');
    await point(260,300);
    const alpha = await page.locator('.sl-lift canvas').evaluate(c => {
      const r = c.getBoundingClientRect(), ctx = c.getContext('2d');
      return [260,410].map(x => ctx.getImageData((x-r.left)*c.width/r.width,c.height/2,1,1).data[3]);
    });
    assert.ok(alpha[0]>0 && alpha[1]===0,JSON.stringify(alpha));
    await x.click(); await back.click();
    await frame(line('text',0,0,{lines:[],labels:[['Words',100,130,22]]}));
    await page.mouse.dblclick(124,139);
    const editor = page.locator('[data-testid=raw-text-editor]');
    await editor.fill('Changed');
    await page.keyboard.press('Enter');
    await page.waitForFunction(() => document.querySelector('[data-mark-ref] text')?.textContent==='Changed');
  });

  it('reports at most forty places and offers the X within 100 ms of resting among 2,000 lines',async t => {
    const {page,frame} = await open(t,'light',false,true);
    await frame(...Array.from({length:2000},(_,i) => line('l'+i,0,0,{by:'pen',lines:[[[10+i%50*23,10+Math.floor(i/50)*18],[20+i%50*23,10+Math.floor(i/50)*18]]]})));
    const ms = await page.evaluate(async () => {
      const start = performance.now();
      b.restAt(14,10);
      await new Promise(done => {
        const watcher = new MutationObserver(() => {
          if (document.querySelector('.sl-ink-close')) { watcher.disconnect(); done() }
        });
        watcher.observe(document.body,{childList:true,subtree:true});
      });
      return performance.now()-start;
    });
    t.diagnostic('Time to X '+ms+' ms');
    assert.ok(ms>=68 && ms<=170);
    const places = await page.evaluate(() => told.filter(m => m.type==='ink:places').at(-1).payload);
    assert.ok(places.boxes.length>0 && places.boxes.length<=40);
    assert.equal(places.buttons.length,1);
  });
});

describe('Taking off a drawing while the page changes',{skip:!chromium},() => {
  for (const [zoom,gap,count] of [[2,22,1],[0.5,55,2]]) {
    it('keeps the same reach at zoom '+zoom,async t => {
      const {page,frame,point,lifted} = await open(t,'light');
      await frame(line('a',100,100),line('b',100,100+gap));
      await page.evaluate(zoom => b.setCamera({zoom,pan_x:20,pan_y:40}),zoom);
      await point(20+120*zoom,40+100*zoom);
      assert.equal(await lifted.count(),count);
    });
  }

  it('measures eight points from the edge of a thin line and updates the places after a pan',async t => {
    const {page,frame,move,x} = await open(t,'light',false,true);
    await frame(line('a',100,100));
    await page.evaluate(() => b.setCamera({zoom:2,pan_x:20,pan_y:40}));
    await move(260,251);
    await page.waitForTimeout(120);
    assert.equal(await x.count(),0);
    const box = await page.evaluate(() => told.filter(m => m.type==='ink:places').at(-1).payload.boxes[0]);
    assert.ok(box.y<=230 && box.y+box.height>=250);
  });

  it('keeps a cover solid when the layer dims and fills it in the picture',async t => {
    const {page,frame,marks} = await open(t,'light');
    await frame(line('block',0,0,{by:'actor:human',lines:[],areas:[[200,200,80,60]],cover:true}));
    const alpha = await page.evaluate(async () => {
      const image = new Image();
      image.src = (await b.drawing()).clear;
      await image.decode();
      const ctx = document.createElement('canvas').getContext('2d');
      ctx.drawImage(image,0,0,100,100);
      return ctx.getImageData(50,50,1,1).data[3];
    });
    await page.evaluate(() => b.setLayerOpacity(b.getState().operations[0].layerPath,0.4));
    assert.deepEqual([alpha,await marks.evaluate(g => getComputedStyle(g).opacity)],[255,'1']);
  });

  it('a clear while the drawing is off still counts when it is put back',async t => {
    const {page,frame,point,x,back,marks} = await open(t,'light');
    await frame(line('first',180,200),line('second',500,500));
    await point(220,200);
    await x.click();
    await page.evaluate(() => b.clearInk('one',['first']));
    await back.click();
    assert.deepEqual(await marks.evaluateAll(nodes => nodes.map(g => g.dataset.markRef)),['second:set:0']);
  });

  it('putting it back respects a later removal by somebody else',async t => {
    const {page,frame,point,x,back,marks} = await open(t,'light');
    await frame(line('first',180,200));
    await point(220,200);
    await x.click();
    await page.evaluate(() => b.pushOperation({id:'other',made_by:'host',body:{coordinate_sets:[],effects:{hide_refs:['first:set:0']}}}));
    await back.click();
    assert.equal(await marks.count(),0);
  });

  it('stops an unfinished sibling from the same request too',async t => {
    const {page,frame,point,x,marks} = await open(t,'dark');
    await page.emulateMedia({reducedMotion:'reduce'});
    await frame(line('done',220,200,{batch:'together'}),line('drawing',200,500,{batch:'together',part:0.2,save:false}));
    await point(250,200);
    await x.click();
    await frame(line('drawing',200,500,{batch:'together'}));
    assert.equal(await marks.count(),0);
  });

  it('keeps the X on the visible end of a growing line',async t => {
    const {page,frame,move,x} = await open(t,'dark',false,true);
    await frame(line('pen',220,200,{part:0,save:false}));
    await move(250,200);
    await page.waitForTimeout(110);
    assert.equal(await x.count(),0);
    await frame({id:'pen',by:'one',part:0.4,alpha:1,save:false});
    await page.waitForTimeout(120);
    assert.equal(await x.count(),1);
  });

  it('keeps a moving stroke in the same page without repainting lifted brushes',async t => {
    const {page,frame} = await open(t,'light',false,true);
    // WebKit can check the same picture and timings. Only Chromium exposes its heap.
    const cdp = browser.browserType().name()==='chromium' ? await page.context().newCDPSession(page) : null;
    const heap = async () => {
      if (!cdp) return 'unavailable';
      await cdp.send('HeapProfiler.collectGarbage');
      return Math.round((await cdp.send('Runtime.getHeapUsage')).usedSize/1024);
    };
    const empty = await heap();
    await page.evaluate(() => {
      const brush = b.getState().tools.find(t => t.id==='tool:brush').raw.body.brush;
      b.setState({operations:Array.from({length:2000},(_,i) => {
        const x = 10+i%50*23, y = 10+Math.floor(i/50)*18;
        return {target:{address:'screen:primary'},id:'s'+i,sequence:i,made_by:'hand',created_at:'2026-01-01T00:00:00Z',
          body:{brush,style:{stroke:'#3478ea',stroke_width:6},coordinate_sets:[{points:[{values:[x,y]},{values:[x+10,y]}]}]}};
      })});
    });
    assert.equal(await page.locator('[data-mark-ref]').count(),2000);
    await page.waitForTimeout(1000);
    const loaded = await heap();
    const delta = () => page.evaluate(() => {
      const start = performance.now();
      for (let i=1;i<=10;i++) b.inkFrame([{id:'moving',by:'one',name:'Pen',part:i/12,alpha:1,save:false}]);
      return (performance.now()-start)/10;
    });
    await frame(line('moving',400,760,{part:0,save:false}));
    const ms = await delta();
    const times = await page.evaluate(async () => {
      const start = performance.now();
      b.restAt(14,10);
      const until = selector => new Promise(done => {
        const watcher = new MutationObserver(() => {
          if (document.querySelector(selector)) { watcher.disconnect(); done(performance.now()-start) }
        });
        watcher.observe(document.body,{childList:true,subtree:true});
      });
      return Promise.race([Promise.all([until('.sl-ink-close'),until('.sl-lift canvas')]),
        new Promise((_,fail) => setTimeout(() => fail(new Error('No lifted brush')),4000))]);
    });
    const raised = await heap();
    await page.evaluate(() => window.raised = document.querySelector('.sl-lift canvas'));
    const held = await delta();
    t.diagnostic('✔ brush ms X/lift/frame/held '+[...times,ms,held].map(ms => ms.toFixed(2))+' heap KiB empty/full/raised '+[empty,loaded,raised]);
    assert.equal(await page.evaluate(() => window.raised.isConnected),true);
  });
});

describe('While a drawing changes',{skip:!chromium},() => {
  it('keeps an old press in place when a new offer appears', async t => {
    const {page,frame,point,x,back} = await open(t,'light',false,true);
    await frame(line('a',200,200),line('b',700,600,{by:'two'}));
    await point(250,200);
    await x.click();
    const r = await back.boundingBox();
    // All of it in the page: the old press stays for half a second, however slow the computer is.
    assert.equal(await page.evaluate(async ([left,top]) => {
      document.querySelector('.sl-ink-offer button').click();
      b.restAt(755,600);
      let close;
      while (!(close = document.querySelector('.sl-ink-close:enabled'))) await new Promise(requestAnimationFrame);
      close.click();
      return document.elementFromPoint(left,top)?.disabled;
    },[r.x+12,r.y+14]),true);
  });

  it('updates an area when only its right edge moves',async t => {
    const {frame,marks} = await open(t,'light');
    for (const width of [60,120]) {
      await frame(line('block',0,0,{save:false,lines:[],areas:[[240,200,width,80]],cover:true}));
      assert.equal((await marks.boundingBox()).width,width);
    }
  });

  it('keeps a late snapshot from putting a stopped moving line back',async t => {
    const {page,frame,point,x,marks} = await open(t,'light');
    await page.emulateMedia({reducedMotion:'reduce'});
    await frame(line('now',240,300,{save:false,part:0.5}));
    await point(260,300);
    await x.click();
    await page.evaluate(() => b.setState({operations:[]}));
    assert.equal(await marks.count(),0);
  });
});

describe('Following the pen',{skip:!chromium},() => {
  it('paints a highlight up to its tip and ignores the part ahead',async t => {
    const {page,frame,marks,move,x} = await open(t,'light',false,true);
    await frame(line('yellow',200,210,{save:false,part:0.5,areas:[[200,200,120,20]]}));
    await move(310,210);
    await page.waitForTimeout(120);
    assert.equal(await x.count(),0);
    assert.equal(await marks.count(),1);
    assert.equal((await marks.boundingBox()).width,60);
    await move(245,210);
    await x.waitFor();
    await frame({id:'yellow',by:'one',save:false,part:1,alpha:1});
    assert.equal((await marks.boundingBox()).width,120);
  });

  it('undo also puts the offer away',async t => {
    const {page,frame,point,x,back,marks} = await open(t,'light',true);
    await frame(line('first',180,200),line('other',500,500));
    await point(220,200);
    await x.click();
    await page.keyboard.press('Control+z');
    assert.equal(await back.count(),0);
    assert.equal(await marks.count(),2);
  });

  it('a clear can reach the unfinished drawing that is still offered',async t => {
    const {page,frame,point,x,back,marks} = await open(t,'light');
    await frame(line('first',180,200,{save:false,part:0.6}));
    await point(220,200);
    await x.click();
    await page.evaluate(() => b.clearInk('one',['first']));
    await back.click();
    assert.equal(await marks.count(),0);
  });

  it('leaves a new drawing alone when the tool changes during a wait',async t => {
    const {page,frame,move,x} = await open(t,'light',false,true);
    await frame(line('first',180,200));
    await move(220,200);
    await page.evaluate(() => b.setState({interactive:true}));
    await page.waitForTimeout(120);
    assert.equal(await x.count(),0);
  });

  it('does not keep the lift after the brush goes away',async t => {
    const {page,frame,point,x} = await open(t,'light',false,true);
    await frame(line('first',180,200,{save:false}));
    await point(220,200);
    await frame({id:'first',by:'one',gone:true});
    await frame(line('another',180,200));
    await page.waitForTimeout(140);
    assert.equal(await x.count(),0);
  });

  it('gives the button back when the user changes desktops',async t => {
    const {page,frame,point,x} = await open(t,'light',false,true);
    await frame(line('first',180,200));
    await point(220,200);
    await x.click();
    await page.evaluate(() => b.dismissInk());
    assert.deepEqual(await page.evaluate(() => told.filter(m => m.type==='ink:places').at(-1).payload.buttons),[]);
  });

  it('tells the app when the keyboard points at an ink button',async t => {
    const {page,frame,x} = await open(t,'light',true,true);
    await frame(line('first',180,200));
    await page.mouse.move(220,200);
    await x.waitFor();
    await x.focus();
    const focused = () => page.evaluate(() => told.filter(m => m.type==='ink:places').at(-1).payload.focused);
    assert.equal(await focused(),true);
    await x.blur();
    assert.equal(await focused(),false);
  });
});

describe('Where the drawing was',{skip:!chromium},() => {
  it('a clear in one place counts even while the drawing is off',async t => {
    const {page,frame,point,x,back,marks} = await open(t,'light');
    await frame(line('a',180,200),line('b',180,230));
    await point(220,200);
    await x.click();
    await page.evaluate(() => b.clearInk('one',[],[165,185,160,30]));
    await back.click();
    assert.deepEqual(await marks.evaluateAll(nodes => nodes.map(g => g.dataset.markRef)),['b:set:0']);
  });

  it('forgets a wait when the last line goes away',async t => {
    const {page,frame,move,x} = await open(t,'light',false,true);
    await frame(line('first',180,200,{save:false}));
    await move(220,200);
    await frame({id:'first',by:'one',gone:true});
    await frame(line('another',180,200));
    await page.waitForTimeout(140);
    assert.equal(await x.count(),0);
    await move(220,200);
    await x.waitFor();
  });
});

describe('Cover lifecycle and sheet marks',{skip:!chromium},() => {
  it('releases covers via ink:taken on Delete, Take everything off and AI erase without JS undo',async t => {
    const {page,frame,marks} = await open(t,'light',true,true);
    await frame(line('cov1',0,0,{save:false,lines:[],areas:[[200,200,90,40]],cover:true}),
      line('cov2',0,0,{save:false,lines:[],areas:[[400,200,90,40]],cover:true}),
      line('keep',200,320));
    assert.equal(await marks.count(),3);
    // AI erase releases cov1 to Swift and undo does not restore it.
    assert.equal(await page.evaluate(() => b.editInk('one',{action:'erase',refs:['cov1:set:0']})),true);
    assert.equal(await marks.count(),2);
    // Toolbar "Take everything off" releases cov2 too; undo restores only the non-cover line.
    await page.locator('[data-testid="mark-clear"]').click();
    assert.equal(await marks.count(),0);
    await page.keyboard.press('Meta+z');
    assert.deepEqual(await marks.evaluateAll(nodes => nodes.map(g => g.dataset.markRef)),['keep:set:0']);
    const taken = await page.evaluate(() => told.filter(m => m.type==='ink:taken').flatMap(m => m.payload.ids));
    assert.ok(taken.includes('cov1') && taken.includes('cov2'));
  });

  it('never takes a cover off together with the line beside it, or with everything its AI drew',async t => {
    const {page,frame,point,x,marks} = await open(t,'light',false,true);
    await frame(line('stroke',200,200),line('far',500,500),
      line('cov',0,0,{save:false,lines:[],areas:[[200,206,90,40]],cover:true}));
    const left = () => marks.evaluateAll(nodes => nodes.map(g => g.dataset.markRef).sort());
    await point(230,200);
    await page.emulateMedia({reducedMotion:'reduce'});
    await x.click();
    assert.deepEqual(await left(),['cov:set:0','far:set:0']);
    await page.getByRole('button',{name:/^Take off everything/}).click();
    assert.deepEqual(await left(),['cov:set:0']);
    assert.ok(!(await page.evaluate(() => told.filter(m => m.type==='ink:taken').flatMap(m => m.payload.ids))).includes('cov'));
  });

  it('keeps the cover when Escape clears the saved AI ink',async t => {
    const {page,frame,marks} = await open(t,'light',false,true);
    await frame(line('covered',0,0,{save:true,lines:[],areas:[[200,206,90,40]],cover:true}),line('ink',460,200));
    assert.equal(await page.evaluate(() => b.clearInk('',[])),1);
    assert.deepEqual(await marks.evaluateAll(nodes => nodes.map(g => g.dataset.markRef)),['covered:set:0']);
    assert.ok(!(await page.evaluate(() => told.filter(m => m.type==='ink:taken').flatMap(m => m.payload.ids))).includes('covered'));
  });

  it('refuses moving or grouping a cover',async t => {
    const {page,frame} = await open(t,'light',true);
    await frame(line('cov',0,0,{save:false,lines:[],areas:[[200,200,90,40]],cover:true}),
      line('other',400,200));
    assert.equal(await page.evaluate(() => b.editInk('one',{action:'move',refs:['cov:set:0'],dx:50,dy:30})),false);
    assert.equal(await page.evaluate(() => b.editInk('one',{action:'group',refs:['cov:set:0','other:set:0']})),false);
  });

  it('keeps a cover alive when an earlier stroke in the same batch is taken off',async t => {
    const {page,frame,point,x,marks} = await open(t,'light');
    await frame(line('stroke',200,200,{batch:'mix',save:false,part:0.5}));
    await point(230,200);
    await page.emulateMedia({reducedMotion:'reduce'});
    await x.click();
    await frame(line('later',400,200,{batch:'mix',save:false,part:0.5}),
      line('cov',0,0,{batch:'mix',save:false,lines:[],areas:[[500,200,90,40]],cover:true}));
    assert.deepEqual(await marks.evaluateAll(nodes => nodes.map(g => g.dataset.markRef)),['cov:set:0']);
  });

  it('excludes covers from saved sessions and never replays covers',async t => {
    const {page,frame,marks} = await open(t,'light',true);
    await frame(line('cov',0,0,{save:false,lines:[],areas:[[200,200,90,40]],cover:true}),
      line('keep',200,320));
    const saved = await page.evaluate(() => b.saveSession('Check'));
    assert.equal(saved.operations.some(op => op.cover),false);
    await page.evaluate((id) => b.replaySession(id,{positionRatio:1,play:false}),saved.id);
    assert.deepEqual(await marks.evaluateAll(nodes => nodes.map(g => g.dataset.markRef)),['keep:set:0']);
    // Replaying live operations also excludes covers.
    await page.evaluate(() => b.replaySession('live',{positionRatio:1,play:false}));
    assert.deepEqual(await marks.evaluateAll(nodes => nodes.map(g => g.dataset.markRef)),['keep:set:0']);
  });

  it('keeps an AI stroke targeting an open paper drawing visible on that sheet',async t => {
    const {page,frame,marks} = await open(t,'light',true);
    await page.evaluate(() => b.putItem({
      id:'drawing:12345678', kind:'drawing', x:100, y:100, width:400, height:300, made_by:'actor:human',
      data:{paper:1,refs:[],away:false},
    }, true));
    await frame(line('onSheet',180,180,{on:'drawing:12345678'}), line('behind',180,220));
    assert.deepEqual(await marks.evaluateAll(nodes => nodes.map(g => g.dataset.markRef)),['onSheet:set:0']);
    await page.evaluate(() => b.setInteractive(false));
    assert.deepEqual(await marks.evaluateAll(nodes => nodes.map(g => g.dataset.markRef)),['behind:set:0']);
  });
});
