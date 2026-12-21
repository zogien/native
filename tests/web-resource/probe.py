"""zig build test-web-resource. Set PROBE_VIDEO to a seekable MP4 for media checks."""
import http.server
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import threading

PAGE = r"""<!doctype html><meta charset="utf-8"><body><script>
const dev = location.protocol === 'http:'
const base = dev ? location.hash.slice(1) : '/host/'
const get = (name, init) => fetch(base + name, init)
function check(ok, step) { if (!ok) throw Error(step) }
async function run() {
  if (dev && location.search === '?next') {
    await new Promise(resolve => setTimeout(resolve, 500))
    await get('done?dev')
    return
  }
  if (dev && location.search === '?stream') {
    const body = (await get('stream')).body
    const first = await body.getReader().read()
    check(!first.done && first.value.length > 0, 'first chunk')
    location.replace('/?next#' + base)
    return
  }
  const image = new Image()
  document.body.append(image)
  image.src = base + 'picture'
  await image.decode()
  check(image.naturalWidth === 2048, 'image')
  if (dev) {
    const response = await get('picture')
    check((await response.arrayBuffer()).byteLength === 10485760, 'CORS')
    get('cancel')
    setTimeout(() => location.replace('/?stream#' + base), 75)
    return
  }
  check(await (await fetch('/hosted')).text() === 'asset', 'outside prefix')
  for (const name of ['deny', 'no-such-route']) {
    const response = await get(name)
    check(response.status === 451 && await response.text() === '', name)
    check(response.headers.get('Cache-Control') === 'no-store', 'status headers')
  }
  check((await get('missing')).status === 404, 'missing')
  const post = await get('picture?x=a%20b', {method:'POST', headers:{'X-Probe':'yes'}})
  check(post.status === 200 && post.headers.get('Content-Type') === 'image/bmp', 'POST')
  check(!post.headers.has('Content-Range') && post.headers.get('Content-Length') === '10485760', 'full headers')
  const slice = await get('picture', {headers:{Range:'bytes=0-1'}})
  check(slice.status === 206 && await slice.text() === 'BM', 'range')
  check(slice.headers.get('Accept-Ranges') === 'bytes' && slice.headers.get('Content-Range') === 'bytes 0-1/10485760', 'range headers')
  check(slice.headers.get('Cache-Control') === 'no-store', 'file headers')
  const head = await get('picture', {method:'HEAD'})
  check(head.headers.get('Content-Length') === '10485760' && await head.text() === '', 'HEAD')
  check((await get('picture', {headers:{Range:'bytes=10485760-'}})).status === 416, '416')
  check((await (await get('delay')).arrayBuffer()).byteLength === 10485760, 'worker')
  if (WITH_VIDEO) {
    const v = document.createElement('video')
    document.body.append(v)
    v.muted = true
    v.preload = 'metadata'
    const wait = event => new Promise((resolve, reject) => {
      v.addEventListener(event, resolve, {once:true})
      v.onerror = () => reject(Error('video ' + event))
    })
    v.src = base + 'movie'
    await wait('loadedmetadata')
    const target = v.duration * 0.8
    v.currentTime = target
    await wait('seeked')
    await v.play()
    await new Promise(resolve => setTimeout(resolve, 600))
    check(v.currentTime > target + 0.1 && v.videoWidth > 0, 'playback')
    v.pause()
  }
  await get('done?main')
}
run().catch(error => get('fail?' + encodeURIComponent(String(error))))
</script>"""


class Dev(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        self.wfile.write(PAGE.replace("WITH_VIDEO", "false").encode())


with tempfile.TemporaryDirectory() as folder, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Dev) as server:
    root = Path(folder, "assets")
    (root / "host").mkdir(parents=True)
    (root / "host" / "deny").write_text("shadowed")
    (root / "hosted").write_text("asset")
    (root / "index.html").write_text(PAGE.replace("WITH_VIDEO", str("PROBE_VIDEO" in os.environ).lower()))
    # A 24-bit bitmap outside the asset root, padded to exactly 10 MiB.
    picture = Path(folder, "outside.bin")
    with picture.open("wb") as file:
        file.write(struct.pack("<2sIII", b"BM", 10485760, 0, 54))
        file.write(struct.pack("<IiiHH", 40, 2048, 1600, 1, 24))
        file.truncate(10485760)
    stream = Path(folder, "stream.bin")
    with stream.open("wb") as file:
        file.truncate(64 << 20)
    cancel = Path(folder, "cancel.bin")
    cancel.write_bytes(b"should not open")
    worker = threading.Thread(target=server.serve_forever)
    worker.start()
    try:
        subprocess.run([sys.argv[1]], check=True, timeout=60, env=dict(
            os.environ, PROBE_ROOT=str(root), PROBE_IMAGE=str(picture),
            PROBE_STREAM=str(stream), PROBE_CANCEL=str(cancel),
            PROBE_ORIGIN=f"http://127.0.0.1:{server.server_port}", PROBE_MISSING=str(root / "missing")))
    finally:
        server.shutdown()
        worker.join()
