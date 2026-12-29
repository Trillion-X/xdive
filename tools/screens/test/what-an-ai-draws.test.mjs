// Check the pixels of the bundled page, including the picture it gives away.
import {after,before,describe,it} from 'node:test';
import assert from 'node:assert/strict';
import {createRequire} from 'node:module';
import {resolve} from 'node:path';
const chromium = [process.env.XDIVE_PLAYWRIGHT_FROM && resolve(process.env.XDIVE_PLAYWRIGHT_FROM),import.meta.url]
  .filter(Boolean).map(from => { try { return createRequire(from)('playwright-core').chromium } catch { return null } }).find(Boolean);
const url = new URL('../show/built/screen-layer-host.html',import.meta.url);
const photo = new URL('../../../place-stickers-and-gifs-on-a-layer/read-data/stickers/unhinged-meme-stickers/meme-goofy-chihuahua.webp',url);
const pen = {by:'actor:human',name:'Pen',color:'#d45025',ink:{},alpha:1,part:1,save:true,lines:[]};
const shaft = [[60,100],[260,100]], head = [[237,78],[260,100],[237,122]];
const arrow = {...pen,id:'arrow',lines:[shaft,head]};
const labels = [['2',48,88,13,24,24,'step'],['Send the message',300,84,14,170,32]];
let browser;
before(async () => { if (chromium) browser = await chromium.launch({args:['--mute-audio']}) });
after(async () => browser?.close());

async function open(t,scheme='light') {
  const page = await browser.newPage({viewport:{width:640,height:400},colorScheme:scheme});
  const errors = [];
  page.on('pageerror',e => errors.push(e.message));
  t.after(async () => { await page.close(); assert.deepEqual(errors,[]) });
  page.setDefaultTimeout(3000);
  await page.goto(url.href+'?offline=1&interactive=0');
  await page.evaluate(() => { window.b = window.xdiveLayerBridge });
  const frame = (...rows) => page.evaluate(rows => b.inkFrame(rows),rows);
  // Both engines can read their own screenshots without a PNG dependency.
  const pixels = async (check, picture=false) => {
    const png = picture ? null : 'data:image/png;base64,'+(await page.screenshot()).toString('base64');
    await page.evaluate(async png => {
      const given = png ? null : await b.drawing();
      const image = new Image();
      image.src = png ?? given.clear;
      await image.decode();
      const canvas = document.createElement('canvas');
      canvas.width=image.width; canvas.height=image.height;
      const ctx = canvas.getContext('2d');
      ctx.drawImage(image,0,0);
      const data = ctx.getImageData(0,0,image.width,image.height).data;
      const {x=0,y=0,width=image.width} = given?.place ?? {};
      const scale = image.width/width;
      window.at = (u,v) => {
        const i = 4*(Math.floor((v-y)*scale)*image.width+Math.floor((u-x)*scale));
        return Array.from(data.slice(i,i+4));
      };
      window.count = (x,y,w,h,match) => {
        let n=0;
        for (let u=x;u<x+w;u++) for (let v=y;v<y+h;v++) if (match(...at(u,v))) n++;
        return n;
      };
    },png);
    return page.evaluate(check);
  };
  return {page,frame,pixels};
}

describe('What an AI draws',{skip:!chromium},() => {
  it('shows a ring on its own colour and keeps its pen when reloaded',async t => {
    const {page,frame,pixels} = await open(t);
    await page.evaluate(() => document.body.style.setProperty('background','#d45025','important'));
    await frame({...pen,id:'ring',lines:[Array.from({length:121},(_,i) => [160+80*Math.cos(i*Math.PI/60),120+40*Math.sin(i*Math.PI/60)])]});
    assert.ok(await pixels(() => count(70,70,180,100,(r,g,b) => g>160 && b>160))>500);
    await page.evaluate(() => b.setState({operations:b.getState().operations.map(op => op.raw)}));
    assert.equal(await page.locator('[data-mark-ref] path[fill="#d45025"]').count(),1);
    assert.deepEqual(await page.evaluate(() => b.getState().operations[0].body.raw.ink),{});
  });

  it('keeps the shaft unbroken under its head and puts the next pen on top',async t => {
    const {frame,pixels} = await open(t);
    await frame(arrow,{...pen,id:'next',lines:[[[150,50],[150,150]]],color:'#123456'});
    assert.deepEqual(await pixels(() => [count(230,100,30,1,(r,g,b) => r>175 && g<140 && b<115),at(147,100)[1]>165,at(150,100)[0]<50]),[30,true,true]);
  });

  it('breathes, thins only at the real ends and stops exactly at the moving tip',async t => {
    const {page,frame,pixels} = await open(t);
    await frame({...pen,id:'live',ink:{width:16},lines:[[[60,100],[560,100]]],save:false,part:0.5});
    const widths = () => Array.from({length:51},(_,i) => count(60+i*10,80,1,40,(r,g,b) => r>180 && g<130 && b<100));
    const first = await pixels(widths);
    assert.ok(first[25]>12 && first[26]===0);
    await page.evaluate(() => b.inkFrame([{id:'live',by:'actor:human',alpha:1,part:1,save:false}]));
    const last = await pixels(widths);
    assert.deepEqual(first.slice(0,24),last.slice(0,24));
    assert.ok(last[0]<12 && last[50]<12 && Math.min(...last.slice(3,-3))>=12);
    assert.ok(Math.max(...last.slice(3,-3))-Math.min(...last.slice(3,-3))>=2);
  });

  it('finishes the whole mark when saving between tip updates',async t => {
    const {frame,pixels,page}=await open(t);
    await frame({...arrow,labels,part:0.25,save:false});
    const end=()=>pixels(()=>[at(200,100)[1]<115,at(237,78)[1]<115]);
    assert.deepEqual(await end(),[false,false]);
    await frame({...arrow,labels});
    assert.deepEqual(await end(),[true,true]);
    assert.equal(await page.locator('[data-mark-ref]').last().evaluate(g=>getComputedStyle(g).opacity),'1');
  });

  for (const scheme of ['light','dark']) it('fits readable words on a photo in '+scheme,async t => {
    const {page,frame,pixels} = await open(t,scheme);
    await page.evaluate(async src => {
      const image = new Image();
      image.src=src; await image.decode();
      image.style.cssText='position:absolute;width:1100px;top:-490px;left:-150px';
      document.body.prepend(image);
    },photo.href);
    await frame({...pen,id:'words',labels:[labels[1],['one\ntwo\nthree\nfour\nfive',40,180,14,100,82]]});
    const boxes = await page.evaluate(() => b.editInk('actor:human',{action:'read'}).map(r => r.box));
    assert.deepEqual(boxes,[[300,84,170,32],[40,180,100,82]]);
    const [white,black] = await pixels(() => [count(310,90,150,20,(r,g,b) => r>215 && g>215 && b>215),count(310,90,150,20,(r,g,b) => r<70 && g<70 && b<70)]);
    assert.ok(scheme==='light' ? white>1800 && black>80 : black>1800 && white>80);
    assert.equal(await page.locator('[data-mark-ref] feDropShadow').count(),4);
    assert.doesNotMatch(await page.locator('[data-mark-ref]').last().textContent(),/five/);
  });

  it('centres a contrasting number on both light and dark dots',async t => {
    const {frame,pixels,page} = await open(t);
    await frame({...pen,id:'dark',color:'#173053',labels:[labels[0]]},{...pen,id:'light',color:'#ffc107',labels:[['3',148,88,13,24,24,'step']]});
    assert.deepEqual(await page.evaluate(() => b.editInk('actor:human',{action:'read'}).map(r=>r.box)),[[48,88,24,24],[148,88,24,24]]);
    assert.deepEqual(await pixels(() => [at(53,100)[0]<40,at(153,100)[0]>220,count(55,94,10,12,r=>r>190)>8,count(155,94,10,12,r=>r<80)>8]),[true,true,true,true]);
  });

  for (const scheme of ['light','dark']) it('covers immediately in '+scheme+' and follows appearance changes',async t => {
    const {page,frame,pixels} = await open(t,scheme);
    await frame({...pen,id:'cover',areas:[[50,80,180,40],[280,80,20,15]],cover:true,part:0,alpha:0.05,save:false},
      {...pen,id:'highlight',areas:[[50,180,180,40]]});
    await page.evaluate(() => b.setLayerOpacity(b.getState().operations[0].layerPath,0.25));
    for (const mode of [scheme,scheme==='light'?'dark':'light']) {
      await page.emulateMedia({colorScheme:mode});
      const [fill,icon,corner,high] = await pixels(() => [at(62,90),count(132,92,16,16,r=>Math.abs(r-at(62,90)[0])>20),at(50,80),at(50,180)]);
      assert.deepEqual(fill,mode==='light'?[220,220,225,255]:[58,58,64,255]);
      assert.ok(icon>12 && corner[0]===255 && high[1]===255);
    }
    assert.equal(await page.locator('[data-mark-ref] path').count(),1);
  });

  it('gives away the edge, card, number, rounded highlight and solid cover',async t => {
    const {frame,pixels} = await open(t);
    await frame({...arrow,labels},{...pen,id:'cover',areas:[[50,160,180,40]],cover:true},{...pen,id:'high',areas:[[50,250,180,40]]});
    assert.deepEqual(await pixels(() => [at(120,102)[1]>160,at(455,100)[3]===255,at(53,100)[3]===255,
      at(60,180)[0]===220,at(50,160)[3]<20,at(50,250)[3]===0,at(65,260)[3]>60],true),Array(7).fill(true));
  });

  it('lifts by the card edge or dot, runs the edge back with the ink and puts it back',async t => {
    const {page,frame} = await open(t);
    await frame({...arrow,labels});
    for (const x of [468,50]) {
      await page.mouse.move(x,100);
      const close = page.locator('.sl-ink-close:enabled');
      await close.waitFor();
      const box = await close.boundingBox();
      assert.ok(box.x+28<=300 || box.x>=470 || box.y+28<=82 || box.y>=116);
      assert.equal(await page.locator('.sl-lift [data-mark-ref]').count(),4);
      assert.equal(await page.locator('.sl-lift .sl-pen-edge').count(),2);
      await close.click();
      await page.waitForFunction(() => {
        const edge = document.querySelector('.sl-lift .sl-pen-edge path');
        const line = document.querySelector('.sl-lift [data-mark-ref] path');
        return edge && line && line.getBBox().width<180 && Math.abs(edge.getBBox().width-line.getBBox().width)<5;
      });
      await page.locator('.sl-lift').waitFor({state:'detached'});
      await page.getByRole('button',{name:'Put it back',disabled:false}).click();
    }
  });

  it('rubs away only the head and its own edge',async t => {
    const {page,frame,pixels} = await open(t);
    await frame(arrow);
    await page.evaluate(() => b.setInteractive(true));
    await page.click('[data-testid=open-pens]');
    await page.click('[data-tool-id="tool:erase"]');
    await page.click('[data-testid=open-pens]');
    await page.mouse.click(237,78);
    await page.mouse.move(450,300);
    assert.equal(await page.locator('.sl-pen-edge').count(),1);
    assert.deepEqual(await pixels(() => [at(237,78)[1]>240,at(237,100)[1]<120]),[true,true]);
  });

  it('leaves a thin pen, brush and plain words pixel for pixel alone',async t => {
    const {page,frame} = await open(t);
    await page.evaluate(() => {
      const brush = b.getState().tools.find(t=>t.id==='tool:brush').raw.body.brush;
      b.pushOperation({id:'hand',made_by:'actor:human',body:{brush,style:{stroke:'#3478ea',stroke_width:14},coordinate_sets:[{points:[{values:[35,180]},{values:[520,230]}]}]}});
    });
    await frame({...pen,id:'plain',ink:undefined,width:3,lines:[shaft],labels:[['A word',80,120,18]]});
    const clip = {x:0,y:60,width:600,height:200};
    const before = await page.screenshot({clip});
    await frame({...pen,id:'away',lines:[[[10,320],[620,320]]]});
    assert.ok(before.equals(await page.screenshot({clip})));
    assert.equal(await page.locator('[data-mark-ref="plain:set:0"] path[fill="none"]').count(),1);
  });

  it('draws 300 lines in 100 ms',async t => {
    const {page} = await open(t);
    const ms = await page.evaluate(pen => {
      const lines = Array.from({length:300},(_,i)=>Array.from({length:12},(_,j)=>[10+i%12*50+j*3,10+Math.floor(i/12)*14+Math.sin(j/3)*3]));
      const start=performance.now();
      b.inkFrame([{...pen,id:'many',lines}]);
      return performance.now()-start;
    },pen);
    t.diagnostic('300 lines ms '+ms.toFixed(3));
    assert.equal(await page.locator('.sl-pen-edge').count(),300);
    assert.ok(ms<100);
  });

  it('moves in under 1 ms with 2000 brush lines already there',async t => {
    const {page,frame} = await open(t);
    await page.evaluate(() => {
      const brush = b.getState().tools.find(t=>t.id==='tool:brush').raw.body.brush;
      b.setState({operations:Array.from({length:2000},(_,i) => {
        const x=10+i%50*12, y=10+Math.floor(i/50)*8;
        return {target:{address:'screen:primary'},id:'s'+i,sequence:i,made_by:'hand',
          body:{brush,style:{stroke:'#3478ea',stroke_width:6},coordinate_sets:[{points:[{values:[x,y]},{values:[x+10,y]}]}]}};
      })});
    });
    await frame({...pen,id:'moving',part:0,save:false,lines:[Array.from({length:150},(_,i)=>[50+i*3,350+10*Math.sin(i/20)])]});
    assert.equal(await page.locator('[data-mark-ref]').count(),2001);
    const ms = await page.evaluate(() => {
      const start=performance.now();
      for (let i=1;i<=100;i++) b.inkFrame([{id:'moving',by:'actor:human',part:i/100,alpha:1,save:false}]);
      return (performance.now()-start)/100;
    });
    t.diagnostic('moving frame ms '+ms.toFixed(3));
    assert.equal(await page.locator('.sl-pen-edge').count(),1);
    assert.ok(ms<1);
  });
});
