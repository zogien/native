"""Build a local test app against this checkout. First run zig build cli and native cef install."""
import argparse
import json
import plistlib
from pathlib import Path
import shutil
import subprocess

here = Path(__file__).resolve().parent
repo = here.parents[1]
cli = repo / "zig-out/bin/native"
parser = argparse.ArgumentParser()
choices = ("ask", "allow", "deny")
permissions = ("camera", "microphone", "geolocation", "notifications", "clipboard_read")
parser.add_argument("--permissions", choices=choices, default="ask")
for kind in permissions:
    parser.add_argument("--" + kind, choices=choices)
parser.add_argument("--downloads", choices=("ask", "downloads_folder", "deny"), default="ask")
parser.add_argument("--identity", help="Developer ID Application identity (default ad-hoc)")
parser.add_argument("--location-probe", action="store_true",
                    help="add location usage text and, for identity signing, the location entitlement")
args = parser.parse_args()
work = repo / ".zig-cache/cef-page-checks"
work.mkdir(parents=True, exist_ok=True)
app = work / "cef-check"
if not app.exists():
    subprocess.run([cli, "init", app.name, "--template", "zig-core", "--framework", repo], cwd=work, check=True)
    subprocess.run([cli, "eject"], cwd=app, check=True)
    (app / "third_party").symlink_to(repo / "third_party", target_is_directory=True)
shutil.copyfile(here / "main.zig", app / "src/main.zig")
shutil.copyfile(here / "index.html", app / "assets/index.html")
config = {
    "name": app.name, "display_name": "CEF Check", "version": "0.1.0",
    "id": "dev.native-sdk.cef-check", "platforms": ["macos"],
    "capabilities": ["webview", "js_bridge"], "web_engine": "chromium",
    "cef": {"dir": "third_party/cef/macos", "auto_install": False},
    "security": {"navigation": {"allowed_origins": ["http://127.0.0.1:5173", "zero://app"]}},
    "webview": {"downloads": args.downloads,
                "permissions": {key: getattr(args, key) or args.permissions for key in permissions}},
}
if args.location_probe:
    config["info_plist"] = {"macos": "location.plist"}
    (app / "location.plist").write_bytes(plistlib.dumps({
        "NSLocationUsageDescription": "CEF Check tests whether a page can obtain a position.",
    }))
(app / "app.json").write_text(json.dumps(config, indent=2))
subprocess.run([cli, "build", "-Doptimize=Debug", "-Dweb-engine=chromium"], cwd=app, check=True)
subprocess.run(["node", here / "limits.mjs", app / "zig-out/bin/cef-check"], check=True)
bundle = work / ("identity.app" if args.identity else "adhoc.app")
sign = ["identity", "--identity", args.identity] if args.identity else ["adhoc"]
if args.identity and args.location_probe:
    (app / "location.entitlements").write_bytes(plistlib.dumps({
        "com.apple.security.personal-information.location": True,
    }))
    sign.extend(["--entitlements", "location.entitlements"])
subprocess.run([cli, "package", "--target", "macos", "--binary", "zig-out/bin/cef-check",
                "--output", bundle, "--signing", *sign], cwd=app, check=True)
print(bundle)
