// Exercise the renderer code with a stalled device, without using real media.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';

const header = readFileSync(new URL('../../src/platform/macos/cef_page_limits.h', import.meta.url), 'utf8');
const source = header.split('R"JS(')[1].split(')JS"')[0];
let request, resolveCapture;
const mediaDevices = {
  getUserMedia() {
    request = new Promise(resolve => { resolveCapture = resolve; });
    return request;
  }
};
const geolocation = { getCurrentPosition(success, error, options) { return options.timeout; } };
const original = mediaDevices.getUserMedia;
runInNewContext(source, { navigator: { mediaDevices }, DOMException })(false, false);
assert.equal(mediaDevices.getUserMedia, original);
const install = runInNewContext(source, {
  navigator: {mediaDevices, geolocation}, DOMException,
  setTimeout() { assert.fail('capture must not time out while a prompt is open'); }
});
install(true, false);
await assert.rejects(mediaDevices.getUserMedia({video:true, audio:true}), {name:'NotAllowedError'});
assert.equal(resolveCapture, undefined);
const stream = {};
const allowed = mediaDevices.getUserMedia({audio:true});
assert.equal(allowed, request);
resolveCapture(stream);
assert.equal(await allowed, stream);
const denied = { getUserMedia() { assert.fail('denied microphone must not open a device'); } };
runInNewContext(source, { navigator: { mediaDevices: denied }, DOMException })(false, true);
await assert.rejects(denied.getUserMedia({audio:true}), {name:'NotAllowedError'});
await assert.rejects(denied.getUserMedia({audio:true, video:true}), {name:'NotAllowedError'});
assert.equal(geolocation.getCurrentPosition(() => {}), 10000);
assert.equal(geolocation.getCurrentPosition(() => {}, null, {timeout:0}), 0);
