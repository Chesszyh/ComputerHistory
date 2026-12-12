#!/usr/bin/env python3
"""Exercise behavior rollup through the CLI and test-owned supervisor processes."""

import datetime
import gzip
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

BINARY = Path(sys.argv[1]).resolve()
ENV = dict(os.environ, COMPUTER_HISTORY_NOTIFICATIONS="0")
LAUNCHED = "生成任务启动：行为归档"
COMPLETED = "生成任务完成：行为归档"
FAILED = "生成任务失败：行为归档"


def command(root, *args):
    return [BINARY, *args, "--out", root]


def run(root, *args, ok=True, env=ENV):
    result = subprocess.run(command(root, *args), env=env, capture_output=True, text=True, timeout=15)
    assert (result.returncode == 0) == ok, (result.stdout, result.stderr)
    return result


def wait_for(predicate, log, timeout=12):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.05)
    raise AssertionError(log.read_text() if log.exists() else str(log))


def segment(root, sid, *, sealed=True, compressed=False):
    directory = root / "segments" / sid
    directory.mkdir(parents=True, exist_ok=True)
    stamp = datetime.datetime.strptime(sid, "%Y-%m-%dT%H-%M-%SZ").isoformat() + "Z"
    body = json.dumps({
        "timestamp": stamp, "kind": "mouse.click", "app": {"bundleIdentifier": "example.behavior"},
        "window": {"windowID": 21, "title": "Private synthetic title", "url": "https://example.invalid/private"},
        "mouse": {"target": {"role": "AXButton", "title": "Private synthetic control"}},
    }) + "\n"
    if compressed:
        (directory / "events.jsonl.gz").write_bytes(gzip.compress(body.encode()))
    else:
        (directory / "events.jsonl").write_text(body)
    metadata = {"endedAt": stamp, "firstEventAt": stamp, "eventCount": 1} if sealed else {}
    pending = directory / "metadata.new"
    pending.write_text(json.dumps(metadata))
    pending.replace(directory / "metadata.json")
    return directory


def archive(root):
    return root / "behavior-rollup.jsonl"


def sealed_ids(root):
    if not archive(root).exists():
        return []
    return [row["segment_id"] for row in map(json.loads, archive(root).read_text().splitlines())
            if row["type"] == "segment" and row["status"] == "sealed"]


def verify_cli(root):
    plain, compressed = "2025-01-01T00-00-00Z", "2025-01-01T00-10-00Z"
    segment(root, plain)
    segment(root, compressed, compressed=True)
    # A local command must succeed even when the model configuration cannot be loaded.
    (root / "model.json").write_text("{ broken model configuration")
    with tempfile.TemporaryFile() as output:
        workers = []
        try:
            for _ in range(3):
                workers.append(subprocess.Popen(command(root, "behavior-rollup"), env=ENV,
                                                stdout=output, stderr=output))
            codes = [worker.wait(timeout=15) for worker in workers]
            output.seek(0)
            assert codes == [0, 0, 0], output.read().decode()
        finally:
            for worker in workers:
                if worker.poll() is None:
                    worker.kill()
                    worker.wait(timeout=5)
    assert sealed_ids(root) == [plain, compressed], sealed_ids(root)
    original = archive(root).read_bytes()
    assert b"Private synthetic" not in original and b"example.invalid" not in original
    assert archive(root).stat().st_mode & 0o777 == 0o600
    with archive(root).open("ab") as stream:
        stream.write(b'{"schema_version":1')
    output = run(root, "behavior-rollup").stdout
    assert "新增封口段 0 个，已归档跳过 2 个" in output, output
    assert archive(root).read_bytes() == original
    with archive(root).open("ab") as stream:
        stream.write(b"broken\n")
    error = run(root, "behavior-rollup", ok=False)
    assert "行为归档失败" in error.stderr and "行损坏" in error.stderr and not error.stdout
    assert archive(root).read_bytes() == original + b"broken\n"
    print("PASS: concurrent CLI writers, gzip, idempotency, tail repair, no plaintext, corruption exit status")


def verify_supervisor(root, no_model, summarizing):
    archived, startup, next_id, unreadable = [f"2025-01-01T00-{minute}-00Z" for minute in ("00", "10", "20", "30")]
    segment(root, archived)
    run(root, "behavior-rollup")
    segment(root, startup)
    next_segment = segment(root, next_id, sealed=False)
    next_metadata = next_segment / "metadata.json"
    (root / "control.json").write_text(json.dumps({"recording": False, "summarizing": summarizing}))
    (root / "config.json").write_text(json.dumps({"retention": {"maxAgeDays": 0}}))
    (root / "model.json").write_text("{ broken unused configuration")
    args = ["supervise", "--memorize-interval", "0"] + (["--no-model"] if no_model else [])
    log = root / "supervisor.out"
    with log.open("wb", buffering=0) as output:
        process = subprocess.Popen(command(root, *args), env=ENV, stdout=output, stderr=output,
                                   start_new_session=True)
        try:
            wait_for(lambda: log.read_text().count(COMPLETED) >= 1, log)
            assert sealed_ids(root) == [archived, startup]
            assert next_metadata.read_text() == "{}"
            # Replace metadata in the same directory after it has already been seen.
            segment(root, next_id)
            wait_for(lambda: log.read_text().count(COMPLETED) >= 2, log)
            assert sealed_ids(root) == [archived, startup, next_id]
            missing = segment(root, unreadable, compressed=True)
            (missing / "events.jsonl.gz").unlink()
            wait_for(lambda: FAILED in log.read_text(), log)
            # Wait through several polls. A failed source with unchanged metadata must not spin.
            time.sleep(3.2)
            text = log.read_text()
            assert text.count(LAUNCHED) == 3 and text.count(COMPLETED) == 2 and text.count(FAILED) == 1, text
            assert not (root / "requests").exists() and not (root / "memories").exists()
        finally:
            try:
                run(root, "--stop")
                assert process.wait(timeout=8) == 0
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=5)
    print(f"PASS: startup and new seals with --no-model={no_model}, summarizing={summarizing}; no repeat on failed source")


with tempfile.TemporaryDirectory(prefix="behavior-rollup-") as temp:
    base = Path(temp)
    for name, check in [
        ("cli", verify_cli),
        ("no-model", lambda root: verify_supervisor(root, no_model=True, summarizing=True)),
        ("summary-paused", lambda root: verify_supervisor(root, no_model=False, summarizing=False)),
    ]:
        root = base / name
        root.mkdir()
        check(root)
