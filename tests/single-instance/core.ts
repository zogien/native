import { Cmd, utf8Bytes } from "@native-sdk/core";

import { parseLaunch } from "@native-sdk/core/events";

export type Action = "accept" | "reject" | "timeout" | "close";
export interface Model { readonly log: Uint8Array; readonly startupLog: Uint8Array; readonly confirm: boolean; readonly token: Uint8Array; readonly action: Action; }
export type ChannelState = "data" | "closed" | "rejected";
export type SourceState = "started" | "skipped" | "failed";
export type Msg =
  | { readonly kind: "log_path"; readonly value: Uint8Array }
  | { readonly kind: "startup_path"; readonly value: Uint8Array }
  | { readonly kind: "startup_arg"; readonly value: Uint8Array }
  | { readonly kind: "info_path"; readonly value: Uint8Array }
  | { readonly kind: "confirm_info_path"; readonly value: Uint8Array }
  | { readonly kind: "confirm_path"; readonly value: Uint8Array }
  | { readonly kind: "processed" }
  | { readonly kind: "reply"; readonly now_ms: number }
  | { readonly kind: "replied"; readonly value: Uint8Array }
  | { readonly kind: "reply_failed"; readonly value: Uint8Array }
  | { readonly kind: "launch"; readonly key: number; readonly state: ChannelState; readonly bytes: Uint8Array; readonly droppedPending: number; readonly droppedTotal: number }
  | { readonly kind: "source_started"; readonly key: number; readonly state: SourceState; readonly bytes: Uint8Array }
  | { readonly kind: "saved" }
  | { readonly kind: "failed"; readonly why: Uint8Array };

export const envMsgs = [{ env: "LAUNCH_INFO_LOG", msg: "info_path" }, { env: "LAUNCH_CONFIRM_INFO_LOG", msg: "confirm_info_path" }, { env: "LAUNCH_PROBE_LOG", msg: "log_path" }, { env: "LAUNCH_CONFIRM_LOG", msg: "confirm_path" }, { env: "LAUNCH_STARTUP_LOG", msg: "startup_path" }, { env: "NATIVE_SDK_ARG_1", msg: "startup_arg" }] as const;
export const viewUnbound = ["log", "launch", "source_started", "saved", "failed", "log_path", "startupLog", "startup_path", "startup_arg", "confirm_path", "info_path", "confirm_info_path", "confirm", "token", "action", "processed", "reply", "replied", "reply_failed"] as const;

export function initialModel(): Model { return { log: new Uint8Array(0), startupLog: new Uint8Array(0), confirm: false, token: new Uint8Array(0), action: "accept" }; }

export function update(model: Model, msg: Msg): Model | [Model, Cmd<Msg>] {
  switch (msg.kind) {
    case "startup_path":
      return { ...model, startupLog: msg.value };
    case "startup_arg":
      if (model.startupLog.length === 0) return model;
      return [model, Cmd.writeFile(model.startupLog, msg.value, { key: "startup", ok: "saved", err: "failed" })];
    case "info_path":
      if (msg.value.length === 0) return model;
      return [{ ...model, log: msg.value }, Cmd.channelOpenSource(1, "native-sdk.app.launches", utf8Bytes("info"), { event: "launch", started: "source_started" })];
    case "confirm_info_path":
      if (msg.value.length === 0) return model;
      return [{ ...model, log: msg.value, confirm: true }, Cmd.channelOpenSource(1, "native-sdk.app.launches", utf8Bytes("confirm,info"), { event: "launch", started: "source_started" })];
    case "confirm_path":
      if (msg.value.length === 0) return model;
      return [{ ...model, log: msg.value, confirm: true }, Cmd.channelOpenSource(1, "native-sdk.app.launches", utf8Bytes("confirm"), { event: "launch", started: "source_started" })];
    case "log_path":
      if (msg.value.length === 0) return model;
      return [{ ...model, log: msg.value }, Cmd.channelOpenSource(1, "native-sdk.app.launches", new Uint8Array(0), { event: "launch", started: "source_started" })];
    case "launch":
      if (msg.state !== "data") return model;
      const launch = parseLaunch(msg.bytes, model.confirm);
      if (launch === null) return model;
      if (launch.token.length > 0) {
        // Probe commands end in "a", "r", "t", or "close".
        const last = msg.bytes[msg.bytes.length - 1]!;
        const action: Action = last === 101 ? "close" : last === 114 ? "reject" : last === 116 ? "timeout" : "accept";
        return [{ ...model, token: launch.token, action }, Cmd.writeFile(model.log, msg.bytes, { key: "log", ok: "processed", err: "failed" })];
      }
      return [model, Cmd.writeFile(model.log, msg.bytes, { key: "log", ok: "saved", err: "failed" })];
    case "processed":
      if (model.action === "close") return [model, Cmd.quitApp()];
      return [model, Cmd.delay("answer", model.action === "timeout" ? 10500 : 200, "reply")];
    case "reply":
      return [model, Cmd.request("native-sdk.app.launchReply", {
        token: model.token, accepted: model.action !== "reject", reason: model.action === "reject" ? utf8Bytes("document is locked") : new Uint8Array(0),
      }, { ok: "replied", err: "reply_failed" })];
    case "reply_failed":
      return [model, Cmd.writeFile(model.log, msg.value, { key: "error", ok: "saved", err: "failed" })];
    case "replied":
      return model;
    case "source_started":
      if (msg.state === "skipped") return model;
      return [model, Cmd.writeFile(model.log, msg.bytes, { key: "ready", ok: "saved", err: "failed" })];
    case "saved":
    case "failed":
      return model;
  }
}
