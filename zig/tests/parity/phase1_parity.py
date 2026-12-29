#!/usr/bin/env python3
"""Phase 1 JSON Parity Harness: compares pakmap-zig vs Rust pakmap (0.13.1)."""
import json
import os
import subprocess
import sys

RUST_BIN = os.environ.get("PAKMAP_RUST_BIN", os.path.expanduser("~/.local/bin/pakmap"))
ZIG_BIN = os.environ.get("PAKMAP_ZIG_BIN", "/home/achraf/projects/pakmap/zig/zig-out/bin/pakmap-zig")

CASES = [
    ("1. repo search: firefox", ["firefox", "--source", "repo", "--limit", "15", "--json"]),
    ("2. repo search: neovim", ["neovim", "--source", "repo", "--limit", "15", "--json"]),
    ("3. repo search: ripgrep", ["ripgrep", "--source", "repo", "--limit", "10", "--json"]),
    ("4. repo regex: ^pacman", ["^pacman", "--source", "repo", "--regex", "--limit", "10", "--json"]),
    ("5. repo installed-only: git", ["git", "--source", "repo", "--installed-only", "--limit", "15", "--json"]),
    ("6. repo sort=name: python", ["python", "--source", "repo", "--sort", "name", "--limit", "10", "--json"]),
    ("7. repo sort=version: linux", ["linux", "--source", "repo", "--sort", "version", "--limit", "10", "--json"]),
    ("8. repo bottom-up: zsh", ["zsh", "--source", "repo", "--sort", "name", "--bottom-up", "--limit", "10", "--json"]),
    ("9. aur search: yay (by=name)", ["yay", "--source", "aur", "--by", "name", "--limit", "10", "--json"]),
    ("10. aur sort=votes: paru", ["paru", "--source", "aur", "--sort", "votes", "--limit", "10", "--json"]),
    ("11. --info pacman", ["--info", "pacman", "--json"]),
    ("12. --info firefox", ["--info", "firefox", "--json"]),
    ("13. --orphans", ["--orphans", "--json"]),
    ("14. --stats (local fields + aur)", ["--stats", "--json"]),
    ("15. --updates (repo + aur)", ["--updates", "--json"]),
]


def run_json(binary, args):
    p = subprocess.run([binary, *args], capture_output=True, text=True, timeout=30)
    if p.returncode != 0:
        raise RuntimeError(f"{binary} {' '.join(args)} failed rc={p.returncode}: {p.stderr.strip()}")
    return json.loads(p.stdout)


def strip_flatpak_updates(data):
    if isinstance(data, list):
        return [x for x in data if x.get("repo") != "flatpak"]
    return data


def main():
    failures = 0
    for label, args in CASES:
        try:
            rust_data = run_json(RUST_BIN, args)
            zig_data = run_json(ZIG_BIN, args)
        except Exception as e:
            print(f"[FAIL] {label}: {e}")
            failures += 1
            continue

        if "--stats" in args:
            # Flatpak joins in Phase 4; compare all Phase 1 fields strictly.
            keys = [
                "explicit", "dependencies", "orphans",
                "updates_repo", "updates_aur",
                "cache_pacman_bytes", "cache_pakmap_bytes",
            ]
            diffs = [k for k in keys if rust_data.get(k) != zig_data.get(k)]
            key_set_match = set(rust_data.keys()) == set(zig_data.keys())
            if diffs or not key_set_match:
                print(f"[FAIL] {label}: key_match={key_set_match} diffs={diffs}")
                print("  RUST:", rust_data)
                print("  ZIG: ", zig_data)
                failures += 1
            else:
                print(f"[PASS] {label} (all {len(keys)} Phase-1 fields + 9 schema keys match)")
            continue

        if "--updates" in args:
            rust_data = strip_flatpak_updates(rust_data)
            zig_data = strip_flatpak_updates(zig_data)

        if rust_data == zig_data:
            n = len(zig_data) if isinstance(zig_data, list) else 1
            print(f"[PASS] {label} (exact 100% JSON match, {n} item(s))")
        else:
            # Print detailed diff
            print(f"[DIFF] {label}:")
            if isinstance(rust_data, list) and isinstance(zig_data, list):
                print(f"  len: rust={len(rust_data)} zig={len(zig_data)}")
                r_names = [(x.get("repo"), x.get("name"), x.get("version")) for x in rust_data[:10]]
                z_names = [(x.get("repo"), x.get("name"), x.get("version")) for x in zig_data[:10]]
                print(f"  rust[:10]={r_names}")
                print(f"  zig[:10] ={z_names}")
                for idx, (r, z) in enumerate(zip(rust_data, zig_data)):
                    if r != z:
                        diff_keys = [k for k in set(r) | set(z) if r.get(k) != z.get(k)]
                        print(f"  first mismatch at [{idx}]: keys={diff_keys}")
                        for dk in diff_keys[:5]:
                            print(f"    {dk}: rust={r.get(dk)!r} vs zig={z.get(dk)!r}")
                        break
            else:
                diff_keys = [k for k in set(rust_data) | set(zig_data) if rust_data.get(k) != zig_data.get(k)]
                print(f"  diff keys: {diff_keys}")
                for dk in diff_keys[:5]:
                    print(f"    {dk}: rust={rust_data.get(dk)!r} vs zig={zig_data.get(dk)!r}")
            failures += 1

    print(f"\nSummary: {len(CASES) - failures}/{len(CASES)} exact parity passed.")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
