"""使用隔离目录验证清除范围、删除状态、字面检索与保留期限。"""
import http.server
import threading
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve()
query = Path(__file__).resolve().parents[1] / "skills/computerhistory-recall/scripts/query_history.py"


def run(root, *args, success=True):
    result = subprocess.run([binary, *args, "--out", root], capture_output=True, text=True, timeout=20)
    assert (result.returncode == 0) == success, (args, result.stdout, result.stderr)
    return result.stdout


def write(root, path, data):
    file = root / path
    file.parent.mkdir(exist_ok=True, parents=True)
    file.write_text(data if isinstance(data, str) else json.dumps(data), encoding="utf-8")
    return file


def recall(root):
    result = subprocess.check_output([sys.executable, query, "--root", root, "--query", "Computer",
                                      "--format", "json"], timeout=10)
    return json.loads(result)["matched"]


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    memory = write(root, "memories/2026-01-02T10-00-00Z-abcd-10min-memory-summary.md",
                   "---\ntitle: Test\ngeneration: model\napplications: []\n---\n"
                   "## Recording\n### Notes\nSyntheticComputerHistory\n")
    for args in [("--app", "demo.A"), ("--from", "2026-01-02T10:00:00Z"), ("--app",),
                 ("--app", "demo.A", "--from", "2026-01-02T10:00:00Z"), ("--scope", "today")]:
        run(root, "clear", "--yes", "--scope", "all", *args, success=False)
        assert memory.exists()
    assert recall(root) == 1
    assert "SyntheticComputerHistory" in run(root, "search", "--query", "Computer")
    with sqlite3.connect(root / "search-index.sqlite") as db:
        stamp = db.execute("SELECT stamp FROM indexed_files").fetchone()[0]
        assert int(stamp.split(":")[1]) == memory.stat().st_mtime_ns
    db.close()
    assert recall(root) == 1
    deletion = write(root, "timeline-deletions.json", {"ids": ["memory:" + memory.name]})
    assert "SyntheticComputerHistory" not in run(root, "search", "--query", "Computer")
    assert recall(root) == 0
    run(root, "clear", "--scope", "all", "--yes")
    assert not deletion.exists() and not memory.exists()

with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    start = (datetime.now(timezone.utc) - timedelta(days=4)).replace(microsecond=0)
    stamp = start.strftime("%Y-%m-%dT%H-%M-%SZ")
    iso = start.strftime("%Y-%m-%dT%H:%M:%SZ")
    folder = root / "segments" / stamp
    event = dict(id=1, timestamp=iso, kind="window.changed", app=dict(name="Fixture", bundleIdentifier="demo.A"))
    events = write(root, folder / "events.jsonl", json.dumps(event) + "\n")
    write(root, folder / "metadata.json", dict(id=stamp, startedAt=iso, eventCount=1,
                                               suppressedEventCount=0, eventsPath=str(events)))
    write(root, "config.json", {"retention": {"memoriesMaxAgeDays": 1, "maxAgeDays": 30}})
    run(root, "memorize", "--no-model", "--limit", "6")
    memory = next((root / "memories").glob("*.md"))
    run(root, "prune")
    assert not memory.exists() and any(folder.glob("events.jsonl*"))
    run(root, "memorize", "--no-model", "--limit", "6", "--recent-first")
    assert not memory.exists()
    run(root, "memorize", "--no-model", "--limit", "6", "--overwrite")
    assert memory.exists()

print("PASS: scoped clear, deletion overlays, literal search, nanosecond stamps and retention-aware backfill")


class MockModel(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.calls.append(request["messages"])
        usage = dict(prompt_tokens=100, completion_tokens=30, total_tokens=130)
        if self.server.foreign:
            usage.update(cost=2, cost_currency="USD")
        reason = "length" if self.server.retry and len(self.server.calls) == 1 else "stop"
        text = "## 主要工作\n完成合成任务。\n## 进展与产出\n合成结果。"
        data = json.dumps(dict(choices=[dict(message=dict(content=text), finish_reason=reason)], usage=usage)).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


with http.server.HTTPServer(("127.0.0.1", 0), MockModel) as server:
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        for case in ("metadata", "invalid", "preview", "foreign", "retry"):
            server.calls = []
            server.retry = case == "retry"
            server.foreign = case == "foreign"
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                model = dict(baseURL=f"http://127.0.0.1:{server.server_port}/v1", model="mock", requiresAPIKey=False,
                             pricing=dict(currency="CNY", inputPerMillion=20000, cachedInputPerMillion=0, outputPerMillion=0))
                if server.foreign:
                    model["dailyBudget"] = 1
                write(root, "model.json", model)
                write(root, "memories/2020-01-01T10-00-00Z-abcd-10min-memory-summary.md",
                      "---\ntitle: Test\ngeneration: model\napplications: []\n---\n"
                      "## Memory summary\n### 本次活动\nSyntheticBody\n")
                if case == "preview":
                    run(root, "memory-consolidate", "--dry-run")
                    assert not server.calls and not list(root.glob("*memor*.json"))
                    continue
                if case == "metadata":
                    write(root, "summary.json", dict(outboundPrivacyLevel="metadata_only"))
                if case == "invalid":
                    write(root, "config.json", dict(redaction=dict(customRules=["SyntheticBody", "["])))
                args = ["report", "--day", "2020-01-01", "--overwrite"]
                run(root, *args, success=case != "invalid")
                if case in ("metadata", "invalid"):
                    assert not server.calls
                elif server.foreign:
                    run(root, *args, success=False)
                    assert len(server.calls) == 1
                else:
                    stats = json.loads((root / "reports/daily/2020-01-01.json").read_text())["generationStats"]
                    assert len(server.calls) == stats["requestCount"] == 2
                    assert stats["totalTokens"] == 260 and stats["estimatedCost"] == 4 and stats["currency"] == "CNY"
    finally:
        server.shutdown()
        thread.join()

print("PASS: metadata-only and invalid rules, read-only preview, foreign charges and retry totals")
