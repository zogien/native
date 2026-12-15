// Installed inside each host's window.zero closure. A wake carries no
// paths. Pull the record through the origin-checked bridge, even on reload.
var app = (function () {
  const subscribers = new Set();
  let reading = false;
  let requested = false;
  let acknowledged = null;

  const utf8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });

  function decodeField(field) {
    if (!field.length) return "";
    const bytes = Uint8Array.from(field, ch => ch.charCodeAt(0));
    try {
      return utf8.decode(bytes);
    } catch (error) {
      // POSIX paths and arguments may contain arbitrary non-NUL bytes.
      // Replacement decoding would make distinct arguments identical.
      if (!(error instanceof TypeError)) throw error;
      return bytes;
    }
  }

  function decode(record) {
    const fields = atob(record.data).split("\0").map(decodeField);
    return { cwd: fields.shift(), args: fields };
  }

  async function drain() {
    if (!subscribers.size) return;
    requested = true;
    if (reading) return;
    reading = true;
    try {
      do {
        requested = false;
        const record = await invoke("native-sdk.app.nextLaunch", acknowledged);
        acknowledged = null;
        if (!subscribers.size) break;
        if (!record) continue;
        const launch = decode(record);
        for (const callback of Array.from(subscribers)) {
          try { callback(launch); } catch (error) { console.error(error); }
        }
        // Only advance after delivery. If the page navigated or the last
        // listener unsubscribed while awaiting a pull, the head is retained.
        acknowledged = record.id;
        requested = true;
      } while (requested);
    } catch (error) {
      console.error("Cannot read app launches", error);
    } finally {
      reading = false;
    }
  }

  on("app:launch-ready", drain);
  return Object.freeze({
    currentLaunch() {
      return invoke("native-sdk.app.currentLaunch", null).then(decode);
    },
    onLaunch(callback) {
      if (typeof callback !== "function") throw new TypeError("callback must be a function");
      subscribers.add(callback);
      drain();
      return () => { subscribers.delete(callback); };
    }
  });
})();
