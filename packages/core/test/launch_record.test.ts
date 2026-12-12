import assert from "node:assert/strict";
import test from "node:test";
import { parseLaunch } from "../sdk/events.ts";

const bytes = (s: string) => Uint8Array.from(s, c => c.charCodeAt(0));

test("launcher info follows the optional token and preserves argument bytes", () => {
  const prefix = "\xfe1.2.3\0/new/app\0";
  for (const confirm of [false, true]) {
    for (const info of ["", prefix]) {
      const token = confirm ? "0123456789abcdef" : "";
      const raw = (confirm ? token + "\0" : "") + info + "/here\0\0\xff\0";
      assert.deepEqual(parseLaunch(bytes(raw), confirm), {
        version: bytes(info ? "1.2.3" : ""), executablePath: bytes(info ? "/new/app" : ""),
        token: bytes(token), cwd: bytes("/here"), args: ["", "\xff", ""].map(bytes),
      });
    }
  }
});

test("system opens, bare cwd and malformed prefixes", () => {
  assert.deepEqual(parseLaunch(bytes("\0\0/doc"), true), {
    version: bytes(""), executablePath: bytes(""), token: bytes(""), cwd: bytes(""), args: [bytes("/doc")],
  });
  assert.deepEqual(parseLaunch(bytes("/cwd"), false)?.args, []);
  assert.equal(parseLaunch(bytes("unterminated"), true), null);
  for (const raw of ["\xfe", "\xfe1\0", "\xfe\0/bin\0", "\xfe1\0/bin"]) {
    assert.equal(parseLaunch(bytes(raw), false), null);
  }
});
