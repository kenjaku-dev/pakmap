#!/usr/bin/env python3
"""Phase 5 parity & contract suite: mirrors tests/config_cli.rs 1:1 against Rust pakmap 0.13.1
and verifies byte-for-byte parity of `pakmap config docs` and `pakmap config list --json`."""

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

RUST_BIN = shutil.which("pakmap") or "/home/achraf/.local/bin/pakmap"
ZIG_BIN = str(Path(__file__).resolve().parents[2] / "zig-out" / "bin" / "pakmap-zig")

passed = 0
failed = 0


def check(name: str, cond: bool, detail: str = "") -> None:
    global passed, failed
    if cond:
        passed += 1
        print(f"  [PASS] {name}")
    else:
        failed += 1
        print(f"  [FAIL] {name}" + (f": {detail}" if detail else ""))


def run(bin_path: str, args: list[str], env: dict[str, str] | None = None) -> subprocess.CompletedProcess:
    merged = os.environ.copy()
    if env:
        merged.update(env)
    return subprocess.run(
        [bin_path, *args],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        env=merged,
        timeout=30,
    )


def main() -> int:
    print(f"Phase 5 settings parity & contract suite\n  Rust: {RUST_BIN}\n  Zig:  {ZIG_BIN}\n")

    # 1. `config docs` byte-for-byte identical to Rust
    rz_docs = run(ZIG_BIN, ["config", "docs"])
    rr_docs = run(RUST_BIN, ["config", "docs"])
    check(
        "config docs byte-for-byte identical to Rust",
        rz_docs.returncode == 0 and rr_docs.returncode == 0 and rz_docs.stdout == rr_docs.stdout,
        f"len zig={len(rz_docs.stdout)} rust={len(rr_docs.stdout)}",
    )

    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        empty_cfg = tmp / "empty.toml"
        empty_cfg.write_text("")

        # 2. `config list --json` 100% JSON parity with Rust (all 79 keys + 5 env rows)
        rz_ls = run(ZIG_BIN, ["config", "list", "--json", "--config", str(empty_cfg)])
        rr_ls = run(RUST_BIN, ["config", "list", "--json", "--config", str(empty_cfg)])
        z_items = json.loads(rz_ls.stdout) if rz_ls.returncode == 0 else []
        r_items = json.loads(rr_ls.stdout) if rr_ls.returncode == 0 else []
        check(
            "config list --json 100% parity with Rust (84 rows)",
            len(z_items) == 84 and z_items == r_items,
            f"zig_len={len(z_items)} rust_len={len(r_items)}",
        )

        # 3. `config list --section gui` and human table
        rz_gui = run(ZIG_BIN, ["config", "list", "--section", "gui"])
        check(
            "config list --section gui isolates gui.theme",
            rz_gui.returncode == 0 and "KEY" in rz_gui.stdout and "gui.theme" in rz_gui.stdout and "search.limit" not in rz_gui.stdout,
        )

        # 4. `config get` effective value, typo suggestion (exit 2), deprecated alias
        p = tmp / "c.toml"
        p.write_text("[search]\nlimit = 21\n")
        r_get = run(ZIG_BIN, ["config", "get", "search.limit", "--config", str(p)])
        check("config get search.limit returns 21", r_get.returncode == 0 and r_get.stdout == "21\n")

        r_typo = run(ZIG_BIN, ["config", "get", "search.limt"])
        check("config get typo exits 2 with 'did you mean'", r_typo.returncode == 2 and "did you mean 'search.limit'" in r_typo.stderr)

        r_alias = run(ZIG_BIN, ["config", "get", "behavior.bottom_up", "--config", str(p)])
        check("config get deprecated alias resolves with note", r_alias.returncode == 0 and "deprecated alias" in r_alias.stderr)

        # 5. `config set` comment-preserving roundtrip & refusal codes
        p2 = tmp / "c2.toml"
        p2.write_text("# my comment\n[search]\nlimit = 5 # tail\n")
        r_set = run(ZIG_BIN, ["config", "set", "search.limit", "34", "--config", str(p2)])
        text2 = p2.read_text()
        check("config set preserves comment and tail", r_set.returncode == 0 and "limit = 34 # tail" in text2 and "# my comment" in text2)

        r_bad = run(ZIG_BIN, ["config", "set", "tui.debounce_ms", "0", "--config", str(p2)])
        check("config set clamp refusal exits 2 with 50..=5000", r_bad.returncode == 2 and "50..=5000" in r_bad.stderr)

        r_unk = run(ZIG_BIN, ["config", "set", "search.likmit", "3", "--config", str(p2)])
        check("config set unknown key exits 2", r_unk.returncode == 2)

        # 6. `config set --yes` bootstraps missing file with 0644 perms
        fresh = tmp / "fresh.toml"
        r_boot = run(ZIG_BIN, ["config", "set", "search.limit", "9", "--config", str(fresh), "--yes"])
        mode = stat.S_IMODE(fresh.stat().st_mode) if fresh.exists() else 0
        check(
            "config set --yes bootstraps full template with 0644",
            r_boot.returncode == 0 and "Created" in r_boot.stderr and fresh.read_text().startswith("# pakmap config") and "limit = 9" in fresh.read_text() and mode == 0o644,
            f"rc={r_boot.returncode} mode={oct(mode)} err={r_boot.stderr}",
        )

        # 7. `config unset` tidies bare section and falls back to default 50
        p3 = tmp / "c3.toml"
        p3.write_text("[search]\nlimit = 21\n")
        r_un = run(ZIG_BIN, ["config", "unset", "search.limit", "--config", str(p3)])
        r_after = run(ZIG_BIN, ["config", "get", "search.limit", "--config", str(p3)])
        check(
            "config unset drops bare [search] and restores default 50",
            r_un.returncode == 0 and "[search]" not in p3.read_text() and r_after.stdout == "50\n",
        )

        # 8. `config validate` human, `--strict` (exit 1), and `--json` parity
        pv = tmp / "val.toml"
        pv.write_text("[search]\nlimit = 5\ntypo = 1\n[tui]\ndebounce_ms = 0\n[behavior]\nbottom_up = true\n")
        r_vh = run(ZIG_BIN, ["config", "validate", "--config", str(pv)])
        check(
            "config validate human reports typo, invalid-value, and alias",
            r_vh.returncode == 0 and "'search.typo'" in r_vh.stdout and "'tui.debounce_ms'" in r_vh.stdout and "deprecated alias" in r_vh.stdout and "findings" in r_vh.stdout,
            r_vh.stdout,
        )
        r_vs = run(ZIG_BIN, ["config", "validate", "--strict", "--config", str(pv)])
        check("config validate --strict exits 1 on findings", r_vs.returncode == 1)

        r_vj = run(ZIG_BIN, ["config", "validate", "--json", "--config", str(pv)])
        doc = json.loads(r_vj.stdout) if r_vj.returncode == 0 else {}
        kinds = [f["kind"] for f in doc.get("findings", [])]
        check(
            "config validate --json reports all 3 finding kinds",
            "unknown-key" in kinds and "invalid-value" in kinds and "alias" in kinds and doc.get("count") == len(kinds),
            f"doc={doc}",
        )

    print(f"\nSummary: {passed}/{passed + failed} passed, {failed} failed")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
