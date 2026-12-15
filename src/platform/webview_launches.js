// Installed inside each host's window.zero closure. A wake carries no
// paths. Pull the record through the origin-checked bridge, even on reload.
var app = (function () {
  const subscribers = new Set();
  let reading = false;
  let requested = false;
  let acknowledged = null;

  function decode(record) {
    const bytes = Uint8Array.from(atob(record.data), ch => ch.charCodeAt(0));
    const fields = new TextDecoder("utf-8", { ignoreBOM: true }).decode(bytes).split("\0");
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
