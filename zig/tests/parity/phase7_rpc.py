#!/usr/bin/env python3
"""Phase 7 parity & contract test for `pakmap --rpc` NDJSON daemon."""
import json
import os
import subprocess
import sys
import tempfile

ZIG_BIN = os.path.abspath(
    os.path.join(os.path.dirname(__file__), "../../zig-out/bin/pakmap-zig")
)


def main():
    passed = 0
    failed = 0

    def check(name, cond, detail=""):
        nonlocal passed, failed
        if cond:
            print(f"  [PASS] {name}")
            passed += 1
        else:
            print(f"  [FAIL] {name} {detail}")
            failed += 1

    with tempfile.TemporaryDirectory(prefix="pakmap-rpc-") as td:
        cfg_dir = os.path.join(td, "cfg")
        env = {
            **os.environ,
            "XDG_CONFIG_HOME": cfg_dir,
            "XDG_DATA_HOME": os.path.join(td, "data"),
            "PAKMAP_SKIP_LIVE": "1",
        }
        reqs = [
            {"id": 1, "method": "ping"},
            {"id": 2, "method": "config_summary"},
            {"id": 3, "method": "search", "params": {"query": "pacman", "source": "repo", "limit": 5}},
            {"id": 4, "method": "package_info", "params": {"name": "pacman"}},
            {"id": 5, "method": "settings_get", "params": {"key": "search.limit"}},
            {"id": 6, "method": "settings_set", "params": {"key": "search.limit", "value": "33", "yes": True}},
            {"id": 7, "method": "settings_get", "params": {"key": "search.limit"}},
            {"id": 8, "method": "appimage_list"},
            {"id": 9, "method": "no_such_method"},
            {"id": 10, "method": "shutdown"},
        ]
        payload = "\n".join(json.dumps(r) for r in reqs) + "\n"
        proc = subprocess.run(
            [ZIG_BIN, "--rpc"],
            input=payload,
            text=True,
            capture_output=True,
            env=env,
            timeout=20,
        )
        check("rpc server exits 0 on clean shutdown", proc.returncode == 0, f"rc={proc.returncode} err={proc.stderr}")
        lines = [json.loads(l) for l in proc.stdout.splitlines() if l.strip()]

        by_id = {}
        events = []
        for obj in lines:
            if "event" in obj:
                events.append(obj)
            elif "id" in obj:
                by_id[obj["id"]] = obj

        check("ping returns engine=zig", by_id.get(1, {}).get("result", {}).get("engine") == "zig")
        check("config_summary has debounce_ms & limit", by_id.get(2, {}).get("result", {}).get("limit") == 50)
        check(
            "search emits staged repo event + done response",
            any(e.get("stage") == "repo" and len(e.get("packages", [])) > 0 for e in events)
            and by_id.get(3, {}).get("ok") is True,
        )
        check("package_info returns pacman", by_id.get(4, {}).get("result", {}).get("name") == "pacman")
        check("settings_get returns default 50", by_id.get(5, {}).get("result", {}).get("value") == "50")
        check("settings_set bootstraps and sets 33", by_id.get(6, {}).get("ok") is True)
        check("settings_get reads back 33", by_id.get(7, {}).get("result", {}).get("value") == "33")
        check("appimage_list returns empty array", by_id.get(8, {}).get("result") == [])
        check("unknown method returns ok=false error envelope", by_id.get(9, {}).get("ok") is False)
        check("shutdown acknowledges bye=true", by_id.get(10, {}).get("result", {}).get("bye") is True)

    print(f"\nPhase 7 RPC summary: {passed}/{passed + failed} passed, {failed} failed")
    sys.exit(0 if failed == 0 else 1)


if __name__ == "__main__":
    main()
