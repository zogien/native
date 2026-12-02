import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import vm from "node:vm";

for (const host of ["macos/appkit_host.m", "macos/cef_host.mm", "windows/webview2_host.cpp", "linux/gtk_host.c"]) {
  test(host + " ignores replies to the previous document", async () => {
    const source = readFileSync(new URL("../../../src/platform/" + host, import.meta.url), "utf8");
    const begin = source.indexOf("var pending=new Map();");
    const end = source.indexOf("function selector(", begin);
    assert.ok(begin >= 0 && end > begin);
    // Execute the hosts' actual request table, transport and completion functions.
    const script = source.slice(begin, end).replace(/"\s*"/g, "").replace(/"\s*$/, "");
    function document() {
      const sent: string[] = [];
      const transport = { postMessage(raw: string) { sent.push(JSON.parse(raw).id); } };
      const window = { chrome: { webview: transport }, webkit: { messageHandlers: { nativeSdkBridge: transport } } };
      const api = vm.runInNewContext(script + ";({invoke, complete})", { crypto, window });
      const result = api.invoke("slow", null);
      return { id: sent[0], result, complete: api.complete };
    }
    const old = document(), current = document();
    assert.match(current.id!, /:1$/);
    current.complete({ id: old.id, ok: true, result: "old" });
    current.complete({ id: current.id, ok: true, result: "current" });
    assert.equal(await current.result, "current");
  });
}
