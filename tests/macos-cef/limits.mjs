// Exercise the renderer code with a stalled device, without using real media.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';

const host = readFileSync(new URL('../../src/platform/macos/cef_host.mm', import.meta.url), 'utf8');
const source = host.split('R"PageLimits(')[1].split(')PageLimits"')[0];
if (process.argv[2]) {
  assert.ok(readFileSync(process.argv[2]).includes(source),
    'The probe binary does not contain the current Chromium page script. Rebuild with a fresh Zig cache.');
}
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
