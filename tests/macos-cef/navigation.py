"""Build and run the CEF history test against the configured macOS runtime."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
import sys
import tempfile
import threading


class Page(BaseHTTPRequestHandler):
    """A site's own 404 page whose image never arrives: its address and
    history count as soon as the view switches to it."""
    done = threading.Event()

    def do_GET(self):
        if self.path == "/hang":
            self.done.wait()
            return
        self.send_response(404)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        self.wfile.write(b'<!doctype html><link rel="icon" href="data:,"><title>History</title><img src="/hang">')


cef = Path(sys.argv[1]).resolve()
macos = Path("src/platform/macos")
Path(".zig-cache").mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(dir=".zig-cache") as directory:
    root = Path(directory).resolve()
    binary = root / "MacOS" / "navigation"
    binary.parent.mkdir()
    # Use the same relative framework layout for the browser and its helpers.
    framework = root / "Frameworks" / "Chromium Embedded Framework.framework"
    framework.parent.mkdir()
    framework.symlink_to(cef / "Release" / framework.name)
    for library in ("libEGL.dylib", "libGLESv2.dylib"):
        (binary.parent / library).symlink_to(framework / "Libraries" / library)

    flags = ["-fobjc-arc", "-mmacosx-version-min=12.0"]
    controller = root / "controller.o"
    subprocess.run(["xcrun", "clang", *flags, "-c", macos / "update/controller.m", "-o", controller], check=True)
    subprocess.run([
        "xcrun", "clang++", *flags, "-std=c++17", "-I", cef, f'-DNATIVE_SDK_CEF_DIR="{cef}"',
        macos / "cef_webview_navigation_test.mm", controller, cef / "libcef_dll_wrapper/libcef_dll_wrapper.a",
        "-F", cef / "Release", "-framework", "Chromium Embedded Framework", "-Wl,-rpath,@executable_path/../Frameworks",
        "-framework", "AppKit", "-framework", "AVFoundation", "-framework", "CoreText", "-framework", "QuartzCore",
        "-framework", "Security", "-framework", "UniformTypeIdentifiers", "-o", binary,
    ], check=True)
    with ThreadingHTTPServer(("127.0.0.1", 0), Page) as server:
        listener = threading.Thread(target=server.serve_forever)
        listener.start()
        try:
            subprocess.run([
                binary, f"http://127.0.0.1:{server.server_port}", root / "profile",
                "--disable-background-networking", "--disable-component-update",
            ], check=True, timeout=45)
        finally:
            Page.done.set()
            server.shutdown()
            listener.join()
