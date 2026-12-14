"""Build and drive a real single-instance TypeScript app on a desktop host."""
import argparse
import contextlib
import json
import os
import re
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import time


if os.name != "nt":
    import fcntl


REPO = Path(__file__).resolve().parents[2]
EXE = ".exe" if os.name == "nt" else ""


def wait_for(check, process, timeout=30):
    deadline = time.monotonic() + timeout
    while not check():
        assert process.poll() is None, f"primary exited with {process.returncode}"
        assert time.monotonic() < deadline, "timed out waiting for the primary"
        time.sleep(0.05)


@contextlib.contextmanager
def primary(binary, cwd, env, *args, stderr=None):
    with subprocess.Popen([binary, *args], cwd=cwd, env=env, stderr=stderr) as process:
        try:
            yield process
        finally:
            if process.poll() is None:
                process.kill()
            process.wait(timeout=5)


def secondary(binary, cwd, env, *args, expect=0):
    code = subprocess.run([binary, *args], cwd=cwd, env=env, timeout=15).returncode
    assert code == expect, f"expected exit {expect}, got {code}"


def exercise_lock_files(binary, work):
    root = work / "restore"
    lock = root / "data/.native-sdk-instance.lock"
    lock.parent.mkdir(parents=True)
    runtime = work / "lock-ipc"
    runtime.mkdir(mode=0o700)
    log = work / "lock-probe.bin"
    env = dict(os.environ, NATIVE_SDK_DATA_DIR=str(root), TMPDIR=str(runtime),
               XDG_RUNTIME_DIR=str(runtime), LAUNCH_PROBE_LOG=str(log))
    lock.touch()
    lock.chmod(0o644)
    inode = lock.stat().st_ino
    with primary(binary, work, env) as owner:
        wait_for(log.exists, owner)
        assert lock.stat().st_ino == inode and stat.S_IMODE(lock.stat().st_mode) == 0o600
        secondary(binary, work, env, "restored", "two words", "")
        expected = os.fsencode(work.resolve()) + b"\0restored\0two words\0"
        wait_for(lambda: log.read_bytes() == expected, owner)
        print(f"restored lock: 0644 -> 0600, same inode, secondary exit=0, core={expected!r}", flush=True)

    def assert_standalone(kind, reason):
        log.unlink()
        stderr = work / f"{kind}.stderr"
        with stderr.open("wb") as stream, primary(binary, work, env, stderr=stream) as app:
            expected = b"" if sys.platform == "darwin" else b"SingleInstanceNotOwned"
            wait_for(lambda: log.exists() and log.read_bytes() == expected, app)
            warning, = [line for line in stderr.read_text().splitlines() if "running without instance ownership" in line]
            assert reason in warning and app.poll() is None, warning
            if kind == "endpoint":
                with lock.open("r+b") as contender:
                    fcntl.flock(contender, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    assert contender.read() == b""
            print(f"{kind}: standalone core running, stderr: {warning}", flush=True)

    # A regular file at the old socket path forces listener initialization to fail
    # after taking the lock. A subsequent process must be able to take the lock.
    sock, = runtime.glob("*.sock")
    sock.unlink()
    sock.write_bytes(b"keep endpoint file")
    assert_standalone("endpoint", "endpoint")
    assert sock.read_bytes() == b"keep endpoint file"
    sock.unlink()
    # The standalone run left an empty log on macOS: wait for the
    # replacement's own write, or the secondary may claim the lock first.
    log.unlink()
    with primary(binary, work, env) as replacement:
        wait_for(lambda: log.exists() and log.read_bytes() == b"", replacement)
        secondary(binary, work, env, "after-endpoint-failure")
        wait_for(lambda: log.read_bytes().endswith(b"\0after-endpoint-failure"), replacement)

    lock.unlink()
    lock.mkdir(mode=0o755)
    original_mode = stat.S_IMODE(lock.stat().st_mode)
    assert_standalone("directory", "lock")
    assert lock.is_dir() and stat.S_IMODE(lock.stat().st_mode) == original_mode
    lock.rmdir()

    target = work / "target.txt"
    target.write_bytes(b"preserve these bytes")
    target.chmod(0o644)
    for kind in ("symlink", "hardlink"):
        if kind == "symlink":
            lock.symlink_to(target)
        else:
            os.link(target, lock)
        assert_standalone(kind, "lock")
        assert lock.samefile(target) and lock.is_symlink() == (kind == "symlink")
        mode, contents = stat.S_IMODE(target.stat().st_mode), target.read_bytes()
        assert (mode, contents) == (0o644, b"preserve these bytes")
        print(f"{kind} target: mode={mode:04o}, contents={contents!r}", flush=True)
        lock.unlink()


def exercise_exfat(binary, work):
    image = work / "profile.dmg"
    volume = work / "volume"
    volume.mkdir()
    subprocess.run(["hdiutil", "create", "-size", "64m", "-fs", "ExFAT", "-volname", "LaunchProbe", image],
                   check=True)
    attach = subprocess.run(["hdiutil", "attach", "-nobrowse", "-mountpoint", volume, image],
                            capture_output=True, text=True)
    if attach.returncode:
        print(f"SKIP exFAT: hdiutil attach exited {attach.returncode}: {attach.stderr.strip() or attach.stdout.strip()}",
              flush=True)
        return
    try:
        assert volume.is_mount(), "exFAT image did not mount at the requested path"
        root = volume / "profile"
        log = work / "exfat.bin"
        env = dict(os.environ, LAUNCH_PROBE_LOG=str(log), NATIVE_SDK_DATA_DIR=str(root))
        with primary(binary, work, env) as owner:
            wait_for(log.exists, owner)
            assert log.read_bytes() == b"", f"exFAT core failed to open launches: {log.read_bytes()!r}"
            mode = stat.S_IMODE((root / "data/.native-sdk-instance.lock").stat().st_mode)
            secondary(binary, work, env, "exfat-handoff", "two words", "")
            expected = os.fsencode(work.resolve()) + b"\0exfat-handoff\0two words\0"
            wait_for(lambda: log.read_bytes() == expected, owner)
            print(f"exFAT lock={mode:04o}, secondary exit=0, primary {owner.pid} received {log.read_bytes()!r}",
                  flush=True)
    finally:
        subprocess.run(["hdiutil", "detach", volume], check=True)


def exercise_routing(binary, work, *, distinct_runtime):
    work.mkdir()
    cwd = work / "caller"
    cwd.mkdir()
    logs = [work / "a.bin", work / "b.bin"]
    envs = []
    for name, log in zip(("a", "b"), logs):
        home = work / f"home-{name}"
        home.mkdir()
        runtime = work / (f"ipc-{name}" if distinct_runtime else "ipc")
        runtime.mkdir(mode=0o700, exist_ok=True)
        env = dict(os.environ, HOME=str(home), TMPDIR=str(runtime), XDG_RUNTIME_DIR=str(runtime),
                   LAUNCH_PROBE_LOG=str(log))
        env.pop("XDG_DATA_HOME", None)
        env.pop("NATIVE_SDK_DATA_DIR", None)
        if distinct_runtime:
            env["NATIVE_SDK_DATA_DIR"] = str(work / f"root-{name}")
        envs.append(env)

    def payload(arg):
        return os.fsencode(cwd.resolve()) + b"\0" + os.fsencode(arg)

    a, b = envs
    with primary(binary, work, a) as first:
        wait_for(logs[0].exists, first)
        assert any(Path(a["TMPDIR"]).glob("*.sock"))
        secondary(binary, cwd, a, "control-a")
        wait_for(lambda: logs[0].read_bytes() == payload("control-a"), first)
        with primary(binary, work, b) as second:
            wait_for(logs[1].exists, second)
            assert any(Path(b["TMPDIR"]).glob("*.sock"))
            secondary(binary, cwd, b, "control-b")
            wait_for(lambda: logs[1].read_bytes() == payload("control-b"), second)
            caller = dict(a, TMPDIR=b["TMPDIR"], XDG_RUNTIME_DIR=b["XDG_RUNTIME_DIR"])
            code = subprocess.run([binary, "intended-for-a"], cwd=cwd, env=caller, timeout=15).returncode
            if code == 0:
                wait_for(lambda: any(log.read_bytes() == payload("intended-for-a") for log in logs), first)
            observed = [log.read_bytes() for log in logs]
            print(f"{work.name}: exit={code}, A={observed[0]!r}, B={observed[1]!r}", flush=True)
            assert (code, observed) == (0, [payload("intended-for-a"), payload("control-b")])
            caller = dict(b, TMPDIR=a["TMPDIR"], XDG_RUNTIME_DIR=a["XDG_RUNTIME_DIR"])
            secondary(binary, cwd, caller, "intended-for-b")
            wait_for(lambda: logs[1].read_bytes() == payload("intended-for-b"), second)
            assert logs[0].read_bytes() == payload("intended-for-a")
            print(f"{work.name} reverse: exit=0, A={logs[0].read_bytes()!r}, B={logs[1].read_bytes()!r}", flush=True)
            assert first.poll() is None and second.poll() is None


def exercise(binary, work, bundle_id):
    runtime = work / "ipc"
    runtime.mkdir(mode=0o700)
    home = work / "home"
    home.mkdir()
    cwd = work / "second cwd"
    cwd.mkdir()
    log = work / "received.bin"
    env = dict(os.environ, HOME=str(home), XDG_DATA_HOME=str(home / "data"),
               XDG_RUNTIME_DIR=str(runtime), TMPDIR=str(runtime), LAUNCH_PROBE_LOG=str(log))
    env.pop("NATIVE_SDK_DATA_DIR", None)
    data = (home / "Library/Application Support" if sys.platform == "darwin" else home / "data") / bundle_id
    with primary(binary, work, env) as owner:
        wait_for(log.exists, owner)
        secondary(binary, cwd, env, "--open", "two words", "")
        expected = os.fsencode(cwd.resolve()) + b"\0--open\0two words\0"
        wait_for(lambda: log.read_bytes() == expected, owner)
        print(f"default primary {owner.pid} received {expected!r}", flush=True)
        assert (data / ".native-sdk-instance.lock").is_file()
        sock, = runtime.glob("*.sock")
        assert stat.S_IMODE(sock.stat().st_mode) == 0o600
        assert stat.S_IMODE(runtime.stat().st_mode) == 0o700
        large = ["路径/" + str(i) + "a" * 240 for i in range(400)] + [""]
        secondary(binary, cwd, env, *large)
        full_record = os.fsencode(cwd.resolve()) + b"".join(b"\0" + arg.encode() for arg in large)
        wait_for(lambda: log.read_bytes() == full_record, owner)
        print(f"large handoff: {len(full_record)} bytes, {len(large)} arguments, exit=0", flush=True)
        secondary(binary, cwd, env, *(["x" * 1024] * 256), expect=6)

    # SIGKILL leaves the socket behind and releases the kernel lock.
    assert owner.returncode == -signal.SIGKILL and sock.exists()
    log.unlink()
    with primary(binary, work, env) as replacement:
        wait_for(log.exists, replacement)
        secondary(binary, cwd, env, "recovered")
        wait_for(lambda: log.read_bytes().endswith(b"\0recovered"), replacement)

    root = work / ("profile" * 20)
    log.unlink()
    with primary(binary, work, env, "--native-data-dir", str(root)) as owner:
        wait_for(log.exists, owner)
        alias = str(root / ".." / root.name)
        secondary(binary, cwd, dict(env, NATIVE_SDK_DATA_DIR=alias), "via-env")
        wait_for(lambda: log.read_bytes().endswith(b"\0via-env"), owner)
        secondary(binary, cwd, env, "--native-data-dir", alias, "via-flag")
        wait_for(lambda: log.read_bytes() == os.fsencode(cwd.resolve()) + b"\0via-flag", owner)
        # Another root runs beside it. On Linux both share one session
        # bus (CI runs this probe in one dbus-run-session), so GTK must not
        # fold the second launch into the first process.
        other_log = work / "other.bin"
        other_env = dict(env, LAUNCH_PROBE_LOG=str(other_log))
        with primary(binary, work, other_env, "--native-data-dir", str(work / "other")) as other:
            wait_for(other_log.exists, other)
            secondary(binary, cwd, dict(other_env, NATIVE_SDK_DATA_DIR=str(work / "other")), "to-other")
            wait_for(lambda: other_log.read_bytes().endswith(b"\0to-other"), other)
            assert owner.poll() is None and other.poll() is None
            assert log.read_bytes() == os.fsencode(cwd.resolve()) + b"\0via-flag"
            print(f"second root {other.pid} runs beside {owner.pid} and receives its own launches", flush=True)

    # Concurrent first opens of a previously absent lock file must converge
    # on one live primary. A burst can legitimately fill the core's queue.
    race_root = work / "concurrent"
    log.unlink()
    with contextlib.ExitStack() as stack:
        contenders = [stack.enter_context(primary(binary, work, env, "--native-data-dir",
                                                   str(race_root), str(i))) for i in range(12)]
        deadline = time.monotonic() + 15
        while sum(p.poll() is None for p in contenders) > 1 and time.monotonic() < deadline:
            time.sleep(0.02)
        codes = [p.poll() for p in contenders]
        assert codes.count(None) == 1 and all(c in (None, 0, 5) for c in codes), codes
        wait_for(log.exists, next(p for p in contenders if p.poll() is None))

    # The lock holder can exit between taking the lock and binding its socket.
    # An already-started secondary must then claim the directory itself.
    log.unlink()
    with (root / "data/.native-sdk-instance.lock").open("r+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        with primary(binary, work, env, "--native-data-dir", str(root)) as waiting:
            time.sleep(0.25)
            assert waiting.poll() is None and not log.exists()
            fcntl.flock(lock, fcntl.LOCK_UN)
            wait_for(log.exists, waiting)
            secondary(binary, cwd, env, "--native-data-dir", str(root), "took-over")
            wait_for(lambda: log.read_bytes().endswith(b"\0took-over"), waiting)

    silent_env = env.copy()
    del silent_env["LAUNCH_PROBE_LOG"]
    # A fresh runtime directory makes the listener's publication observable.
    silent_runtime = work / "silent-ipc"
    silent_runtime.mkdir(mode=0o700)
    silent_env.update(TMPDIR=str(silent_runtime), XDG_RUNTIME_DIR=str(silent_runtime))
    with primary(binary, work, silent_env) as owner:
        wait_for(lambda: any(silent_runtime.glob("*.sock")), owner)
        start = time.monotonic()
        secondary(binary, cwd, silent_env, expect=4)
        elapsed = time.monotonic() - start
        assert 9.7 <= elapsed < 12, f"unexpected hold time {elapsed}"
        print(f"unopened source returned exit 4 after {elapsed:.2f}s", flush=True)


def build_probe(work, *, slow=False, repo=REPO):
    cli = repo / "zig-out/bin" / ("native" + EXE)
    name = "slow-stop" if slow else "launch-probe"
    template = ["--template", "zig-core"] if slow else []
    subprocess.run([cli, "init", name, *template, "--framework", repo], cwd=work, check=True)
    app = work / name
    manifest = app / "app.json"
    config = json.loads(manifest.read_text())
    config["single_instance"] = True
    if slow:
        config["version"] = "2.13.47"
        # The generated native shell also runs in the GTK-only Linux smoke job.
        (app / "src/main.zig").write_bytes(Path(__file__).with_name("slow-stop.zig").read_bytes())
    else:
        config["permissions"].append("filesystem")
        (app / "src/core.ts").write_bytes(Path(__file__).with_name("core.ts").read_bytes())
        (app / "src/app.native").write_text("<column><text>Launch probe</text></column>\n")
    manifest.write_text(json.dumps(config))
    subprocess.run([cli, "build"], cwd=app, check=True)
    return app / "zig-out/bin" / (name + EXE), config["id"]


def exercise_launcher_info(owner_binary, caller_binary, work):
    # The two fixtures share a data root, but have different executable paths
    # and manifest versions. The fields must come from the secondary.
    alias = caller_binary
    if os.name != "nt":
        alias = work / "symlink to launcher"
        alias.symlink_to(caller_binary)
    base = os.fsencode(work.resolve()) + b"\0two words\0"
    cases = (
        ("LAUNCH_INFO_LOG", owner_binary, True, False),
        ("LAUNCH_CONFIRM_INFO_LOG", alias, True, True),
        ("LAUNCH_PROBE_LOG", alias, False, False),
    )
    for key, launcher, include_info, confirm in cases:
        executable = launcher.resolve()
        version = json.loads((executable.parents[2] / "app.json").read_text())["version"]
        prefix = b"\xfe" + version.encode() + b"\0" + os.fsencode(executable) + b"\0" if include_info else b""
        log = work / (key + ".bin")
        env = dict(os.environ, NATIVE_SDK_DATA_DIR=str(work / "info-profile"), **{key: str(log)})
        with primary(owner_binary, work, env) as owner:
            wait_for(log.exists, owner)
            secondary(launcher, work, dict(env, LAUNCH_PROBE_LOG=str(log)), "two words", "")
            expected = prefix + base
            wait_for(lambda: log.read_bytes().endswith(expected), owner)
            data = log.read_bytes()
            if confirm:
                token, data = data.split(b"\0", 1)
                assert re.fullmatch(b"[0-9a-f]{16}", token)
            assert data == expected, data
            print(f"{key}: exit=0, record={data!r}", flush=True)


def exercise_packaged(binary, work):
    app = binary.parents[2]
    bundle = work / "LaunchProbe.app"
    subprocess.run([REPO / "zig-out/bin/native", "package", "--target", "macos",
                    "--binary", binary, "--output", bundle, "--signing", "adhoc"], cwd=app, check=True)
    executable = bundle / "Contents/MacOS" / binary.name
    log = work / "packaged.bin"
    env = dict(os.environ, NATIVE_SDK_DATA_DIR=str(work / "packaged-profile"), LAUNCH_CONFIRM_INFO_LOG=str(log))
    args = ["路径/" + "x" * 240 + str(i) for i in range(400)] + [""]
    with primary(executable, work, env) as owner:
        wait_for(log.exists, owner)
        secondary(executable, work, env, *args)
        token, body = log.read_bytes().split(b"\0", 1)
        version = json.loads((app / "app.json").read_text())["version"]
        expected = b"\xfe" + b"\0".join([version.encode(), os.fsencode(executable), os.fsencode(work.resolve()), *(a.encode() for a in args)])
        assert re.fullmatch(b"[0-9a-f]{16}", token) and body == expected
        print(f"packaged confirm,info: {len(body) + 17} bytes verified, exit=0", flush=True)


def build_legacy_probe(work):
    # CI's checkout is shallow. Build the pinned fixture in a separate tree
    # so building the old SDK cannot replace the CLI or caches under test.
    revision = "c9c0161779491bc6fbe36076bafd947ff8979ec7"
    repo = work / "legacy-sdk"
    subprocess.run(["git", "init", "-q", repo], check=True)
    upstream = subprocess.check_output(["git", "remote", "get-url", "origin"], cwd=REPO, text=True).strip()
    subprocess.run(["git", "fetch", "-q", "--depth=1", upstream, revision], cwd=repo, check=True)
    subprocess.run(["git", "checkout", "-q", "--detach", revision], cwd=repo, check=True)
    subprocess.run(["npm", "ci", "--prefix", "packages/core"], cwd=repo, check=True)
    subprocess.run(["zig", "build", "cli"], cwd=repo, check=True)
    app = work / "legacy"
    app.mkdir()
    binary, _ = build_probe(app, repo=repo)
    return binary


def exercise_legacy(current, legacy, work):
    for owner_bin, caller in ((legacy, current), (current, legacy)):
        log = work / ("legacy-owner" if owner_bin == legacy else "new-owner")
        env = dict(os.environ, NATIVE_SDK_DATA_DIR=str(work / "interop-profile"), LAUNCH_CONFIRM_LOG=str(log))
        with primary(owner_bin, work, env) as owner:
            wait_for(log.exists, owner)
            secondary(caller, work, env, "interop", "")
            token, cwd, arg, empty = log.read_bytes().split(b"\0")
            assert re.fullmatch(b"[0-9a-f]{16}", token) and (cwd, arg, empty) == (os.fsencode(work.resolve()), b"interop", b"")
            before = log.read_bytes()
            secondary(caller, work, env, "x" * 4097, expect=6)
            assert log.read_bytes() == before
            print(f"{log.name}: confirmed one small launch, oversized exit=6", flush=True)


def exercise_activation_tokens(owner_binary, launcher, work):
    # The secondary must load GTK, whose constructor removes both variables
    # before main. Observe the token on the other side of the real transport.
    assert "libgtk-4.so" in subprocess.check_output(["ldd", launcher], text=True)
    log, token = work / "gtk-ready", work / "gtk-token"
    env = dict(os.environ, LAUNCH_PROBE_LOG=str(log), LAUNCH_RECEIPT=str(work / "gtk-record"),
               LAUNCH_ACTIVATION_LOG=str(token), NATIVE_SDK_DATA_DIR=str(work / "gtk-profile"))
    with primary(owner_binary, work, env) as owner:
        wait_for(log.exists, owner)
        for xdg, startup, arg, expected in (
            ("xdg-small", "fallback", "small", b"xdg-small"),
            ("xdg-large", "fallback", "x" * 8000, b"xdg-large"),
            ("", "startup-only", "fallback", b"startup-only"),
        ):
            secondary(launcher, work, dict(env, XDG_ACTIVATION_TOKEN=xdg, DESKTOP_STARTUP_ID=startup), arg)
            actual = token.read_bytes()
            assert actual == expected, (actual, expected)
            print(f"GTK handoff: owner took {actual!r}, argument size {len(arg)}", flush=True)


def exercise_admission_deadlines(owner_binary, launcher, legacy, work):
    for index, (caller, delay, expected) in enumerate((
        (launcher, 7000, 0), (launcher, 9900, 4), (legacy, 9900, 4),
    )):
        if caller is None:
            continue
        log, receipt = work / f"attach-{index}", work / f"receipt-{index}"
        env = dict(os.environ, LAUNCH_PROBE_LOG=str(log), LAUNCH_RECEIPT=str(receipt),
                   LAUNCH_ATTACH_DELAY_MS=str(delay), NATIVE_SDK_DATA_DIR=str(work / "attach-profile"))
        with primary(owner_binary, work, env) as owner:
            wait_for(log.exists, owner)
            secondary(caller, work, env, "admission", expect=expected)
            wait_for(lambda: log.read_bytes() == b"settled", owner)
            assert receipt.exists() == (expected == 0)
            if receipt.exists():
                assert receipt.read_bytes().endswith(b"\0admission")
            print(f"attach at {delay} ms: exit={expected}, delivered={receipt.exists()}", flush=True)


def exercise_closing(binary, work, delay=3000, expected=None):
    log = work / "stopping.bin"
    started = work / "started.bin"
    log.unlink(missing_ok=True)
    started.unlink(missing_ok=True)
    env = dict(os.environ, NATIVE_SDK_DATA_DIR=str(work / "closing-profile"), LAUNCH_PROBE_LOG=str(log))
    with primary(binary, work, dict(env, STOP_DELAY_MS=str(delay))) as owner:
        wait_for(lambda: log.exists() and log.read_bytes() == b"stopping", owner)
        start = time.monotonic()
        with primary(binary, work, dict(env, LAUNCH_PROBE_LOG=str(started)), "relaunch", "two words") as later:
            if expected is None:
                wait_for(started.exists, later)
                record = os.fsencode(work.resolve()) + b"\0relaunch\0two words"
                assert started.read_bytes() == record and owner.wait(timeout=1) == 0
                print(f"stop hook ({delay}ms) -> new primary {later.pid} at +{time.monotonic()-start:.3f}s: {record!r}",
                      flush=True)
            else:
                assert later.wait(timeout=12) == expected and not started.exists()
                print(f"stop hook ({delay}ms) -> exit {expected} at +{time.monotonic()-start:.3f}s", flush=True)


def exercise_fast_close(binary, work, attempts=12):
    successes = 0
    results = []
    for index in range(attempts):
        case = work / f"fast-close-{index}"
        case.mkdir()
        record = case / "received"
        startup = case / "startup-arg"
        env = dict(os.environ, NATIVE_SDK_DATA_DIR=str(case / "profile"), LAUNCH_CONFIRM_LOG=str(record))
        with primary(binary, case, env) as owner:
            wait_for(record.exists, owner)
            replacement_env = dict(env, LAUNCH_CONFIRM_LOG=str(case / "ready"), LAUNCH_STARTUP_LOG=str(startup))
            with primary(binary, case, replacement_env, "close") as later:
                assert owner.wait(timeout=12) == 0
                token, cwd, arg = record.read_bytes().split(b"\0")
                assert re.fullmatch(b"[0-9a-f]{16}", token) and (cwd, arg) == (os.fsencode(case.resolve()), b"close")
                wait_for(lambda: later.poll() is not None or (startup.exists() and startup.read_bytes() == b"close"),
                         later, timeout=12)
                if later.poll() is None and startup.read_bytes() == b"close":
                    successes += 1
                else:
                    results.append((index, later.poll()))
    print(f"fast confirm shutdown: {successes}/{attempts} takeovers with startup argv[1]='close'; failures={results}",
          flush=True)
    assert successes == attempts, results


def exercise_confirm(binary, work):
    log = work / "confirm.bin"
    env = dict(os.environ, NATIVE_SDK_DATA_DIR=str(work / "confirm-profile"), LAUNCH_CONFIRM_LOG=str(log))
    with primary(binary, work, env) as owner:
        wait_for(log.exists, owner)
        tokens = set()
        for action, code in (("a", 0), ("r", 8), ("t", 3)):
            start = time.monotonic()
            proc = subprocess.run([binary, action], cwd=work, env=env, capture_output=True, timeout=15)
            exit_ns = time.time_ns()
            elapsed = time.monotonic() - start
            assert proc.returncode == code, (proc.returncode, proc.stderr)
            token, cwd, arg = log.read_bytes().split(b"\0")
            assert re.fullmatch(b"[0-9a-f]{16}", token) and token not in tokens
            tokens.add(token)
            assert (cwd, arg) == (os.fsencode(work.resolve()), action.encode())
            processed_ns = log.stat().st_mtime_ns
            if code == 0:
                assert exit_ns - processed_ns >= 150_000_000
            if code == 8:
                assert b"document is locked" in proc.stderr
            if code == 3:
                assert 9.7 <= elapsed < 12
                wait_for(lambda: log.read_bytes() == b"unknown_token", owner)
            print(f"confirm {action}: processed_ns={processed_ns} exit_ns={exit_ns} elapsed={elapsed:.3f}s "
                  f"exit={code} stderr={proc.stderr.decode().strip()!r}", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--launch-info-only", action="store_true", help="run the cross-platform launcher info cases")
    parser.add_argument("--legacy-binary", type=Path, help="also drive a probe built from c9c01617")
    options = parser.parse_args()
    subprocess.run(["zig", "build", "cli", "test-single-instance"], cwd=REPO, check=True)
    with tempfile.TemporaryDirectory(prefix="nsl-", dir=None if os.name == "nt" else "/tmp") as temp:
        work = Path(temp).resolve()
        binary, bundle_id = build_probe(work)
        legacy = options.legacy_binary
        if legacy is None and sys.platform == "darwin" and os.environ.get("GITHUB_ACTIONS") == "true":
            legacy = build_legacy_probe(work)
        if legacy:
            exercise_legacy(binary, legacy.resolve(), work)
        slow, _ = build_probe(work, slow=True)
        exercise_launcher_info(binary, slow, work)
        if options.launch_info_only or os.name == "nt":
            return
        exercise_admission_deadlines(slow, binary, legacy.resolve() if legacy else None, work)
        if sys.platform == "linux":
            exercise_activation_tokens(slow, binary, work)
        exercise_confirm(binary, work)
        exercise_fast_close(binary, work)
        if sys.platform == "darwin":
            exercise_packaged(binary, work)
            exercise_exfat(binary, work)
        exercise_lock_files(binary, work)
        exercise(binary, work, bundle_id)
        exercise_routing(binary, work / "different-runtime", distinct_runtime=True)
        exercise_routing(binary, work / "different-home", distinct_runtime=False)
        exercise_closing(slow, work)
        exercise_closing(slow, work, delay=11500, expected=9)


if __name__ == "__main__":
    main()
