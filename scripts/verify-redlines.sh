#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

MODE="closing"
for arg in "$@"; do
    case "$arg" in
        --baseline-check|--no-check-slimming)
            MODE="baseline"
            ;;
        --check-slimming)
            MODE="closing"
            ;;
        *)
            echo "Unknown argument: $arg" >&2
            echo "Usage: bash scripts/verify-redlines.sh [--baseline-check|--check-slimming|--no-check-slimming]" >&2
            exit 2
            ;;
    esac
done

python3 - "$MODE" << 'PY'
import glob
import json
import os
import re
import subprocess
import sys

mode = sys.argv[1]
check_slimming = mode == "closing"

baseline_tag = "v5.8.2"
baseline_pure_swift_lines = 34_650
pure_swift_cap = 34_300

baseline_no_comments_chars = 1_147_168
no_comments_chars_cap = 1_137_000

baseline_strip_swift_chars = 1_050_173
strip_swift_chars_cap = 1_040_000

comment_lines_floor = 319

baseline_packing_count = 240
packing_count_cap = 180

over_1000_files_cap = 2
special_file_line_caps = {
    os.path.normpath("Sources/GDDCore/Security.swift"): 1_104,
    os.path.normpath("Sources/GeminiAX/GeminiDriver+SidebarCleanup.swift"): 1_070,
}
default_file_line_cap = 1_000
split_target_950_files = {
    os.path.normpath(p)
    for p in [
        "Sources/GDDCore/WorkspaceEngine.swift",
        "Sources/GDDCore/VerifyGate.swift",
        "Sources/GDDCore/MonotonicLeaseStore.swift",
        "Sources/GDDCore/WorkspaceHarvestAndContext.swift",
        "Sources/GDDCore/LedgerStore.swift",
        "Sources/GDDCore/LedgerModels.swift",
        "Sources/GDDCore/LedgerStore+Maintenance.swift",
        "Sources/GDDCore/ToolSurface.swift",
        "Sources/GDDCore/ToolSurfaceSchema.swift",
        "Sources/GDDCore/ToolExecutor+Inspect.swift",
        "Sources/GeminiAX/AXClient.swift",
        "Sources/GeminiAX/AXBoundedWorkPool.swift",
        "Sources/GeminiAX/TurnObserver.swift",
        "Sources/GeminiAX/AXClient+MenusAndKeys.swift",
        "Sources/GeminiAX/GeminiDriver.swift",
        "Sources/GeminiAX/GeminiLiveSmokeRunner.swift",
        "Sources/GeminiAX/GeminiDriver+ImagePool.swift",
    ]
}


def strip_swift_source(src: str, strip_strings: bool) -> str:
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
        if strip_strings:
            for k in range(i, i + hashes + qlen):
                out[k] = " "
        i += hashes + qlen
        while i < n:
            if src.startswith(interp_tok, i):
                if strip_strings:
                    for k in range(i, i + len(interp_tok)):
                        out[k] = " "
                i = scan_code(i + len(interp_tok), stop_at_rparen=True)
                if i < n and src[i] == ")":
                    if strip_strings:
                        out[i] = " "
                    i += 1
            elif src.startswith(esc_tok, i):
                step = len(esc_tok) + 1
                if strip_strings:
                    for k in range(i, min(n, i + step)):
                        if out[k] != "\n":
                            out[k] = " "
                i += step
            elif src.startswith(end_tok, i):
                if strip_strings:
                    for k in range(i, i + len(end_tok)):
                        out[k] = " "
                i += len(end_tok)
                return i
            elif not multiline and src[i] == "\n":
                return i
            else:
                if strip_strings and out[i] != "\n":
                    out[i] = " "
                i += 1
        return i

    scan_code(0, False)
    return "".join(out)


def strip_swift(src: str) -> str:
    return strip_swift_source(src, strip_strings=True)


def strip_comments_only(src: str) -> str:
    return strip_swift_source(src, strip_strings=False)


def count_comment_lines(raw_lines: list[str]) -> int:
    count = 0
    in_block = False
    for rline in raw_lines:
        ls = rline.lstrip()
        if in_block:
            if ls.startswith("*") or ls.startswith("//") or ls.startswith("/*"):
                count += 1
            if "*/" in ls:
                in_block = False
        else:
            if ls.startswith("//"):
                count += 1
            elif ls.startswith("/*"):
                count += 1
                if "*/" not in ls[2:]:
                    in_block = True
    return count


def collapse_balanced_segments(text: str) -> str:
    masked = text.replace("->", "__")
    prev = None
    while prev != masked:
        prev = masked
        masked = re.sub(r"\([^()\[\]]*\)", "()", masked)
        masked = re.sub(r"\[[^()\[\]]*\]", "[]", masked)
        masked = re.sub(r"(?<=[A-Za-z0-9_)\]])<[^<>()\[\];=]*>", "<>", masked)
    return masked


cond_header_re = re.compile(r"^\s*(?:}\s*else\s+if|else\s+if|if|guard|while|for|case)\b")
case_header_re = re.compile(r"^\s*case\b")
let_var_decl_re = re.compile(
    r"^\s*(?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|internal|private|fileprivate|open|static|class|final|"
    r"lazy|weak|unowned|nonisolated|override|convenience|mutating|nonmutating)\s+)*"
    r"(?:let|var)\s+(?!\()(.+)$"
)
leading_mod_re = re.compile(
    r"^(?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|internal|private|fileprivate|open|static|class|final|"
    r"lazy|weak|unowned|nonisolated)\s+)*"
    r"(?:(?:let|var)\s+)?"
)


def is_tuple_literal_packing_segment(seg: str) -> bool:
    cand = seg.strip()
    while cand.endswith("}"):
        brace_balance = 0
        for ch in cand:
            if ch == "{":
                brace_balance += 1
            elif ch == "}":
                brace_balance -= 1
        if brace_balance < 0:
            cand = cand[:-1].rstrip()
        else:
            break
    cand = leading_mod_re.sub("", cand).strip()
    if not cand.startswith("("):
        return False
    sm = cand.replace("->", "__")
    pd = 0
    bd = 0
    lhs_comma = False
    lhs_end = -1
    for i, ch in enumerate(sm):
        if ch == "(":
            pd += 1
        elif ch == ")":
            pd -= 1
            if pd == 0:
                lhs_end = i
                break
        elif ch in "[{":
            bd += 1
        elif ch in "]}":
            bd = max(0, bd - 1)
        elif ch == "," and pd == 1 and bd == 0:
            lhs_comma = True
    if lhs_end == -1 or not lhs_comma:
        return False

    after_lhs = sm[lhs_end + 1 :].strip()
    pd = 0
    bd = 0
    eq_pos = -1
    for i, ch in enumerate(after_lhs):
        if ch == "(":
            pd += 1
        elif ch == ")":
            pd = max(0, pd - 1)
        elif ch in "[{":
            bd += 1
        elif ch in "]}":
            bd = max(0, bd - 1)
        elif ch == "=" and pd == 0 and bd == 0:
            prev_c = after_lhs[i - 1] if i > 0 else ""
            next_c = after_lhs[i + 1] if i + 1 < len(after_lhs) else ""
            if prev_c not in ("=", "!", "<", ">", "+", "-", "*", "/", "%", "&", "|", "^", "?") and next_c != "=":
                eq_pos = i
                break
    if eq_pos == -1:
        return False

    between = after_lhs[:eq_pos].strip()
    if between and not between.startswith(":"):
        return False

    rhs = after_lhs[eq_pos + 1 :].strip()
    if not rhs.startswith("("):
        return False
    pd = 0
    bd = 0
    rhs_comma = False
    rhs_end = -1
    for i, ch in enumerate(rhs):
        if ch == "(":
            pd += 1
        elif ch == ")":
            pd -= 1
            if pd == 0:
                rhs_end = i
                break
        elif ch in "[{":
            bd += 1
        elif ch in "]}":
            bd = max(0, bd - 1)
        elif ch == "," and pd == 1 and bd == 0:
            rhs_comma = True
    return rhs_end == len(rhs) - 1 and rhs_comma


def detect_packing_in_file(clean_lines: list[str]) -> dict[int, str]:
    hits: dict[int, str] = {}
    in_cond = False
    is_case = False
    bracket_stack = 0
    in_multi_var_cont = False

    for idx, line in enumerate(clean_lines, 1):
        line_start_depth = bracket_stack
        was_cond = in_cond
        started_cond = False
        if not in_cond and line_start_depth == 0 and cond_header_re.match(line):
            in_cond = True
            is_case = bool(case_header_re.match(line))
            started_cond = True
            in_multi_var_cont = False

        cond_close_col = -1
        for col_i, ch in enumerate(line):
            if ch in "([":
                bracket_stack += 1
            elif ch in ")]":
                bracket_stack = max(0, bracket_stack - 1)
            elif in_cond and bracket_stack == 0:
                if (is_case and ch == ":") or (not is_case and ch == "{"):
                    in_cond = False
                    cond_close_col = col_i

        if was_cond or started_cond:
            if cond_close_col != -1:
                tail_seg = line[cond_close_col + 1 :].strip()
                if tail_seg and is_tuple_literal_packing_segment(tail_seg):
                    hits[idx] = "TUPLE_PACKING"
            continue

        if line_start_depth > 0:
            if not line.strip():
                in_multi_var_cont = False
            continue

        if not line.strip():
            in_multi_var_cont = False
            continue

        candidate_segments = [line]
        if "{" in line:
            candidate_segments.append(line.split("{", 1)[1])

        matched_line = False
        for seg_idx, seg in enumerate(candidate_segments):
            m_decl = let_var_decl_re.match(seg)
            if m_decl or (seg_idx == 0 and in_multi_var_cont):
                part = m_decl.group(1) if m_decl else seg
                collapsed = collapse_balanced_segments(part).split("{", 1)[0]
                depth = 0
                has_top_comma = False
                for ch in collapsed:
                    if ch in "([":
                        depth += 1
                    elif ch in ")]":
                        depth = max(0, depth - 1)
                    elif ch == "," and depth == 0:
                        has_top_comma = True
                ends_top_comma = depth == 0 and collapsed.rstrip().endswith(",")
                if has_top_comma or (seg_idx == 0 and in_multi_var_cont):
                    hits[idx] = "MULTI_VAR_PACKING"
                    matched_line = True
                if seg_idx == 0:
                    in_multi_var_cont = ends_top_comma
                if matched_line:
                    break

        if matched_line:
            continue

        for seg in candidate_segments:
            if is_tuple_literal_packing_segment(seg):
                hits[idx] = "TUPLE_PACKING"
                break

    return hits


pasteboard_re = re.compile(
    r"\bNSPasteboard\s*\.\s*general\b"
    r"|\bNSPasteboard\s*\(\s*name\s*:\s*\.general\b"
    r"|\bNSPasteboard\.Name\.general\b"
)
bare_40k_re = re.compile(
    r"\.prefix\s*\([^)]*40_?000\b"
    r"|\[\s*(?:0\s*)?\.\.[<=]\s*40_?000\b"
    r"|\bsubdata\s*\([^)]*40_?000\b"
)
gddcore_forbidden_import_re = re.compile(
    r"^\s*(?:@[A-Za-z_][A-Za-z0-9_()\s]*\s+)*import\s+"
    r"(?:(?:struct|class|enum|protocol|func|var|let|typealias)\s+)?"
    r"(GeminiAX|AppKit|CoreGraphics)\b"
)
nonisolated_unsafe_re = re.compile(r"\bnonisolated\s*\(\s*unsafe\s*\)")

errors: list[str] = []
swift_files = sorted(glob.glob("Sources/**/*.swift", recursive=True))
clipboard_guard_path = os.path.normpath("Sources/GeminiAX/ClipboardGuard.swift")
gddcore_prefix = os.path.normpath("Sources/GDDCore") + os.sep

total_no_comments_chars = 0
total_strip_swift_chars = 0
total_comment_lines = 0
total_packing_count = 0
packing_by_file: dict[str, dict[int, str]] = {}
swift_file_line_counts: dict[str, int] = {}

for path in swift_files:
    norm_path = os.path.normpath(path)
    with open(path, "rb") as fb:
        raw_bytes = fb.read()
    line_cnt = raw_bytes.count(b"\n")
    swift_file_line_counts[norm_path] = line_cnt

    raw = raw_bytes.decode("utf-8")
    no_comments = strip_comments_only(raw)
    clean = strip_swift(raw)

    total_no_comments_chars += sum(1 for c in no_comments if not c.isspace())
    total_strip_swift_chars += sum(1 for c in clean if not c.isspace())

    raw_lines = raw.splitlines()
    clean_lines = clean.splitlines()
    total_comment_lines += count_comment_lines(raw_lines)

    file_packing = detect_packing_in_file(clean_lines)
    packing_by_file[norm_path] = file_packing
    total_packing_count += len(file_packing)

    for idx, line in enumerate(clean_lines, 1):
        raw_text = raw_lines[idx - 1].strip()
        if re.search(r"\.lazy\b", line):
            errors.append(f"[LAZY] {path}:{idx}: {raw_text}")
        if re.search(r"\btry\s*!(?!=)", line):
            errors.append(f"[TRY!] {path}:{idx}: {raw_text}")
        if re.search(r"\bas\s*!(?!=)", line):
            errors.append(f"[AS!] {path}:{idx}: {raw_text}")
        for m in re.finditer(r"([A-Za-z0-9_)\]>}])!(?!=)", line):
            pw = re.search(r"[A-Za-z0-9_]+$", line[: m.start() + 1])
            word = pw.group(0) if pw else ""
            if word not in ("try", "as"):
                errors.append(f"[FORCE_UNWRAP] {path}:{idx}: {raw_text}")
        if ";" in line:
            errors.append(f"[SEMICOLON] {path}:{idx}: {raw_text}")
        if nonisolated_unsafe_re.search(line):
            errors.append(f"[SWIFT6_NONISOLATED_UNSAFE] {path}:{idx}: {raw_text}")
        if norm_path != clipboard_guard_path and pasteboard_re.search(line):
            errors.append(f"[PASTEBOARD_GENERAL] {path}:{idx}: {raw_text}")
        if bare_40k_re.search(line):
            errors.append(f"[BARE_40K_SLICE] {path}:{idx}: {raw_text}")
        if norm_path.startswith(gddcore_prefix) and gddcore_forbidden_import_re.search(line):
            errors.append(f"[GDDCORE_FORBIDDEN_IMPORT] {path}:{idx}: {raw_text}")

for root, _, files in os.walk("Sources"):
    for name in files:
        if name.endswith(".swift"):
            continue
        full = os.path.join(root, name)
        with open(full, "r", encoding="utf-8", errors="ignore") as f:
            for idx, rline in enumerate(f, 1):
                if pasteboard_re.search(rline):
                    errors.append(f"[PASTEBOARD_GENERAL] {full}:{idx}: {rline.strip()}")

# Diff checks relative to v5.8.2 (or HEAD fallback): <= 120 cols + 0 new packing
has_tag = (
    subprocess.run(
        ["git", "rev-parse", "--verify", "--quiet", baseline_tag],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    ).returncode
    == 0
)
if not has_tag:
    if check_slimming:
        errors.append(
            f"[BASELINE_TAG_MISSING] Baseline tag '{baseline_tag}' not found; "
            "cannot skip incremental redlines in closing mode."
        )
    else:
        print(
            f"Warning: baseline tag '{baseline_tag}' not found; falling back to HEAD for diff checks.",
            file=sys.stderr,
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
        cur_file = os.path.normpath(dline[6:])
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
        if cur_file and cur_file in packing_by_file and cur_line in packing_by_file[cur_file]:
            pkind = packing_by_file[cur_file][cur_line]
            errors.append(
                f"[{pkind}] {cur_file}:{cur_line}: {content.strip()[:80]}"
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
    norm_u = os.path.normpath(ufile)
    with open(ufile, "r", encoding="utf-8", errors="ignore") as f:
        for idx, uline in enumerate(f, 1):
            uline_clean = uline.rstrip("\r\n")
            if len(uline_clean) > 120:
                errors.append(
                    f"[LINE_TOO_LONG:{len(uline_clean)}>120] {ufile}:{idx}: {uline_clean[:80]}..."
                )
            if norm_u in packing_by_file and idx in packing_by_file[norm_u]:
                pkind = packing_by_file[norm_u][idx]
                errors.append(
                    f"[{pkind}] {ufile}:{idx}: {uline_clean.strip()[:80]}"
                )


# Version anchor checks (5 code/script anchors always; +5 doc anchors in closing mode)
def read_text_if_exists(rel_path: str) -> str | None:
    if not os.path.isfile(rel_path):
        errors.append(f"[VERSION_ANCHOR_MISSING_FILE] {rel_path}")
        return None
    with open(rel_path, "r", encoding="utf-8") as f:
        return f.read()


code_versions: list[tuple[str, str]] = []

ts_text = read_text_if_exists("Sources/GDDCore/ToolSurface.swift")
if ts_text is not None:
    m = re.search(r'public\s+static\s+let\s+version\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"', ts_text)
    if m:
        code_versions.append(("Sources/GDDCore/ToolSurface.swift", m.group(1)))
    else:
        errors.append("[VERSION_ANCHOR_NOT_FOUND] Sources/GDDCore/ToolSurface.swift")

pj_text = read_text_if_exists("plugin.json")
if pj_text is not None:
    try:
        pj_ver = json.loads(pj_text).get("version")
        if isinstance(pj_ver, str) and re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", pj_ver):
            code_versions.append(("plugin.json", pj_ver))
        else:
            errors.append(f"[VERSION_ANCHOR_INVALID] plugin.json: {pj_ver!r}")
    except Exception as exc:
        errors.append(f"[VERSION_ANCHOR_PARSE_ERROR] plugin.json: {exc}")

mj_text = read_text_if_exists(".agents/plugins/marketplace.json")
if mj_text is not None:
    try:
        plugins = json.loads(mj_text).get("plugins", [])
        entry = next(
            (p for p in plugins if isinstance(p, dict) and p.get("name") == "gemini-desktop-dispatch"),
            plugins[0] if plugins else None,
        )
        mj_ver = entry.get("version") if isinstance(entry, dict) else None
        if isinstance(mj_ver, str) and re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", mj_ver):
            code_versions.append((".agents/plugins/marketplace.json", mj_ver))
        else:
            errors.append(f"[VERSION_ANCHOR_INVALID] .agents/plugins/marketplace.json: {mj_ver!r}")
    except Exception as exc:
        errors.append(f"[VERSION_ANCHOR_PARSE_ERROR] .agents/plugins/marketplace.json: {exc}")

inst_text = read_text_if_exists("install.sh")
if inst_text is not None:
    m = re.search(r'^VERSION="([0-9]+\.[0-9]+\.[0-9]+)"$', inst_text, flags=re.MULTILINE)
    if m:
        code_versions.append(("install.sh", m.group(1)))
    else:
        errors.append("[VERSION_ANCHOR_NOT_FOUND] install.sh")

bu_text = read_text_if_exists("build-universal.sh")
if bu_text is not None:
    m = re.search(
        r'^VERSION="\$\{VERSION:-([0-9]+\.[0-9]+\.[0-9]+)\}"$',
        bu_text,
        flags=re.MULTILINE,
    )
    if m:
        code_versions.append(("build-universal.sh", m.group(1)))
    else:
        errors.append("[VERSION_ANCHOR_NOT_FOUND] build-universal.sh")

checked_versions = list(code_versions)

if check_slimming:
    for doc_path in ("README.md", "README.zh-CN.md", "rules/AGENTS.md"):
        d_text = read_text_if_exists(doc_path)
        if d_text is not None:
            first_line = next((ln for ln in d_text.splitlines() if ln.strip()), "")
            m = re.search(r"^#\s+.*\bv([0-9]+\.[0-9]+\.[0-9]+)\b", first_line)
            if m:
                checked_versions.append((f"{doc_path}:heading", m.group(1)))
            else:
                errors.append(f"[VERSION_ANCHOR_NOT_FOUND] {doc_path} (first-line heading)")

    sk_text = read_text_if_exists("skills/gemini-desktop-dispatch/SKILL.md")
    if sk_text is not None:
        m_desc = re.search(
            r"^description:.*\bv([0-9]+\.[0-9]+\.[0-9]+)\b",
            sk_text,
            flags=re.MULTILINE,
        )
        if m_desc:
            checked_versions.append(("skills/gemini-desktop-dispatch/SKILL.md:description", m_desc.group(1)))
        else:
            errors.append("[VERSION_ANCHOR_NOT_FOUND] skills/gemini-desktop-dispatch/SKILL.md (YAML description)")

        m_head = re.search(
            r"^#\s+.*\bv([0-9]+\.[0-9]+\.[0-9]+)\b",
            sk_text,
            flags=re.MULTILINE,
        )
        if m_head:
            checked_versions.append(("skills/gemini-desktop-dispatch/SKILL.md:heading", m_head.group(1)))
        else:
            errors.append("[VERSION_ANCHOR_NOT_FOUND] skills/gemini-desktop-dispatch/SKILL.md (body # heading)")

distinct_versions = sorted({v for _, v in checked_versions})
if len(distinct_versions) > 1:
    detail = ", ".join(f"{label}={ver}" for label, ver in checked_versions)
    errors.append(f"[VERSION_MISMATCH] Expected all checked anchors to match, got: {detail}")

pure_swift_lines = sum(swift_file_line_counts.values())
over_1000_files = sorted(
    [(p, cnt) for p, cnt in swift_file_line_counts.items() if cnt > default_file_line_cap]
)


def fmt_delta(cur: int, base: int) -> str:
    d = cur - base
    return f"+{d:,}" if d >= 0 else f"{d:,}"


anchor_ver_str = distinct_versions[0] if len(distinct_versions) == 1 else "MISMATCH"
print(
    f"Mode: {mode} | Version anchors ({len(checked_versions)} checked): {anchor_ver_str}"
)
print(
    f"Sources/ pure Swift lines: {pure_swift_lines:,} "
    f"(v5.8.2 baseline: {baseline_pure_swift_lines:,}, "
    f"delta: {fmt_delta(pure_swift_lines, baseline_pure_swift_lines)}, "
    f"closing cap: <= {pure_swift_cap:,})"
)
print(
    f"Chars strip_comments_only: {total_no_comments_chars:,} "
    f"(v5.8.2 baseline: {baseline_no_comments_chars:,}, "
    f"delta: {fmt_delta(total_no_comments_chars, baseline_no_comments_chars)}, "
    f"closing cap: <= {no_comments_chars_cap:,})"
)
print(
    f"Chars strip_swift:         {total_strip_swift_chars:,} "
    f"(v5.8.2 baseline: {baseline_strip_swift_chars:,}, "
    f"delta: {fmt_delta(total_strip_swift_chars, baseline_strip_swift_chars)}, "
    f"closing cap: <= {strip_swift_chars_cap:,})"
)
print(
    f"Comment lines:             {total_comment_lines:,} "
    f"(floor: >= {comment_lines_floor:,})"
)
print(
    f"Packing stock (Sources/):  {total_packing_count:,} "
    f"(v5.8.2 baseline: {baseline_packing_count:,}, "
    f"delta: {fmt_delta(total_packing_count, baseline_packing_count)}, "
    f"closing cap: <= {packing_count_cap:,})"
)
print(
    f"Files > 1,000 lines:       {len(over_1000_files)} "
    f"(closing cap: <= {over_1000_files_cap})"
)

if check_slimming:
    if pure_swift_lines > pure_swift_cap:
        errors.append(
            f"[SLIMMING_CAP_SWIFT_LINES] Sources/ pure Swift lines {pure_swift_lines} "
            f"exceeds cap {pure_swift_cap}"
        )
    if total_no_comments_chars > no_comments_chars_cap:
        errors.append(
            f"[SLIMMING_CAP_NO_COMMENTS_CHARS] strip_comments_only chars {total_no_comments_chars} "
            f"exceeds cap {no_comments_chars_cap}"
        )
    if total_strip_swift_chars > strip_swift_chars_cap:
        errors.append(
            f"[SLIMMING_CAP_STRIP_SWIFT_CHARS] strip_swift chars {total_strip_swift_chars} "
            f"exceeds cap {strip_swift_chars_cap}"
        )
    if total_comment_lines < comment_lines_floor:
        errors.append(
            f"[COMMENT_FLOOR_VIOLATION] Comment lines {total_comment_lines} "
            f"below floor {comment_lines_floor}"
        )
    if total_packing_count > packing_count_cap:
        errors.append(
            f"[PACKING_CAP_VIOLATION] Packing count {total_packing_count} "
            f"exceeds closing cap {packing_count_cap}"
        )
    if len(over_1000_files) > over_1000_files_cap:
        over_desc = ", ".join(f"{p}({c})" for p, c in over_1000_files)
        errors.append(
            f"[MONOLITH_COUNT_CAP] {len(over_1000_files)} files exceed 1,000 lines "
            f"(cap <= {over_1000_files_cap}): {over_desc}"
        )
    for norm_p, cnt in sorted(swift_file_line_counts.items()):
        if norm_p in split_target_950_files:
            file_cap = 950
        else:
            file_cap = special_file_line_caps.get(norm_p, default_file_line_cap)
        if cnt > file_cap:
            errors.append(
                f"[FILE_LINE_CAP] {norm_p} has {cnt} lines (cap <= {file_cap})"
            )

if errors:
    print(f"verify-redlines FAILED with {len(errors)} violation(s):", file=sys.stderr)
    for err in errors:
        print(f"  {err}", file=sys.stderr)
    sys.exit(1)

print("verify-redlines PASSED (0 redline violations).")
PY
