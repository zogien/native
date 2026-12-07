"""Exercise the native package CLI on macOS. Pass --installer to also inspect real NSIS payloads."""
import argparse
import json
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import tempfile
from zipfile import ZipFile

MANIFEST = {
    "id": "dev.test.search", "name": "search", "version": "1.0.0",
    "platforms": ["macos", "windows", "linux"],
    "external_bin": [
        {"path": "mac/rg", "platforms": ["macos"]},
        {"path": "x64/rg.exe", "platforms": ["windows-x86_64"]},
        {"path": "arm64/rg.exe", "platforms": ["windows-aarch64"]},
        {"path": "linux/rg", "platforms": ["linux"]},
    ],
    "resources": [
        {"path": "windows-data", "target": "defaults", "platforms": ["windows"]},
        {"path": "arm-data", "target": "arm", "platforms": ["linux-aarch64"]},
    ],
}


def native(root, *args, error=None):
    run = subprocess.run([CLI, *args], cwd=root, capture_output=True, text=True)
    if error is None:
        assert run.returncode == 0, run.stderr
    else:
        assert run.returncode != 0 and error in run.stderr, run.stderr
    return run.stderr


def check_before_generation(root):
    for name, source in [
        ("app.json", json.dumps(MANIFEST)),
        ("app.zon", '.{ .id = "dev.test.search", .name = "search", .version = "1.0.0", '
         '.external_bin = .{.{ .path = "mac/rg", .platforms = .{"macos"} }}, '
         '.resources = .{.{ .path = "windows-data", .target = "defaults", .platforms = .{"windows"} }} }'),
    ]:
        manifest = root / name
        manifest.write_text(source)
        native(root, "check", "--strict")
        native(root, "validate", name)
        native(root, "package", "--target", "macos", "--output", f"missing-{name}.app",
               error="cannot read manifest source 'mac/rg'")
        manifest.unlink()


def legacy_resource_directories_merge(root):
    config = {
        "id": "dev.qa.demo", "name": "demo", "version": "1.0.0",
        "resources": [{"path": "one", "target": "data"}, {"path": "two", "target": "data"}],
    }
    for manifest, source in [
        ("app.json", json.dumps(config)),
        ("app.zon", '.{ .id = "dev.qa.demo", .name = "demo", .version = "1.0.0", '
         '.resources = .{.{ .path = "one", .target = "data" }, .{ .path = "two", .target = "data" }} }'),
    ]:
        project = root / manifest.split(".")[1]
        project.mkdir()
        (project / manifest).write_text(source)
        (project / "assets").mkdir()
        native(project, "check", "--strict")
        native(project, "validate", manifest)
        for directory, filename in [("one", "a.txt"), ("two", "b.txt")]:
            (project / directory).mkdir()
            (project / directory / filename).write_text(directory)
        native(project, "check", "--strict")
        native(project, "validate", manifest)
        package = ["package", "--target", "macos", "--binary", "/bin/echo", "--signing", "adhoc"]
        native(project, *package, "--output", "Legacy.app")
        bundle = project / "Legacy.app"
        data = bundle / "Contents/Resources/data"
        assert (data / "a.txt").read_text() == "one"
        assert (data / "b.txt").read_text() == "two"
        subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)

        (project / "two/A.TXT").write_text("collision")
        native(project, *package, "--output", "Conflict.app", error="duplicate resource destination 'data/A.TXT'")
        print(f"{manifest}: merged both files, verified signature and rejected colliding file")


def macos_warns_only_for_selected_external_bin(root):
    entitlements = root / "input.plist"
    entitlements.write_bytes(plistlib.dumps({"dev.test.packaging": True}))
    # The service has the same entitlement as rg. A warning about it exposes
    # a loop that ran past the external binaries into the SDK signing targets.
    for name in ["mac/rg", "service"]:
        shutil.copy("/bin/echo", root / name)
        subprocess.run(["codesign", "--force", "--sign", "-", "--entitlements", entitlements,
                        root / name], check=True)
    bundle = root / "Search.app"
    log = native(root, "package", "--target", "macos", "--binary", "/bin/echo",
                 "--service-binary", "service", "--signing", "adhoc", "--output", bundle)
    warnings = [line for line in log.splitlines() if "will drop entitlements" in line]
    assert len(warnings) == 1 and "external_bin 'rg'" in warnings[0] and "dev.test.packaging" in warnings[0], log
    print(warnings[0], flush=True)
    assert sorted(p.name for p in (bundle / "Contents/MacOS").iterdir()) == ["rg", "search", "search_services"]
    assert not list(bundle.rglob("*.exe"))
    for resource in ["defaults", "arm"]:
        assert not (bundle / "Contents/Resources" / resource).exists()
    subprocess.run(["codesign", "--verify", "--deep", "--strict", "--verbose=2", bundle], check=True)

    # Use a universal app and a thin tool to exercise the package-time lipo check.
    app = root / "universal"
    source = root / "app.c"
    source.write_text("int main(void) { return 0; }\n")
    subprocess.run(["clang", "-arch", "x86_64", "-arch", "arm64", source, "-o", app], check=True)
    subprocess.run(["lipo", app, "-thin", "arm64", "-output", root / "mac/rg"], check=True)
    native(root, "package", "--target", "macos", "--binary", app, "--output", "wrong-arch.app",
           error="external_bin 'mac/rg' is missing app architecture x86_64")


def windows_packages(root, installer):
    (root / "sign.sh").write_text('test -f "$1" || exit 1\nbasename "$1" >> signed.txt\n')
    config = dict(MANIFEST, installer={"sign_command": "sh sign.sh %1"}, updates={
        "feed_url": "https://example.com/feed.json",
        "public_key": "11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=",
    })
    (root / "app.json").write_text(json.dumps(config))
    native(root, "package", "--target", "windows", error="--binary <path>")
    native(root, "package", "--target", "windows", "--binary", "/bin/echo", error="--binary <path>")
    for arch, machine, source in [("x86_64", 0x8664, "x64"), ("aarch64", 0xaa64, "arm64")]:
        pe = bytearray(128)
        pe[:2] = b"MZ"
        struct.pack_into("<I", pe, 0x3c, 64)
        struct.pack_into("<4sH", pe, 64, b"PE\0\0", machine)
        (root / "main.exe").write_bytes(pe)
        out = root / f"win-{arch}"
        native(root, "package", "--target", "windows", "--binary", "main.exe", "--output", out,
               "--update-archive", *(["--installer"] if installer else []))
        assert sorted(p.name for p in (out / "bin").iterdir()) == ["rg.exe", "search.exe"]
        assert (out / "bin/rg.exe").read_text() == source
        signs = (root / "signed.txt").read_text().splitlines()
        assert signs.count("rg.exe") == 1 and "rg" not in signs, signs
        (root / "signed.txt").unlink()
        prefix = f"search-1.0.0-windows-{arch}"
        with ZipFile(root / f"{prefix}-update.zip") as archive:
            assert sorted(n for n in archive.namelist() if n.startswith("bin/")) == ["bin/rg.exe", "bin/search.exe"]
            assert archive.read("bin/rg.exe") == source.encode()
            assert archive.read("resources/defaults") == b"windows"
            assert "resources/arm" not in archive.namelist()
        if installer:
            setup = root / f"{prefix}-setup.exe"
            extracted = root / f"extracted-{arch}"
            subprocess.run(["7zz", "x", f"-o{extracted}", setup], stdout=subprocess.DEVNULL, check=True)
            rg, = extracted.rglob("rg.exe")
            assert rg.read_text() == source and not list(extracted.rglob("rg"))
            defaults, = extracted.rglob("defaults")
            assert defaults.read_bytes() == b"windows" and not list(extracted.rglob("arm"))
        print(f"{arch} Windows staged files, sign command and update ZIP verified"
              + (", NSIS payload verified" if installer else ""))


def linux_packages(root):
    native(root, "package", "--target", "linux", error="--binary <path>")
    for arch, machine in [("x86_64", 62), ("aarch64", 183)]:
        elf = bytearray(64)
        elf[:6] = b"\x7fELF\x02\x01"
        struct.pack_into("<H", elf, 18, machine)
        (root / "main.elf").write_bytes(elf)
        out = root / f"linux-{arch}"
        native(root, "package", "--target", "linux", "--binary", "main.elf", "--output", out)
        assert sorted(p.name for p in (out / "bin").iterdir()) == ["rg", "search"]
        assert (out / "bin/rg").read_text() == "linux"
        assert not (out / "resources/defaults").exists()
        assert (out / "resources/arm").exists() == (arch == "aarch64")
        print(f"{arch} Linux staged files verified")


def main(installer):
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        for name in ["assets", "mac", "x64", "arm64", "linux"]:
            (root / name).mkdir()
        legacy_resource_directories_merge(root)
        check_before_generation(root)
        (root / "app.json").write_text(json.dumps(MANIFEST))
        for path, data in [("x64/rg.exe", "x64"), ("arm64/rg.exe", "arm64"), ("linux/rg", "linux"),
                           ("windows-data", "windows"), ("arm-data", "arm")]:
            (root / path).write_text(data)
        macos_warns_only_for_selected_external_bin(root)
        linux_packages(root)
        windows_packages(root, installer)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, default=Path(__file__).resolve().parents[2] / "zig-out/bin/native")
    parser.add_argument("--installer", action="store_true", help="requires makensis and 7zz on PATH")
    args = parser.parse_args()
    CLI = args.cli.resolve()
    main(args.installer)
