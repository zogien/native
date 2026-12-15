/* Generated from webview_launches.js by scripts/embed-launches.mjs. */
#ifndef NATIVE_SDK_WEBVIEW_LAUNCHES_H
#define NATIVE_SDK_WEBVIEW_LAUNCHES_H
#define NATIVE_SDK_LAUNCHES_SOURCE \
"// Installed inside each host's window.zero closure. A wake carries no\n" \
"// paths. Pull the record through the origin-checked bridge, even on reload.\n" \
"var app = (function () {\n" \
"  const subscribers = new Set();\n" \
"  let reading = false;\n" \
"  let requested = false;\n" \
"  let acknowledged = null;\n" \
"\n" \
"  const utf8 = new TextDecoder(\"utf-8\", { fatal: true, ignoreBOM: true });\n" \
"\n" \
"  function decodeField(field) {\n" \
"    if (!field.length) return \"\";\n" \
"    const bytes = Uint8Array.from(field, ch => ch.charCodeAt(0));\n" \
"    try {\n" \
"      return utf8.decode(bytes);\n" \
"    } catch (error) {\n" \
"      // POSIX paths and arguments may contain arbitrary non-NUL bytes.\n" \
"      // Replacement decoding would make distinct arguments identical.\n" \
"      if (!(error instanceof TypeError)) throw error;\n" \
"      return bytes;\n" \
"    }\n" \
"  }\n" \
"\n" \
"  function decode(record) {\n" \
"    const fields = atob(record.data).split(\"\\0\").map(decodeField);\n" \
"    return { cwd: fields.shift(), args: fields };\n" \
"  }\n" \
"\n" \
"  async function drain() {\n" \
"    if (!subscribers.size) return;\n" \
"    requested = true;\n" \
"    if (reading) return;\n" \
"    reading = true;\n" \
"    try {\n" \
"      do {\n" \
"        requested = false;\n" \
"        const record = await invoke(\"native-sdk.app.nextLaunch\", acknowledged);\n" \
"        acknowledged = null;\n" \
"        if (!subscribers.size) break;\n" \
"        if (!record) continue;\n" \
"        const launch = decode(record);\n" \
"        for (const callback of Array.from(subscribers)) {\n" \
"          try { callback(launch); } catch (error) { console.error(error); }\n" \
"        }\n" \
"        // Only advance after delivery. If the page navigated or the last\n" \
"        // listener unsubscribed while awaiting a pull, the head is retained.\n" \
"        acknowledged = record.id;\n" \
"        requested = true;\n" \
"      } while (requested);\n" \
"    } catch (error) {\n" \
"      console.error(\"Cannot read app launches\", error);\n" \
"    } finally {\n" \
"      reading = false;\n" \
"    }\n" \
"  }\n" \
"\n" \
"  on(\"app:launch-ready\", drain);\n" \
"  return Object.freeze({\n" \
"    currentLaunch() {\n" \
"      return invoke(\"native-sdk.app.currentLaunch\", null).then(decode);\n" \
"    },\n" \
"    onLaunch(callback) {\n" \
"      if (typeof callback !== \"function\") throw new TypeError(\"callback must be a function\");\n" \
"      subscribers.add(callback);\n" \
"      drain();\n" \
"      return () => { subscribers.delete(callback); };\n" \
"    }\n" \
"  });\n" \
"})();\n"
#endif
