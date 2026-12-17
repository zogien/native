// Exercise the renderer code with a stalled device, without using real media.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';

const header = readFileSync(new URL('../../src/platform/macos/cef_page_limits.h', import.meta.url), 'utf8');
const source = header.split('R"JS(')[1].split(')JS"')[0];
let timer, resolveCapture, stopped = false;
const mediaDevices = {
  getUserMedia() { return new Promise(resolve => { resolveCapture = resolve; }); }
};
const geolocation = { getCurrentPosition(success, error, options) { return options.timeout; } };
const install = runInNewContext(source, {
  navigator: {mediaDevices, geolocation}, DOMException,
  setTimeout(callback, ms) { assert.equal(ms, 30000); timer = callback; },
  clearTimeout() { timer = null; }
});
install(true, false);
await assert.rejects(mediaDevices.getUserMedia({video:true, audio:true}), {name:'NotAllowedError'});
assert.equal(resolveCapture, undefined);
const stream = { getTracks: () => [{stop() { stopped = true; }}] };
const allowed = mediaDevices.getUserMedia({audio:true});
resolveCapture(stream);
assert.equal(await allowed, stream);
assert.equal(timer, null);
const stalled = mediaDevices.getUserMedia({audio:true});
timer();
await assert.rejects(stalled, {name:'NotReadableError'});
resolveCapture(stream);
await Promise.resolve();
assert.equal(stopped, true);
assert.equal(geolocation.getCurrentPosition(() => {}), 10000);
assert.equal(geolocation.getCurrentPosition(() => {}, null, {timeout:0}), 0);
