// Real pointer input on the bundled page. Two pages stand in for two displays.
import {after,before,describe,it} from 'node:test';
import assert from 'node:assert/strict';
import {createRequire} from 'node:module';
import {resolve} from 'node:path';
const chromium = [process.env.XDIVE_PLAYWRIGHT_FROM && resolve(process.env.XDIVE_PLAYWRIGHT_FROM),import.meta.url]
  .filter(Boolean).map(from => { try { return createRequire(from)('playwright-core').chromium } catch { return null } }).find(Boolean);
const url = new URL('../show/built/screen-layer-host.html',import.meta.url);
let browser;
before(async () => { if (chromium) browser = await chromium.launch({args:['--mute-audio']}) });
after(async () => browser?.close());
const line = (id,x=200,y=200,extra={}) => ({id,by:'one',name:'Pen',color:'#3478ea',width:4,part:1,alpha:1,save:true,
  lines:[[[x,y],[x+120,y]]],...extra});

async function open(t,screen,interactive=false) {
  const page = await browser.newPage({viewport:{width:1200,height:800}});
  const errors = [];
  page.on('pageerror',e=>errors.push(e.message));
  t.after(async()=>{await page.close();assert.deepEqual(errors,[])});
  page.setDefaultTimeout(3000);
  if (screen) await page.addInitScript(screen=>{
    window.__xdiveScreen=screen;
    window.told=[];
    window.webkit={messageHandlers:{xdiveLayer:{postMessage:m=>told.push(m)}}};
  },screen);
  await page.goto(url.href+'?offline=1&interactive='+Number(interactive));
  await page.evaluate(()=>{window.b=window.xdiveLayerBridge});
  const frame=(...rows)=>page.evaluate(rows=>b.inkFrame(rows),rows);
  const read=()=>page.evaluate(()=>b.editInk('reader',{action:'read'}));
  const count=()=>page.evaluate(()=>b.getState().operations.length);
  const lift=async(x=240,y=200)=>{
    await page.mouse.move(x,y);
    await page.waitForSelector('.sl-ink-close');
  };
  const pull=async(x,y,u,v)=>{
    await page.mouse.move(x,y); await page.mouse.down(); await page.mouse.move(u,v,{steps:5});
    await page.waitForTimeout(100); await page.mouse.up();
  };
  return {page,frame,read,count,lift,pull};
}

describe('In your hand',{skip:!chromium},()=>{
  it('holds the spot under the pointer at zoom, and keeps the drawing apart after landing',async t=>{
    const {page,frame,read,count,lift,pull}=await open(t);
    await frame(line('a'),line('b',200,212),line('c',410,260));
    await page.evaluate(()=>b.setCamera({pan_x:20,pan_y:-40,zoom:2}));
    await lift(500,360);
    assert.equal(await page.evaluate(()=>getComputedStyle(document.body).cursor),'grab');
    await pull(500,360,900,460);
    let rows=await read();
    assert.deepEqual(rows.map(r=>r.box.slice(0,2)),[[400,250],[400,262],[410,260]]);
    assert.equal(await count(),4);
    assert.ok(rows[0].group && rows[0].group===rows[1].group && rows[0].group!==rows[2].group);
    assert.equal(await page.locator('.sl-ink-close').count(),1);
    await pull(900,460,700,360);
    rows=await read();
    assert.deepEqual(rows.map(r=>r.box.slice(0,2)),[[300,200],[300,212],[410,260]]);
  });

  for(const reducedMotion of ['reduce','no-preference']) it('hides the X and respects motion set to '+reducedMotion,async t=>{
    const {page,frame,lift}=await open(t);
    await page.emulateMedia({reducedMotion});
    await frame(line('a'));
    await lift();
    await page.mouse.down();
    await page.mouse.move(360,260,{steps:6});
    const during=await page.evaluate(()=>{
      const lift=document.querySelector('.sl-lift');
      return [document.querySelectorAll('.sl-ink-close').length,getComputedStyle(document.body).cursor,
        lift.style.getPropertyValue('--rise'),parseFloat(lift.style.rotate)];
    });
    assert.deepEqual(during.slice(0,3),[0,'grabbing','-6px']);
    assert.equal(during[3]>0 && during[3]<=5,reducedMotion!=='reduce');
    await page.waitForTimeout(180);
    assert.equal(await page.locator('.sl-lift').evaluate(l=>parseFloat(l.style.rotate)),0);
    await page.mouse.up();
  });

  it('keeps short clicks, double clicks, controls and the wheel with the page',async t=>{
    const {page,frame,count,lift,pull}=await open(t);
    await frame(line('a'));
    await page.evaluate(()=>{
      window.clicks=[];
      for(const kind of ['click','dblclick','contextmenu','wheel']) document.addEventListener(kind,e=>{
        clicks.push(kind); e.preventDefault();
      });
    });
    await lift();
    await pull(240,200,243,200);
    await page.mouse.dblclick(240,200);
    await page.mouse.click(240,200,{button:'right'});
    await page.mouse.wheel(0,50);
    await page.waitForFunction(()=>clicks.includes('wheel'));
    const events=await page.evaluate(()=>clicks);
    assert.deepEqual(events.filter(k=>k!=='dblclick'),['click','click','click','contextmenu','wheel']);
    assert.ok(events.includes('dblclick'));
    await page.evaluate(()=>{
      const button=document.createElement('button');
      button.style.cssText='position:fixed;left:190px;top:180px;width:150px;height:40px';
      document.body.prepend(button);
    });
    await pull(235,200,305,200);
    assert.equal(await count(),1);
    assert.equal(await page.evaluate(()=>document.body.classList.contains('sl-can-take')),false);
  });

  for(const [kind,extra] of [['stuck',{follows:true}],['drawing',{part:0.6,save:false}]]) {
    it('leaves the X and no hand for a '+kind+' mark in the drawing',async t=>{
      const {page,frame,count,lift,pull}=await open(t);
      await frame(line('a'),line('b',200,210,extra));
      await lift();
      assert.equal(await page.evaluate(()=>document.body.classList.contains('sl-can-take')),false);
      await pull(240,200,280,240);
      assert.equal(await count(),2);
    });
  }

  it('Escape puts back a drawing while the pen is away',async t=>{
    const {page,frame,read}=await open(t);
    await frame(line('a'));
    await page.evaluate(()=>{
      b.pullInk('down',240,200,0); b.pullInk('move',340,240,200);
    });
    assert.equal(await page.locator('.sl-lift.is-held').count(),1);
    await page.keyboard.press('Escape');
    assert.equal(await page.locator('.sl-lift.is-held').count(),0);
    await page.evaluate(()=>b.pullInk('up',340,240,600));
    assert.deepEqual((await read())[0].box.slice(0,2),[200,200]);
  });

  it('redoes the only step with the pen away',async t=>{
    const {page,frame,read,pull,lift}=await open(t);
    await frame(line('a'));
    await pull(240,200,290,240);
    await page.keyboard.press('Meta+z');
    assert.deepEqual((await read())[0].box.slice(0,2),[200,200]);
    await lift();
    await page.keyboard.press('Meta+Shift+z');
    assert.deepEqual((await read())[0].box.slice(0,2),[250,240]);
  });

  it('does not take a cover with a nearby line',async t=>{
    const {page,frame,read,pull}=await open(t);
    await frame(line('a'),line('cover',200,210,{cover:true}));
    await pull(240,200,290,240);
    assert.deepEqual((await read()).map(row=>row.box.slice(0,2)),[[250,240],[200,210]]);
  });

  it('keeps a passing mark and gives a guest only their own lines',async t=>{
    const {page,frame,read,pull}=await open(t);
    await page.evaluate(()=>b.setState({actor:'one',inkAccess:'own'}));
    await frame(line('a',200,200,{save:false}),line('b',600,200,{by:'other'}));
    await pull(640,200,660,200);
    await pull(240,200,300,240);
    await frame({id:'a',by:'one',gone:true});
    await page.evaluate(()=>b.setState({inkAccess:'all'}));
    assert.deepEqual((await read()).map(r=>r.box.slice(0,2)),[[260,240],[600,200]]);
  });

  it('carries the grain and leaves the same rub on another brush line',async t=>{
    const {page,lift,pull}=await open(t);
    await page.evaluate(()=>{
      const brush=b.getState().tools.find(t=>t.id==='tool:brush').raw.body.brush;
      const make=(id,points,rubs=false)=>b.pushOperation({id,made_by:'one',tool_ref:'tool:brush',
        body:{brush:rubs ? b.getState().tools.find(t=>t.id==='tool:erase').raw.body.brush : brush,rubs,style:{stroke:'#336699',stroke_width:24},coordinate_sets:[{points:points.map((values,at)=>({values,at:at*100}))}]}});
      make('a',[[200,200],[400,200]]);
      make('b',[[200,350],[400,350]]);
      make('rub',[[300,120],[300,410]],true);
    });
    const picture=()=>page.locator('.sl-lift canvas').evaluate(c=>c.toDataURL());
    await lift();
    const before=await picture();
    await pull(240,200,277,252);
    assert.deepEqual(await page.evaluate(()=>b.editInk('reader',{action:'read'})[0].box.slice(0,2)),[237,252]);
    assert.equal(await picture(),before);
    await lift(240,350);
    await page.waitForSelector('.sl-lift [data-mark-ref="b:set:0"]',{state:"attached"});
    assert.equal(await page.locator('.sl-lift canvas').evaluate(c=>c.getContext('2d').getImageData(c.width/2,c.height/2,1,1).data[3]),0);
  });

  it('shows the pull on both displays and lands in shared points',async t=>{
    const all=[[0,0,1200,800],[1200,0,1200,800]];
    const left=await open(t,{all,here:all[0],main:true}),right=await open(t,{all,here:all[1],main:false});
    for (const host of [left,right]) await host.frame(line('across',1060,200));
    await left.page.evaluate(()=>{b.restAt(1100,200)});
    await left.page.waitForSelector('.sl-ink-close');
    const relay=async()=>right.page.evaluate(messages=>{
      for(const {type,payload} of messages) {
        if(type==='ink:carry') b.carryInk(payload);
        if(type==='mark:operation') b.pushOperation(payload.operation);
      }
    },await left.page.evaluate(()=>told.splice(0)));
    await left.page.evaluate(()=>{b.pullInk('down',1100,200,0);b.pullInk('move',1200,200,200)});
    await relay();
    for (const [host,x] of [[left,1160],[right,-40]]) {
      const grip=await host.page.locator('.sl-lift [data-mark-ref]').evaluate(g=>new DOMPoint(1100,200).matrixTransform(g.getScreenCTM()).x);
      assert.ok(Math.abs(grip-x-40)<1,JSON.stringify({grip,x}));
    }
    await left.page.evaluate(()=>b.pullInk('up',1300,200,600));
    await relay();
    assert.deepEqual((await right.read())[0].box.slice(0,2),[1260,200]);
    await right.page.evaluate(()=>{b.pullInk('down',100,200,0);b.pullInk('up',150,230,300)});
    assert.deepEqual((await right.read())[0].box.slice(0,2),[1310,230]);
  });
});

describe('Size, angle and speed',{skip:!chromium},()=>{
  async function select(page) {
    await page.click('[data-testid=open-pens]');
    await page.click('[data-tool-id="tool:select-move"]');
    await page.click('[data-testid=open-pens]');
  }

  const gesture=(page,scale,rotation)=>page.evaluate(([scale,rotation])=>{
    for (const type of ['gesturestart','gesturechange','gestureend']) {
      window.dispatchEvent(Object.assign(new Event(type,{cancelable:true}),{scale,rotation}));
    }
  },[scale,rotation]);

  it('turns and grows about the pointer, and undoes the whole gesture in one step',async t=>{
    const {page,frame,lift,read,count}=await open(t,null,true);
    await select(page);
    await frame(line('pen',200,200,{ink:{width:4},labels:[['Start',220,240,14,100,40],['2',200,160,13,24,24,'step']]}));
    await lift();
    const before=await read();
    await gesture(page,2,90);
    assert.equal(await count(),2);
    const rows=await read();
    assert.deepEqual(rows[0].box,[240,120,1,241]);
    assert.equal(rows[0].width,8);
    assert.deepEqual(rows[1].box.slice(2),[80,200]);
    assert.deepEqual(rows[2].box.slice(2),[48,48]);
    assert.equal(await page.locator('.sl-pen-edge path').first().getAttribute('transform'),'translate(0 2.5)');
    assert.equal(await page.locator('.sl-pen-edge path').first().getAttribute('stroke-width'),'7');
    assert.equal(await page.locator('[data-mark-ref] text').count(),2);
    await page.keyboard.press('Meta+z');
    assert.deepEqual(await read(),before);
  });

  it('turns without a transition when Reduce Motion is on',async t=>{
    const {page,frame,lift}=await open(t);
    await page.emulateMedia({reducedMotion:'reduce'});
    await frame(line('a'));
    await lift();
    await page.evaluate(()=>{
      b.turnInk('start',1,0); b.turnInk('change',1,30);
    });
    assert.equal(await page.locator('.sl-lift.is-held').evaluate(node=>getComputedStyle(node).transitionDuration),'0s');
  });

  it('names the handle, lets arrows size and turn, and Escape cancels the preview',async t=>{
    const {page,frame,read}=await open(t,null,true);
    await select(page);
    await frame(line('a'));
    await page.mouse.click(240,200);
    const handle=page.getByRole('button',{name:'Make it bigger or turn it'});
    await handle.focus();
    assert.equal(await handle.evaluate(node=>node===document.activeElement),true);
    await page.keyboard.press('ArrowUp');
    await page.keyboard.press('ArrowRight');
    assert.deepEqual(await page.locator('.sl-lift.is-held').evaluate(lift=>[Number(lift.style.scale),lift.style.rotate]),[1.1,'15deg']);
    await page.keyboard.press('Escape');
    assert.equal(await page.locator('.sl-lift.is-held').count(),0);
    assert.equal(await handle.evaluate(node=>node===document.activeElement),true);
    assert.equal((await read())[0].width,4);
    await page.keyboard.press('ArrowUp');
    await page.keyboard.press('ArrowRight');
    await page.keyboard.press('Enter');
    assert.equal((await read())[0].width,4.4);
    assert.ok((await read())[0].box[3]>30);
  });

  it('draws back in the size and angle of the picture it was given, once',async t=>{
    const {page,frame,read,lift}=await open(t,null,true);
    await select(page);
    await page.evaluate(()=>b.setState({actor:'one'}));
    await frame(line('first'));
    await page.locator('[data-testid=paper-button]').click();
    const first=await page.evaluate(()=>b.drawing());
    assert.ok(first?.id);
    const giveToAI = id => page.evaluate(id => b.given(id,{id:'other',name:'Other',face:''}),id);
    await giveToAI(first.id);
    const oldPose=await page.evaluate(id=>b.getState().items.find(item=>item.id===id).data.picture_pose,first.id);
    await lift();
    await gesture(page,2,90);
    await frame(line('reply',200,200,{by:'other',on:first.id,lines:[[[200,200],[230,200]]]}));
    let reply=(await read()).find(row=>row.ref==='reply:set:0');
    assert.deepEqual([reply.box,reply.width],[[240,120,1,61],8]);
    const next=await page.evaluate(()=>b.drawing());
    assert.equal(next.id,first.id);
    await giveToAI(next.id);
    await frame(line('late-reply',200,200,{by:'other',on:first.id,picture_pose:oldPose,lines:[[[200,200],[230,200]]]}));
    reply=(await read()).find(row=>row.ref==='late-reply:set:0');
    assert.deepEqual([reply.box,reply.width],[[240,120,1,61],8]);
    await frame(line('new-reply',245,170,{by:'other',on:next.id,lines:[[[245,170],[275,170]]]}));
    reply=(await read()).find(row=>row.ref==='new-reply:set:0');
    assert.deepEqual([reply.box,reply.width],[[245,170,31,1],4]);
  });

  it('gives the whole stroke when it crosses the edge of the sheet',async t=>{
    const {page,frame,pull}=await open(t,null,true);
    await page.evaluate(()=>b.setState({actor:'one'}));
    await frame(line('a',850,300));
    await page.locator('[data-testid=paper-button]').click();
    await select(page);
    await pull(900,300,1110,300);
    const result=await page.evaluate(async()=>{
      const {place,picture}=await b.drawing();
      const image=new Image();
      image.src=picture;
      await image.decode();
      const canvas=Object.assign(document.createElement('canvas'),{width:image.width,height:image.height});
      const ctx=canvas.getContext('2d');
      ctx.drawImage(image,0,0);
      return {right:place.x+place.width,pixel:[...ctx.getImageData(1175-place.x,300-place.y,1,1).data]};
    });
    assert.ok(result.right>1180);
    assert.ok(result.pixel[0]<130 && result.pixel[2]>190);
  });

  it('snaps within three degrees and limits the whole size to a fifth through five times',async t=>{
    const {page,frame,lift,read}=await open(t);
    await frame(line('a'));
    await lift();
    await gesture(page,10,2);
    assert.deepEqual((await read())[0].box,[40,200,601,1]);
    await gesture(page,2,0);
    assert.equal((await read())[0].width,20);
    await gesture(page,0.01,-3);
    assert.deepEqual((await read())[0].box,[232,200,25,1]);
    await gesture(page,1,4);
    assert.ok((await read())[0].box[3]>2);
  });

  it('moves the whole drawing with Select and provides a mouse handle after a click',async t=>{
    const {page,frame,pull,read}=await open(t,null,true);
    await select(page);
    await frame(line('a'),line('b',200,222));
    await pull(240,200,320,240);
    assert.deepEqual((await read()).map(r=>r.box.slice(0,2)),[[280,240],[280,262]]);
    await page.mouse.click(320,240);
    const rect=await page.locator('.sl-ink-actions .sl-item-resize').boundingBox();
    assert.ok(rect && rect.x>=400 && rect.y>=262);
    await pull(rect.x+9,rect.y+9,rect.x+109,rect.y+35);
    const rows=await read();
    assert.ok(rows[0].width>6 && rows[1].width===rows[0].width);
    await page.keyboard.press('Meta+z');
    assert.deepEqual((await read()).map(r=>r.width),[4,4]);
  });

  it('borrows the hand with Command and gives the pen back',async t=>{
    const {page,frame,pull,lift,read,count}=await open(t,null,true);
    await frame(line('a'),line('b',200,220));
    await page.keyboard.down('Meta');
    await lift();
    await pull(240,200,320,240);
    await page.keyboard.up('Meta');
    assert.deepEqual((await read()).map(r=>r.box.slice(0,2)),[[280,240],[280,260]]);
    await pull(550,340,700,370);
    assert.equal(await count(),4);
    assert.equal((await read()).length,3);
  });

  for(const speed of [1199,1200]) it('releases at '+speed+' points per second toward the edge',async t=>{
    const {page,frame,lift,read,count}=await open(t);
    await frame(line('a',800,250));
    await lift(840,250);
    const flying=await page.evaluate(speed=>{
      b.pullInk('down',840,250,0);
      b.pullInk('move',920,250,120);
      b.pullInk('up',920+speed*0.08,250,200);
      return !!document.querySelector('.sl-lift.is-held');
    },speed);
    if (speed<1200) {
      assert.equal(await count(),2);
      assert.equal((await read()).length,1);
      return;
    }
    const undo=page.getByRole('button',{name:'Put it back'});
    assert.ok(flying);
    await undo.waitFor();
    assert.equal((await read()).length,0);
    const r=await undo.boundingBox();
    assert.equal(Math.round(r.x+r.width),1188);
    await undo.click();
    assert.deepEqual((await read())[0].box.slice(0,2),[800,250]);
  });

  it('does not throw through a seam or after a pause',async t=>{
    const all=[[0,0,1200,800],[1200,0,1200,800]];
    const {page,frame,count}=await open(t,{all,main:true,here:all[0]});
    await frame(line('a',800,250));
    await page.evaluate(()=>{
      b.pullInk('down',840,250,0);b.pullInk('up',1020,250,80);
      b.pullInk('down',1020,250,100);b.pullInk('move',1180,250,180);b.pullInk('up',1180,250,280);
    });
    assert.equal(await count(),3);
    assert.equal(await page.locator('[data-mark-ref]').count(),1);
  });

  it('moves one picture for 2,000 brush lines',async t=>{
    const {page,lift,count}=await open(t,null,true);
    await select(page);
    await page.evaluate(()=>{
      const brush=b.getState().tools.find(t=>t.id==='tool:brush').raw.body.brush;
      b.setState({operations:Array.from({length:2000},(_,i)=>{
        const x=10+i%50*23,y=10+Math.floor(i/50)*18;
        return {target:{address:'screen:primary'},id:'s'+i,sequence:i,made_by:'hand',created_at:'2026-01-01T00:00:00Z',
          body:{brush,style:{stroke:'#3478ea',stroke_width:6},coordinate_sets:[{points:[{values:[x,y]},{values:[x+10,y]}]}]}};
      })});
    });
    await lift(240,190);
    await page.waitForSelector('.sl-lift canvas');
    assert.equal(await page.locator('.sl-lift [data-mark-ref]').count(),2000);
    await page.mouse.down();
    await page.mouse.move(245,190);
    const result=await page.evaluate(async()=>{
      const picture=document.querySelector('.sl-lift canvas'),view=document.querySelector('.sl-viewport');
      let paints=0;
      const proto=CanvasRenderingContext2D.prototype,orig=proto.putImageData;
      proto.putImageData=function(...args){paints++;return orig.apply(this,args)};
      const times=[];
      for(let i=0;i<60;i++){
        await new Promise(requestAnimationFrame);
        const start=performance.now();
        view.dispatchEvent(new PointerEvent('pointermove',{pointerId:1,bubbles:true,clientX:246+i,clientY:190,buttons:1}));
        times.push(performance.now()-start);
      }
      proto.putImageData=orig;
      times.sort((a,b)=>a-b);
      return {same:picture===document.querySelector('.sl-lift canvas'),paints,mean:times.reduce((a,b)=>a+b)/60,p95:times[56],max:times[59]};
    });
    t.diagnostic(JSON.stringify(result));
    assert.ok(result.same && !result.paints && result.max<4);
    await page.mouse.up();
    assert.equal(await count(),2001);
  });
});

it('offers undo on the display the drawing flew off',{skip:!chromium},async t=>{
  const all=[[0,0,1200,800],[1200,0,1200,800]];
  const left=await open(t,{all,here:all[0],main:true}),right=await open(t,{all,here:all[1],main:false});
  for(const host of [left,right])await host.frame(line('a',1080,200),line('other',400,400));
  const relay=async(from,to)=>to.page.evaluate(messages=>{
    for(const {type,payload} of messages) {
      if(type==='ink:carry') b.carryInk(payload);
      if(type==='mark:operation') b.pushOperation(payload.operation);
    }
  },await from.page.evaluate(()=>told.splice(0)));
  await left.page.evaluate(()=>{
    b.pullInk('down',1110,200,0);
    b.pullInk('move',1860,200,200);
    b.pullInk('up',2130,200,280);
  });
  await left.page.waitForFunction(()=>told.some(m=>m.type==='ink:carry' && m.payload.offer));
  await relay(left,right);
  const back=right.page.getByRole('button',{name:'Put it back'});
  const r=await back.boundingBox();
  assert.equal(Math.round(r.x+r.width),1188);
  await back.click();
  await relay(right,left);
  assert.equal((await left.read()).length,2);
});
