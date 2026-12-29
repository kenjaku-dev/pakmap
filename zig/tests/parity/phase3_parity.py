#!/usr/bin/env python3
"""Phase 3 CLI contract, generator, BrokenPipe, exit-code, and clean-JSON parity suite."""

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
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
    merged.pop("PAKMAP_NOCONFIRM", None)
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


def make_exe(path: Path, body: str) -> None:
    path.write_text(body)
    path.chmod(0o755)


def main() -> int:
    print(f"Phase 3 parity & contract suite\n  Rust: {RUST_BIN}\n  Zig:  {ZIG_BIN}\n")

    # 1. Generators (bash, zsh, fish, powershell, elvish, man, invalid shell)
    for sh, needle in [
        ("bash", "_pakmap"),
        ("zsh", "#compdef pakmap"),
        ("fish", "complete -c pakmap"),
        ("powershell", "Register-ArgumentCompleter"),
        ("elvish", "arg-completer[pakmap]"),
    ]:
        r = run(ZIG_BIN, ["--generate-completions", sh])
        check(f"completions {sh} exits 0 & contains marker", r.returncode == 0 and needle in r.stdout, r.stderr)
        if sh == "bash":
            check("completions bash contains --no-tui & --sort", "--no-tui" in r.stdout and "--sort" in r.stdout)

    r_bad_sh = run(ZIG_BIN, ["--generate-completions", "tcsh"])
    check("completions unknown shell exits 2 with 'invalid value'", r_bad_sh.returncode == 2 and "invalid value" in r_bad_sh.stderr, f"rc={r_bad_sh.returncode} err={r_bad_sh.stderr!r}")

    r_man = run(ZIG_BIN, ["--generate-man"])
    check(
        "man page renders .TH pakmap 1, \\-\\-tui, \\-\\-sort",
        r_man.returncode == 0 and ".TH pakmap 1" in r_man.stdout and r"\-\-tui" in r_man.stdout and r"\-\-sort" in r_man.stdout,
        r_man.stderr,
    )

    # 2. BrokenPipe handling (closing pipe early must exit 0!)
    p_pipe = subprocess.run(
        f"'{ZIG_BIN}' --generate-man | head -n 5 >/dev/null; echo ${{PIPESTATUS[0]}}",
        shell=True,
        executable="/bin/bash",
        capture_output=True,
        text=True,
    )
    check("BrokenPipe on --generate-man | head -n 5 exits 0", p_pipe.stdout.strip() == "0", f"got={p_pipe.stdout.strip()!r}")

    # 3. --info contracts (mirrors tests/info.rs)
    r_info_ok = run(ZIG_BIN, ["--info", "pacman", "--no-tui"])
    check("--info pacman exits 0 with pacman output", r_info_ok.returncode == 0 and "pacman" in r_info_ok.stdout)

    r_info_miss = run(ZIG_BIN, ["--info", "zzz-no-such-package-zzz", "--no-tui"], env={"PAKMAP_SKIP_LIVE": "1"})
    check("--info unknown exits 1 with 'no package named'", r_info_miss.returncode == 1 and "no package named" in r_info_miss.stderr)

    r_info_json_miss = run(ZIG_BIN, ["--info", "zzz-no-such-package-zzz", "--json"], env={"PAKMAP_SKIP_LIVE": "1"})
    check("--info unknown --json exits 1 & keeps stdout empty", r_info_json_miss.returncode == 1 and r_info_json_miss.stdout == "")

    r_info_noval = run(ZIG_BIN, ["--info"])
    check("--info missing value exits 2 with 'required'", r_info_noval.returncode == 2 and "required" in r_info_noval.stderr)

    # 4. --config strict errors (missing + invalid TOML, human & --json)
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        missing = tmp / "does-not-exist.toml"
        r_cm = run(ZIG_BIN, ["--config", str(missing), "--orphans"])
        check("--config missing exits 2 with 'cannot read'", r_cm.returncode == 2 and "cannot read" in r_cm.stderr, r_cm.stderr)

        r_cmj = run(ZIG_BIN, ["--config", str(missing), "--orphans", "--json"])
        try:
            doc = json.loads(r_cmj.stderr)
        except Exception:
            doc = {}
        check("--config missing --json exits 2, empty stdout, JSON error stderr", r_cmj.returncode == 2 and r_cmj.stdout == "" and "cannot read" in doc.get("error", ""))

        broken = tmp / "broken.toml"
        broken.write_text("[[[ not valid toml\n")
        r_cb = run(ZIG_BIN, ["--config", str(broken), "--orphans"])
        check("--config invalid TOML exits 2 with 'invalid TOML'", r_cb.returncode == 2 and "invalid TOML" in r_cb.stderr, r_cb.stderr)

        # 5. --clean --json --dry-run golden report parity against Rust AND exact golden JSON
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        make_exe(
            bin_dir / "paccache",
            "#!/bin/sh\n"
            "echo '==> Candidate packages:'\n"
            "echo /cache/a-1.pkg.tar.zst\n"
            "echo /cache/b-2.pkg.tar.zst\n"
            "echo '==> finished dry run: 2 candidates (disk space saved: 300.50 KiB)'\n",
        )
        cache_root = tmp / "cache"
        old_clone = cache_root / "pakmap" / "old-clone"
        fresh_clone = cache_root / "pakmap" / "fresh-clone"
        old_clone.mkdir(parents=True)
        fresh_clone.mkdir(parents=True)
        (old_clone / "payload.bin").write_bytes(b"payload")
        (fresh_clone / "payload.bin").write_bytes(b"payload")
        (cache_root / "pakmap" / "arch-news.json").write_text("{}")
        past = time.time() - 90 * 86400
        os.utime(old_clone, (past, past))

        cfg_clean = tmp / "clean.toml"
        cfg_clean.write_text("[behavior]\nclean_keep = 3\nclean_clones_days = 30\nflatpak_enabled = false\n")
        env_clean = {
            "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}",
            "XDG_CACHE_HOME": str(cache_root),
        }
        rz_clean = run(ZIG_BIN, ["--clean", "--json", "--dry-run", "--config", str(cfg_clean)], env=env_clean)
        rr_clean = run(RUST_BIN, ["--clean", "--json", "--dry-run", "--config", str(cfg_clean)], env=env_clean)
        expected_clean = {
            "dry_run": True,
            "preview": {
                "files": 2,
                "bytes": 307712,
                "keep": 3,
                "clones": {"dirs": 1, "bytes": 7, "days": 30},
            },
            "actions": [
                {"op": "paccache", "ok": True, "files": 2, "bytes": 307712, "dirs": None, "error": None},
                {"op": "clone_prune", "ok": True, "files": None, "bytes": 7, "dirs": 1, "error": None},
            ],
        }
        z_doc = json.loads(rz_clean.stdout) if rz_clean.returncode == 0 else None
        r_doc = json.loads(rr_clean.stdout) if rr_clean.returncode == 0 else None
        check("--clean --json --dry-run matches exact golden JSON", z_doc == expected_clean, f"got={z_doc}")
        check("--clean --json --dry-run 100% parity with Rust", z_doc == r_doc, f"zig={z_doc} rust={r_doc}")

        # 6. --clean --json readonly & no-TTY refusal envelopes
        cfg_ro = tmp / "ro.toml"
        cfg_ro.write_text("[behavior]\nreadonly = true\n")
        r_ro_clean = run(ZIG_BIN, ["--clean", "--json", "--config", str(cfg_ro)])
        ro_doc = json.loads(r_ro_clean.stderr) if r_ro_clean.stderr.strip() else {}
        check(
            "--clean --json readonly exits 2 with exact JSON envelope",
            r_ro_clean.returncode == 2
            and r_ro_clean.stdout == ""
            and ro_doc.get("error") == "refusing to clean: readonly mode is enabled (--readonly / [behavior] readonly)",
            f"rc={r_ro_clean.returncode} err={ro_doc}",
        )

        r_notty = run(ZIG_BIN, ["--clean", "--json", "--config", str(cfg_clean)], env=env_clean)
        notty_doc = json.loads(r_notty.stderr) if r_notty.stderr.strip() else {}
        check(
            "--clean --json no-TTY exits 2 with exact JSON envelope",
            r_notty.returncode == 2
            and r_notty.stdout == ""
            and notty_doc.get("error") == "refusing to clean without confirmation (no TTY); set PAKMAP_NOCONFIRM=1 for scripts",
            f"rc={r_notty.returncode} err={notty_doc}",
        )

        # 7. Readonly refusals on --upgrade, --refresh, --remove
        for flag_args in [["--upgrade", "--readonly"], ["--refresh", "--readonly"], ["--remove", "pacman", "--readonly"]]:
            r_ref = run(ZIG_BIN, flag_args)
            check(f"{' '.join(flag_args)} exits 2 (readonly)", r_ref.returncode == 2 and "readonly" in r_ref.stderr)

        # 8. --clean --dry-run human flatpak note when pacman cache has 0 files
        bin2 = tmp / "bin2"
        bin2.mkdir()
        make_exe(bin2 / "paccache", "#!/bin/sh\necho '==> no candidate packages found for pruning'\n")
        make_exe(bin2 / "flatpak", "#!/bin/sh\necho 'Flatpak 1.15.0'\n")
        cfg_fp = tmp / "fp.toml"
        cfg_fp.write_text("[behavior]\nflatpak_enabled = true\nclean_clones_days = 0\n")
        r_fp_dry = run(
            ZIG_BIN,
            ["--clean", "--dry-run", "--no-color", "--config", str(cfg_fp)],
            env={"PATH": f"{bin2}:{os.environ.get('PATH', '')}"},
        )
        check(
            "--clean --dry-run shows flatpak note when pacman cache is clean",
            r_fp_dry.returncode == 0 and "+ unused flatpak runtimes (no preview available)" in r_fp_dry.stderr,
            r_fp_dry.stderr,
        )

        # 9. --init-config hermetic creation & duplicate refusal
        xdg_cfg = tmp / "xdg_cfg"
        r_init = run(ZIG_BIN, ["--init-config"], env={"XDG_CONFIG_HOME": str(xdg_cfg)})
        created_cfg = xdg_cfg / "pakmap" / "config.toml"
        check("--init-config creates template in XDG_CONFIG_HOME", r_init.returncode == 0 and created_cfg.exists() and "# pakmap config" in created_cfg.read_text())
        r_init2 = run(ZIG_BIN, ["--init-config"], env={"XDG_CONFIG_HOME": str(xdg_cfg)})
        check("--init-config refuses overwrite if file exists (exit 1)", r_init2.returncode == 1)

    # 10. --installed-only without query, --sort name/version parity, --tui non-TTY, config path/docs
    rz_inst = run(ZIG_BIN, ["--installed-only", "--no-tui", "--limit", "5", "--sort", "name", "--json"])
    rr_inst = run(RUST_BIN, ["--installed-only", "--no-tui", "--limit", "5", "--sort", "name", "--json"])
    check(
        "--installed-only --sort name --json 100% parity with Rust",
        rz_inst.returncode == 0 and json.loads(rz_inst.stdout) == json.loads(rr_inst.stdout),
    )

    rz_ver = run(ZIG_BIN, ["--installed-only", "--no-tui", "--limit", "5", "--sort", "version", "--json"])
    rr_ver = run(RUST_BIN, ["--installed-only", "--no-tui", "--limit", "5", "--sort", "version", "--json"])
    check(
        "--installed-only --sort version --json 100% parity with Rust",
        rz_ver.returncode == 0 and json.loads(rz_ver.stdout) == json.loads(rr_ver.stdout),
    )

    r_tui = run(ZIG_BIN, ["--tui"])
    check("--tui without TTY exits 1 with TTY hint", r_tui.returncode == 1 and "requires a terminal" in r_tui.stderr)

    r_cp = run(ZIG_BIN, ["config", "path", "--config", "/tmp/pakmap-test.toml"])
    check("pakmap config path echoes --config override", r_cp.returncode == 0 and "/tmp/pakmap-test.toml" in r_cp.stdout)

    r_cd = run(ZIG_BIN, ["config", "docs"])
    check("pakmap config docs prints example template", r_cd.returncode == 0 and r_cd.stdout.startswith("# pakmap config"))

    print(f"\nSummary: {passed}/{passed + failed} passed, {failed} failed")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
