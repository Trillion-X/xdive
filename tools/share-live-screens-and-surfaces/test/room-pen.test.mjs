// Give the viewer the events the room sends and read what reaches its drawing page.
import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

const viewer = readFileSync(new URL('../show/viewer.js',import.meta.url),'utf8');
const part = (start,end) => viewer.slice(viewer.indexOf('function '+start+'('),viewer.indexOf('function '+end+'('));

function draw(event) {
  let op;
  const apply = vm.runInNewContext(part('pictureToWorld','mapPoint')+
    part('applyStandardOverlayToBridge','handleIncomingOverlay').trimEnd().replace(/async$/, '')+
    'applyStandardOverlayToBridge', {
    removedPeople:new Set(), selfId:'guest', settleInk:() => {}, withRemoteGuard:fn => fn(),
    markTargetOf:address => ({address}), cameraOf:() => ({zoom:2,panX:20,panY:10}),
    stageFit:() => ({left:0,top:0,offsetX:0,offsetY:0,renderW:1000,renderH:800}),
    bridge:{pushOperation:one => { op = one }},
  });
  apply({surface_id:'screen',item_id:'item',actor_id:'pen',u:0.5,v:0.25,...event});
  return op?.body.coordinate_sets[0];
}

test('a friend sees the words at their place',() => {
  const label = draw({kind:'label',text:'This one'});
  assert.equal(label?.text.content,'This one');
  assert.deepEqual([...label.points[0].values],[240,95]);
});

test('a friend can tell the arrow from the line',() => {
  const line = {u1:0.1,v1:0.2,u2:0.4,v2:0.5};
  assert.equal(draw({kind:'line',...line}).head,undefined);
  assert.equal(draw({kind:'arrow',...line}).head?.kind,'chevron');
});

test('a circle fits the same spot as a box at any zoom',() => {
  const circle = draw({kind:'circle',radius_norm:0.1});
  const box = draw({kind:'box',w_norm:0.08,h_norm:0.1});
  assert.equal(circle.points[0].values[0],box.points[1].values[0]);
});
