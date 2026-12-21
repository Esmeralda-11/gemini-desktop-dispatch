#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

CHECK_SLIMMING=0
for arg in "$@"; do
    case "$arg" in
        --check-slimming)
            CHECK_SLIMMING=1
            ;;
        *)
            echo "Unknown argument: $arg" >&2
            echo "Usage: bash scripts/verify-redlines.sh [--check-slimming]" >&2
            exit 2
            ;;
    esac
done

python3 - "$CHECK_SLIMMING" << 'PY'
import glob
import os
import re
import subprocess
import sys

check_slimming = sys.argv[1] == "1"
baseline_tag = "v5.8.1"
baseline_lines = 34679
slimming_cap = 33500


def strip_swift(src: str) -> str:
    out = list(src)
    n = len(src)

    def scan_code(i: int, stop_at_rparen: bool = False) -> int:
        paren_depth = 0
        while i < n:
            if stop_at_rparen and src[i] == "(":
                paren_depth += 1
                i += 1
            elif stop_at_rparen and src[i] == ")":
                if paren_depth == 0:
                    return i
                paren_depth -= 1
                i += 1
            elif src[i : i + 2] == "//":
                j = src.find("\n", i)
                if j == -1:
                    j = n
                for k in range(i, j):
                    out[k] = " "
                i = j
            elif src[i : i + 2] == "/*":
                depth = 1
                out[i] = " "
                out[i + 1] = " "
                i += 2
                while i < n and depth > 0:
                    if src[i : i + 2] == "/*":
                        depth += 1
                        out[i] = " "
                        out[i + 1] = " "
                        i += 2
                    elif src[i : i + 2] == "*/":
                        depth -= 1
                        out[i] = " "
                        out[i + 1] = " "
                        i += 2
                    else:
                        if out[i] != "\n":
                            out[i] = " "
                        i += 1
            elif src[i] == "#" and i + 1 < n and src[i + 1] in ('"', "#"):
                hashes = 0
                while i + hashes < n and src[i + hashes] == "#":
                    hashes += 1
                if src[i + hashes : i + hashes + 3] == '"""':
                    i = scan_string(i, hashes, True)
                elif i + hashes < n and src[i + hashes] == '"':
                    i = scan_string(i, hashes, False)
                else:
                    i += 1
            elif src[i : i + 3] == '"""':
                i = scan_string(i, 0, True)
            elif src[i] == '"':
                i = scan_string(i, 0, False)
            else:
                i += 1
        return i

    def scan_string(i: int, hashes: int, multiline: bool) -> int:
        qlen = 3 if multiline else 1
        end_tok = ('"""' if multiline else '"') + ("#" * hashes)
        interp_tok = "\\" + ("#" * hashes) + "("
        esc_tok = "\\" + ("#" * hashes)
        for k in range(i, i + hashes + qlen):
            out[k] = " "
        i += hashes + qlen
        while i < n:
            if src.startswith(interp_tok, i):
                for k in range(i, i + len(interp_tok)):
                    out[k] = " "
                i = scan_code(i + len(interp_tok), stop_at_rparen=True)
                if i < n and src[i] == ")":
                    out[i] = " "
                    i += 1
            elif src.startswith(esc_tok, i):
                step = len(esc_tok) + 1
                for k in range(i, min(n, i + step)):
                    if out[k] != "\n":
                        out[k] = " "
                i += step
            elif src.startswith(end_tok, i):
                for k in range(i, i + len(end_tok)):
                    out[k] = " "
                i += len(end_tok)
                return i
            elif not multiline and src[i] == "\n":
                return i
            else:
                if out[i] != "\n":
                    out[i] = " "
                i += 1
        return i

    scan_code(0, False)
    return "".join(out)


errors = []
swift_files = sorted(glob.glob("Sources/**/*.swift", recursive=True))

for path in swift_files:
    with open(path, "r", encoding="utf-8") as f:
        raw = f.read()
    clean = strip_swift(raw)
    raw_lines = raw.splitlines()
    clean_lines = clean.splitlines()

    for idx, line in enumerate(clean_lines, 1):
        raw_text = raw_lines[idx - 1].strip()
        # 1. Zero .lazy in Sources/
        if re.search(r"\.lazy\b", line):
            errors.append(f"[LAZY] {path}:{idx}: {raw_text}")

        # 2. Zero try!, zero as!, zero bare force-unwrap !
        if re.search(r"\btry\s*!(?!=)", line):
            errors.append(f"[TRY!] {path}:{idx}: {raw_text}")
        if re.search(r"\bas\s*!(?!=)", line):
            errors.append(f"[AS!] {path}:{idx}: {raw_text}")
        for m in re.finditer(r"([A-Za-z0-9_)\]>}])!(?!=)", line):
            pw = re.search(r"[A-Za-z0-9_]+$", line[: m.start() + 1])
            word = pw.group(0) if pw else ""
            if word not in ("try", "as"):
                errors.append(f"[FORCE_UNWRAP] {path}:{idx}: {raw_text}")

        # 3. Zero semicolon multi-statement compression in Swift files
        if ";" in line:
            errors.append(f"[SEMICOLON] {path}:{idx}: {raw_text}")

        # 5. Zero NSPasteboard.general outside ClipboardGuard.swift
        if os.path.normpath(path) != os.path.normpath("Sources/GeminiAX/ClipboardGuard.swift"):
            if re.search(r"\bNSPasteboard\.general\b", line):
                errors.append(f"[PASTEBOARD_GENERAL] {path}:{idx}: {raw_text}")

        # 6. Zero bare prefix(40_000) / prefix(40000) truncation without banner helper
        if re.search(r"\.prefix\(\s*40_?000\s*\)", line):
            errors.append(f"[BARE_40K_PREFIX] {path}:{idx}: {raw_text}")

# Also scan non-Swift files under Sources/ for NSPasteboard.general
for root, _, files in os.walk("Sources"):
    for name in files:
        if name.endswith(".swift"):
            continue
        full = os.path.join(root, name)
        with open(full, "r", encoding="utf-8", errors="ignore") as f:
            for idx, rline in enumerate(f, 1):
                if "NSPasteboard.general" in rline:
                    errors.append(f"[PASTEBOARD_GENERAL] {full}:{idx}: {rline.strip()}")

# 4. Zero > 120-column lines in added/modified lines relative to v5.8.1
has_tag = (
    subprocess.run(
        ["git", "rev-parse", "--verify", "--quiet", baseline_tag],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    ).returncode
    == 0
)
diff_base = baseline_tag if has_tag else "HEAD"
diff_proc = subprocess.run(
    ["git", "diff", "-U0", diff_base, "--", "Sources", "Tests", "scripts"],
    capture_output=True,
    text=True,
    check=False,
)
cur_file = None
cur_line = 0
hunk_re = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@")
for dline in diff_proc.stdout.splitlines():
    if dline.startswith("+++ b/"):
        cur_file = dline[6:]
    elif dline.startswith("+++ /dev/null"):
        cur_file = None
    elif dline.startswith("@@ "):
        m = hunk_re.match(dline)
        if m:
            cur_line = int(m.group(1))
    elif dline.startswith("+") and not dline.startswith("+++"):
        content = dline[1:]
        if cur_file and len(content) > 120:
            errors.append(
                f"[LINE_TOO_LONG:{len(content)}>120] {cur_file}:{cur_line}: {content[:80]}..."
            )
        cur_line += 1
    elif not dline.startswith("-"):
        cur_line += 1

untracked_proc = subprocess.run(
    ["git", "ls-files", "--others", "--exclude-standard", "--", "Sources", "Tests", "scripts"],
    capture_output=True,
    text=True,
    check=False,
)
for ufile in untracked_proc.stdout.splitlines():
    ufile = ufile.strip()
    if not ufile or not os.path.isfile(ufile):
        continue
    with open(ufile, "r", encoding="utf-8", errors="ignore") as f:
        for idx, uline in enumerate(f, 1):
            uline = uline.rstrip("\r\n")
            if len(uline) > 120:
                errors.append(
                    f"[LINE_TOO_LONG:{len(uline)}>120] {ufile}:{idx}: {uline[:80]}..."
                )

# 7. Sources/ total line count vs v5.8.1 (34,679 lines) + optional --check-slimming
total_lines = 0
for root, _, files in os.walk("Sources"):
    for name in sorted(files):
        full = os.path.join(root, name)
        if os.path.isfile(full):
            with open(full, "rb") as f:
                total_lines += f.read().count(b"\n")

delta = total_lines - baseline_lines
sign = "+" if delta >= 0 else ""
print(
    f"Sources/ total lines: {total_lines} (v5.8.1 baseline: {baseline_lines}, net delta: {sign}{delta})"
)

if check_slimming and total_lines > slimming_cap:
    errors.append(
        f"[SLIMMING_CAP] Sources/ total lines {total_lines} exceeds cap {slimming_cap}"
    )

if errors:
    print(f"verify-redlines FAILED with {len(errors)} violation(s):", file=sys.stderr)
    for err in errors:
        print(f"  {err}", file=sys.stderr)
    sys.exit(1)

print("verify-redlines PASSED (0 redline violations).")
PY
