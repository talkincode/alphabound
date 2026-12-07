#!/usr/bin/env node
// Exercise the actual embedded DOM handlers offline; never connect to a daemon.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const html = fs.readFileSync(require('node:path').join(__dirname, '../dashboard/index.html'), 'utf8');
const handlers = html.slice(html.indexOf('const cycleBase ='), html.indexOf('async function jget('));
assert(handlers.length > 0);
const elements = new Map();
function $(id) {
  assert(html.includes('id="' + id + '"'));
  if (!elements.has(id)) elements.set(id, { value: '', disabled: false, on: {},
    addEventListener(ev, fn) { this.on[ev] = fn; }, showModal() { this.open = true; },
    close() { this.open = false; this.on.close?.(); }, focus() { this.focused = true; } });
  return elements.get(id);
}
const posts = [];
vm.runInNewContext(handlers, { $, setTimeout: fn => fn(),
  jget: async path => path.endsWith('preview') ? {cycle_id:1, quoted_ms:123, quote:'fixture', old_hwm:'100', new_hwm:'95',old_floor:'90',new_floor:'85.5'} : {status:'applied'},
  jpost: async (path, body) => {posts.push({path,body});return {ticket:1};} });
(async () => {
  await $('cycle_begin').on.click();
  assert.equal($('cycle_dialog').open,true);assert.equal($('cycle_peaks').textContent,'100 → 95');
  assert.equal($('cycle_commit').disabled,true);assert.equal(posts.length,0);
  for(const s of ['', '确认 ', 'yes', '确']) { $('cycle_phrase').value=s;$('cycle_phrase').on.input();
    assert.equal($('cycle_commit').disabled,true);await $('cycle_commit').on.click();assert.equal(posts.length,0); }
  $('cycle_phrase').value='确认';$('cycle_phrase').on.input();assert.equal($('cycle_commit').disabled,false);
  $('cycle_cancel').on.click();assert.equal(posts.length,0);
  await $('cycle_begin').on.click();assert.equal($('cycle_phrase').value,'');
  $('cycle_phrase').value='确认';$('cycle_phrase').on.input();await $('cycle_commit').on.click();await $('cycle_commit').on.click();
  assert.equal(posts.length,1);assert.equal(posts[0].body.confirmation,'确认');assert.equal(posts[0].body.quote,'fixture');
  assert.equal($('cycle_dialog').open,false);assert.match($('cycle_notice').textContent,/第 2 周期/);
  console.log('PASS cycle preview, exact phrase, cancellation, single execution, durable acknowledgement');
})().catch(err=>{console.error(err);process.exitCode=1;});
