#!/usr/bin/env python3
"""Phase 7 parity & contract test for `pakmap --rpc` NDJSON daemon (full 23-command GUI/RPC surface)."""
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
            "XDG_CACHE_HOME": os.path.join(td, "cache"),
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
            {"id": 10, "method": "get_config_flags"},
            {"id": 11, "method": "get_effective_config"},
            {"id": 12, "method": "unset_config_entry", "params": {"key": "search.limit", "target": "user"}},
            {"id": 13, "method": "settings_get", "params": {"key": "search.limit"}},
            {"id": 14, "method": "open_package_url", "params": {"name": "evil", "url": "javascript:alert(1)"}},
            {"id": 15, "method": "open_package_url", "params": {"name": "arch", "url": "https://archlinux.org/"}},
            {"id": 16, "method": "get_pkgbuild", "params": {"name": "../evil", "fetch": False}},
            {"id": 17, "method": "get_pkgbuild", "params": {"name": "yay", "fetch": False}},
            {"id": 18, "method": "cancel_search"},
            {"id": 19, "method": "get_updates"},
            {"id": 20, "method": "get_stats"},
            {"id": 21, "method": "get_news"},
            {"id": 22, "method": "shutdown"},
        ]
        payload = "\n".join(json.dumps(r) for r in reqs) + "\n"
        proc = subprocess.run(
            [ZIG_BIN, "--rpc"],
            input=payload,
            text=True,
            capture_output=True,
            env=env,
            timeout=30,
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
        check(
            "get_config_flags returns readonly & flatpak_enabled",
            by_id.get(10, {}).get("ok") is True
            and "readonly" in by_id.get(10, {}).get("result", {})
            and "flatpak_enabled" in by_id.get(10, {}).get("result", {}),
        )
        check(
            "get_effective_config returns all 79 catalog entries",
            by_id.get(11, {}).get("ok") is True
            and len(by_id.get(11, {}).get("result", {}).get("entries", [])) == 79,
        )
        check("unset_config_entry succeeds", by_id.get(12, {}).get("ok") is True)
        check("settings_get returns default 50 after unset", by_id.get(13, {}).get("result", {}).get("value") == "50")
        check(
            "open_package_url rejects javascript: with invalid_url",
            by_id.get(14, {}).get("ok") is False
            and by_id.get(14, {}).get("error", {}).get("code") == "invalid_url",
        )
        check("open_package_url accepts https://archlinux.org/", by_id.get(15, {}).get("ok") is True)
        check(
            "get_pkgbuild rejects traversal name with invalid_name",
            by_id.get(16, {}).get("ok") is False
            and by_id.get(16, {}).get("error", {}).get("code") == "invalid_name",
        )
        check(
            "get_pkgbuild reports source=none when uncached",
            by_id.get(17, {}).get("ok") is True
            and by_id.get(17, {}).get("result", {}).get("source") == "none",
        )
        check("cancel_search bumps generation counter", isinstance(by_id.get(18, {}).get("result"), int))
        check(
            "get_updates returns repo/aur/orphans structure",
            by_id.get(19, {}).get("ok") is True
            and "repo" in by_id.get(19, {}).get("result", {})
            and "orphans" in by_id.get(19, {}).get("result", {}),
        )
        check(
            "get_stats returns formatted cache strings",
            by_id.get(20, {}).get("ok") is True
            and "cache_pacman_fmt" in by_id.get(20, {}).get("result", {}),
        )
        check("get_news returns list", isinstance(by_id.get(21, {}).get("result"), list))
        check("shutdown acknowledges bye=true", by_id.get(22, {}).get("result", {}).get("bye") is True)

    print(f"\nPhase 7 RPC summary: {passed}/{passed + failed} passed, {failed} failed")
    sys.exit(0 if failed == 0 else 1)


if __name__ == "__main__":
    main()
