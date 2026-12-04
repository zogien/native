"""Drive packaged SDK hosts through LaunchServices. Run with --chromium after native cef install."""
import argparse
from contextlib import contextmanager
import json
import os
import plistlib
from pathlib import Path
import signal
import subprocess
import tempfile
import time
import uuid

REPO = Path(__file__).resolve().parents[2]
CLI = REPO / "zig-out/bin/native"
LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"


def wait(check, description, timeout=20):
    deadline = time.monotonic() + timeout
    while not check():
        assert time.monotonic() < deadline, f"timed out waiting for {description}"
        time.sleep(0.05)


def build_app(work, engine, single):
    subprocess.run([CLI, "init", "open-probe", "--template", "zig-core", "--framework", REPO], cwd=work, check=True)
    app = work / "open-probe"
    manifest = app / "app.json"
    config = json.loads(manifest.read_text())
    scheme = "nsprobe-" + uuid.uuid4().hex
    config.update(id=f"dev.native-sdk.{scheme}", single_instance=single, web_engine=engine,
                  file_associations=[{"name": "Probe document", "extensions": ["nsprobe"]}],
                  url_schemes=[{"scheme": scheme}])
    config.pop("shell")
    config["capabilities"] = ["webview"]
    manifest.write_text(json.dumps(config))
    (app / "src/bundle-id").write_text(config["id"])
    (app / "src/main.zig").write_bytes(Path(__file__).with_name("main.zig").read_bytes())
    if engine == "chromium":
        # The CEF build graph resolves its vendor tree relative to build.zig.
        subprocess.run([CLI, "eject"], cwd=app, check=True)
        (app / "third_party").symlink_to(REPO / "third_party", target_is_directory=True)
    subprocess.run([CLI, "build", f"-Dweb-engine={engine}"], cwd=app, check=True)
    bundle = work / "Probe.app"
    subprocess.run([CLI, "package", "--target", "macos", "--binary", "zig-out/bin/open-probe",
                    "--output", bundle, "--signing", "adhoc"], cwd=app, check=True)
    with (bundle / "Contents/Info.plist").open("rb") as plist:
        info = plistlib.load(plist)
    assert info["CFBundleURLTypes"][0]["CFBundleURLSchemes"] == [scheme]
    return bundle, scheme


def processes(bundle):
    binary = str(bundle / "Contents/MacOS/open-probe")
    rows = subprocess.check_output(["ps", "-axo", "pid=,command="], text=True).splitlines()
    result = []
    for row in rows:
        pid, command = row.split(None, 1)
        if command == binary or command.startswith(binary + " -psn_"):
            result.append(int(pid))
    return result


@contextmanager
def session(bundle, logs, *, silent=False, confirm=False):
    logs.mkdir()
    err = logs / "stderr"
    options = ["--env", f"OPEN_PROBE_DIR={logs}", "--env", f"NATIVE_SDK_DATA_DIR={logs}/profile", "--stderr", err]
    if confirm:
        options += ["--env", "OPEN_PROBE_CONFIRM=1"]
    if silent:
        options += ["--env", "OPEN_PROBE_SILENT=1"]

    def send(*args):
        subprocess.run(["open", *options, *args], check=True, timeout=15)
        options.clear()  # LaunchServices only applies the environment on cold start.

    try:
        yield send
    except BaseException:
        if err.exists():
            print(err.read_text(errors="replace")[-4000:], flush=True)
        raise
    finally:
        for pid in processes(bundle):
            os.kill(pid, signal.SIGTERM)
        wait(lambda: not processes(bundle), "probe to exit")
        # A dead PID can still be the active handler until LS retires its ASN.
        wait(lambda: not subprocess.check_output(["lsappinfo", "find", f"bundlepath={bundle}"],
                                                 text=True).strip(), "LaunchServices to retire the probe")


def record(logs, index):
    path = logs / f"{index}.bin"
    wait(path.exists, path.name)
    data = path.read_bytes()
    assert 0 < len(data) <= 4096, repr(data)
    return data


def exercise(work, engine, single):
    bundle, scheme = build_app(work, engine, single)
    subprocess.run([LSREGISTER, "-f", bundle], check=True)
    try:
        files = [work / name for name in ("a.nsprobe", "b c.nsprobe", "d.nsprobe")]
        for path in files:
            path.touch()
        url = f"{scheme}://hello?x=1&y=two%20words"
        logs = work / "files"
        with session(bundle, logs) as send:
            assert processes(bundle) == []
            send("-a", bundle, *files[:2])
            cold = record(logs, 0)
            assert cold == b"\0" + os.fsencode(files[0]) + b"\0" + os.fsencode(files[1]), repr(cold)
            pid, = processes(bundle)
            send("-a", bundle, files[2])
            hot = record(logs, 1)
            assert hot == b"\0" + os.fsencode(files[2]), repr(hot)
            assert processes(bundle) == [pid]
            send(url)
            assert record(logs, 2) == b"\0" + url.encode()
            assert processes(bundle) == [pid]
            print(f"{engine} single={single}, pid={pid}, cold={cold!r}, hot={hot!r}, URL={url!r}", flush=True)

            if engine == "chromium" and single:
                # An ordinary secondary may have switches resembling CEF's.
                args = ["--type=gpu-process", "two words", ""]
                env = dict(os.environ, OPEN_PROBE_DIR=str(logs), NATIVE_SDK_DATA_DIR=str(logs / "profile"))
                subprocess.run([bundle / "Contents/MacOS/open-probe", *args], cwd=work,
                               env=env, check=True, timeout=15)
                handoff = b"\0".join(os.fsencode(arg) for arg in [work, *args])
                assert record(logs, 3) == handoff
                assert processes(bundle) == [pid]
                print(f"direct handoff to pid={pid}: {handoff!r}", flush=True)

            if engine == "system" and not single:
                many = [work / (f"{i:03}-" + "x" * 190 + ".nsprobe") for i in range(300)]
                for path in many:
                    path.touch()
                send("-a", bundle, *many)
                received = []
                index = 3
                while len(received) < len(many):
                    cwd, *paths = record(logs, index).split(b"\0")
                    assert cwd == b""
                    received.extend(paths)
                    index += 1
                assert received == list(map(os.fsencode, many))
                print(f"300 paths in order across {index - 3} records", flush=True)

                long_url = f"{scheme}://" + "x" * 4100
                try:
                    send("-a", bundle, long_url, url)
                except subprocess.CalledProcessError as err:
                    print(f"SKIP oversized URL via open (exit {err.returncode}); covered by test-single-instance", flush=True)
                else:
                    assert record(logs, index) == b"\0" + url.encode()
                    wait(lambda: "dropped 1 system open item(s): field exceeds" in
                         (logs / "stderr").read_text(errors="replace"), "oversized URL warning")

        if engine == "chromium" and single:
            # Inspect the whole stream after the process exits, including any
            # unexpected child-process launches after the final expected record.
            records = [p.read_bytes() for p in sorted(logs.glob("*.bin"), key=lambda p: int(p.stem))]
            assert records == [cold, hot, b"\0" + url.encode(), handoff], records

        logs = work / "url"
        with session(bundle, logs) as send:
            send(url)
            assert record(logs, 0) == b"\0" + url.encode()
            pid, = processes(bundle)
            assert pid > 0
            if engine == "chromium":
                # Exercise a queued quit while CEF is pumping, before session
                # cleanup can signal the process and hide a stalled run loop.
                quit_url = f"{scheme}://quit"
                send(quit_url)
                assert record(logs, 1) == b"\0" + quit_url.encode()
                wait(lambda: not processes(bundle), "Chromium to honor quitApp")

        if engine == "system" and single:
            with session(bundle, work / "confirm", confirm=True) as send:
                send("-a", bundle, files[0])
                confirmed = record(work / "confirm", 0)
                assert confirmed == b"\0\0" + os.fsencode(files[0])
                send("-a", bundle, files[1])
                assert record(work / "confirm", 1) == b"\0\0" + os.fsencode(files[1])
                print(f"confirm system open: empty token, empty cwd, path={files[1]}", flush=True)

        if engine == "system" and not single:
            logs = work / "silent"
            with session(bundle, logs, silent=True) as send:
                send(bundle)
                ticks = logs / "ticks"
                wait(ticks.exists, "100 ms timer")
                before = ticks.stat().st_size
                start = time.monotonic()
                send("-a", bundle, *files[:2])
                # Sample throughout the hold: a timer resuming only at the end fails.
                for _ in range(4):
                    time.sleep(1)
                    after = ticks.stat().st_size
                    assert after > before, "main-thread timer stalled"
                    before = after
                warning = ("warning: dropped 2 system open item(s): core was not listening on "
                           "native-sdk.app.launches at timeout")
                stderr = logs / "stderr"
                wait(lambda: warning in stderr.read_text(errors="replace").splitlines(), "hold warning", 4)
                assert stderr.read_text(errors="replace").splitlines().count(warning) == 1
                elapsed = time.monotonic() - start
                assert 4.8 <= elapsed < 8 and len(processes(bundle)) == 1
                print(f"silent core: timer still ticking, two items dropped after {elapsed:.2f}s", flush=True)
    finally:
        subprocess.run([LSREGISTER, "-u", bundle], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--chromium", action="store_true")
    args = parser.parse_args()
    check = subprocess.run(["open", "-Ra", "Finder"], capture_output=True, text=True)
    if check.returncode:
        print(f"SKIP LaunchServices: cannot resolve Finder: {check.stderr.strip()}", flush=True)
        return
    subprocess.run(["zig", "build", "cli"], cwd=REPO, check=True)
    for single in (False, True):
        # LaunchServices suppresses URL scheme bindings for bundles under /tmp.
        with tempfile.TemporaryDirectory(prefix="nsopen-", dir=Path.home()) as temp:
            exercise(Path(temp).resolve(), "chromium" if args.chromium else "system", single)


if __name__ == "__main__":
    main()
