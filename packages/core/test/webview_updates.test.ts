import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const launches = readFileSync(new URL("../../../src/platform/webview_launches.js", import.meta.url), "utf8");

function bridgeScript(host: string): string {
  const source = readFileSync(new URL(`../../../src/platform/${host}`, import.meta.url), "utf8");
  if (host.endsWith(".cpp")) {
    const marker = 'return LR"ZN(';
    const start = source.indexOf(marker, source.indexOf("static const wchar_t *nativeSdkBridgeScript() {")) + marker.length;
    return source.slice(start, source.indexOf(')ZN";', start)).replace(')ZN" NATIVE_SDK_LAUNCHES_SOURCE LR"ZN(', () => launches);
  }
  const start = source.lastIndexOf('"(function(){"', source.indexOf("function selector(value)"));
  const end = source.indexOf('"})();";', start) + '"})();"'.length;
  const script = source.slice(start, end).replace("NATIVE_SDK_LAUNCHES_SOURCE", () => JSON.stringify(launches));
  return Array.from(script.matchAll(/"(?:[^"\\]|\\.)*"/g), match => JSON.parse(match[0])).join("");
}

for (const host of ["macos/appkit_host.m", "macos/cef_host.mm", "linux/gtk_host.c", "windows/webview2_host.cpp"]) {
  test(`${host} exposes window actions and parses update responses and events`, async () => {
    const requests = [];
    let status = "state downloading\ninstalled 1.0.1\nchannel beta\ndowngrade\nversion 1.0.0\nsize 1000\nreceived 350\npercent 35\nlast updated 0.9.0 1.0.1\n";
    const transport = { postMessage(message) {
      const request = JSON.parse(message);
      requests.push(request);
      window.zero._complete({ id: request.id, ok: true, result: request.command.endsWith(".status") ? status : null });
    }};
    const window = { webkit: { messageHandlers: { nativeSdkBridge: transport } }, chrome: { webview: transport }, dispatchEvent() {} };
    runInNewContext(bridgeScript(host), { window, crypto, CustomEvent, TextDecoder });
    const { updates, windows } = window.zero;
    const snapshot = await updates.status();
    assert.deepEqual({ ...snapshot }, { state: "downloading", installed: "1.0.1", channel: "beta", downgrade: true, version: "1.0.0", size: 1000, received: 350, percent: 35, lastUpdated: "0.9.0 1.0.1" });
    let calls = 0;
    const unsubscribe = updates.onStatus(value => {
      calls++;
      assert.deepEqual(value, snapshot);
    });
    window.zero._emit("updates:status", status);
    unsubscribe();
    window.zero._emit("updates:status", status);
    assert.equal(calls, 1);
    status = "state ready\ninstalled 1.0.1\nversion 1.1.0\ninstall failed 1.0.1 1.1.0\n";
    const failed = { state: "ready", downgrade: false, installed: "1.0.1", version: "1.1.0", installFailed: "1.0.1 1.1.0" };
    assert.deepEqual({ ...await updates.status() }, failed);
    let event;
    const stop = updates.onStatus(value => { event = value; });
    window.zero._emit("updates:status", status);
    stop();
    assert.deepEqual({ ...event }, failed);
    for (const verb of ["check", "download", "cancel", "discard", "notes", "restart"]) {
      await updates[verb]();
      assert.equal(requests.at(-1).command, `native-sdk.updates.${verb}`);
    }
    await updates.setChannel("beta");
    assert.deepEqual(requests.at(-1).payload, { channel: "beta" });
    for (const verb of ["focus", "minimize", "maximize", "unmaximize", "requestClose", "close"]) {
      await windows[verb]();
      assert.equal(requests.at(-1).command, `native-sdk.window.${verb}`);
      assert.deepEqual(requests.at(-1).payload, {});
      for (const selector of [1, "palette"]) {
        await windows[verb](selector);
        assert.equal(requests.at(-1).command, `native-sdk.window.${verb}`);
        assert.deepEqual(requests.at(-1).payload, selector === 1 ? { id: 1 } : { label: "palette" });
      }
    }
  });
}
