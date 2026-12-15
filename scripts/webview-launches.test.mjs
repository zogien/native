import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { setImmediate } from "node:timers/promises";
import { test } from "node:test";
import { embed } from "./embed-launches.mjs";

const read = path => readFile(new URL("../src/platform/" + path, import.meta.url), "utf8");
const source = await read("webview_launches.js");
const install = new Function("invoke", "on", source + "\nreturn app;");
const record = (id, ...fields) => ({ id, data: Buffer.from(fields.join("\0")).toString("base64") });

test("every desktop bridge installs the same page launch API", async () => {
  assert.equal(await read("webview_launches.h"), embed(source));
  for (const host of ["linux/gtk_host.c", "macos/appkit_host.m", "macos/cef_host.mm", "windows/webview2_host.cpp"]) {
    const body = await read(host);
    assert.match(body, /NATIVE_SDK_LAUNCHES_SOURCE/);
    assert.match(body, /invoke:invoke,app:app,/);
  }
});

test("cold and queued launches distinguish invalid bytes from a UTF-8 replacement character", async () => {
  const expected = ["7161ff", "7161fe", "7161efbfbd"];
  const data = Buffer.concat([Buffer.from("/tmp\0"), Buffer.from(expected.join("00"), "hex")]).toString("base64");
  const app = install(async (command, ack) => {
    if (command === "native-sdk.app.currentLaunch") return { id: 0, data };
    return ack === null ? { id: 1, data } : null;
  }, () => {});
  const cold = await app.currentLaunch();
  const events = [];
  app.onLaunch(launch => events.push(launch));
  await setImmediate();
  assert.equal(events.length, 1);
  for (const { cwd, args } of [cold, events[0]]) {
    assert.equal(cwd, "/tmp");
    assert.deepEqual(args.map(arg => Buffer.from(arg).toString("hex")), expected);
    assert.ok(args[0] instanceof Uint8Array);
    assert.ok(args[1] instanceof Uint8Array);
    assert.equal(args[2], "qa\ufffd");
  }
});

test("decode fields independently, including the working directory, BOM and empty arguments", async () => {
  const data = Buffer.concat([
    Buffer.from([0x2f, 0xff, 0, 0xe2, 0]),
    Buffer.from("\ufeff中文\0\0🌍\0"),
  ]).toString("base64");
  const app = install(async () => ({ id: 0, data }), () => {});
  assert.deepEqual(await app.currentLaunch(), {
    cwd: Uint8Array.of(0x2f, 0xff),
    args: [Uint8Array.of(0xe2), "\ufeff中文", "", "🌍", ""],
  });
});

test("subscription pulls buffered launches in order and a racing wake cannot be lost", async () => {
  let wake;
  const long = "a".repeat(256 * 1024 - 3);
  const queue = [record(1, "/tmp", "", "中文", ""), record(2, "/x", long)];
  let reads = 0;
  const app = install(async (command, ack) => {
    if (command === "native-sdk.app.currentLaunch") return record(0, "/start", "cold");
    assert.equal(command, "native-sdk.app.nextLaunch");
    reads++;
    if (ack !== null) assert.equal(queue.shift().id, ack);
    if (!queue.length && reads === 3) {
      queue.push(record(3, "", "/file", "example://open"));
      wake();
      return null;
    }
    return queue[0] ?? null;
  }, (name, fn) => { assert.equal(name, "app:launch-ready"); wake = fn; });
  wake();
  assert.equal(reads, 0);
  assert.deepEqual(await app.currentLaunch(), { cwd: "/start", args: ["cold"] });
  const events = [];
  const unsubscribe = app.onLaunch(value => events.push(value));
  await setImmediate();
  assert.deepEqual(events, [
    { cwd: "/tmp", args: ["", "中文", ""] },
    { cwd: "/x", args: [long] },
    { cwd: "", args: ["/file", "example://open"] },
  ]);
  unsubscribe();
  queue.push(record(4, "/last"));
  await wake();
  assert.equal(events.length, 3);
  app.onLaunch(value => events.push(value));
  await setImmediate();
  assert.deepEqual(events[3], { cwd: "/last", args: [] });
});

test("unsubscribing during a pull leaves the head for the next document", async () => {
  const head = record(1, "/a", "first");
  const acked = [];
  const invoke = async (_, ack) => {
    if (ack === null) return head;
    acked.push(ack);
    return null;
  };
  const results = [];
  const first = install(invoke, () => {});
  const off = first.onLaunch(value => results.push(value));
  off();
  await setImmediate();
  assert.deepEqual(acked, []);
  const second = install(invoke, () => {});
  second.onLaunch(value => results.push(value));
  await setImmediate();
  assert.deepEqual(results, [{ cwd: "/a", args: ["first"] }]);
  assert.deepEqual(acked, [1]);
});
