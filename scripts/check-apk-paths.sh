#!/usr/bin/env bash
# Verifies that release Android native libraries (.so files or lib/**/*.so inside
# an .apk / .aab) do not embed builder home-directory paths (/home/, /Users/,
# Windows drive:\Users\, or $HOME/).
#
# Usage:
#   scripts/check-apk-paths.sh <file.apk|file.aab|file.so> [...]
#
# Options:
#   --extra-forbidden <prefix>  Also fail if this literal path prefix appears (repeatable).
#   --no-home-env               Do not automatically add $HOME/ to the forbidden list.
#   --allow-missing-libapp      Do not require libapp.so inside an .apk/.aab archive.

set -euo pipefail

if ! command -v python3 >/dev/null 2>&1; then
  echo "error: python3 is required to inspect APK/SO binaries" >&2
  exit 1
fi

exec python3 - "$@" << 'PY'
import os
import re
import sys
import zipfile


def parse_args(argv):
    extra = []
    include_home = True
    require_libapp = True
    targets = []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--extra-forbidden":
            i += 1
            if i >= len(argv) or not argv[i]:
                sys.stderr.write("error: --extra-forbidden requires a non-empty value\n")
                sys.exit(2)
            extra.append(argv[i])
        elif arg == "--no-home-env":
            include_home = False
        elif arg == "--allow-missing-libapp":
            require_libapp = False
        elif arg in ("-h", "--help"):
            print("Usage: check-apk-paths.sh [--extra-forbidden <prefix>] [--no-home-env] [--allow-missing-libapp] <apk|aab|so>...")
            sys.exit(0)
        elif arg == "--":
            targets.extend(argv[i + 1 :])
            break
        elif arg.startswith("-"):
            sys.stderr.write(f"error: unknown option: {arg}\n")
            sys.exit(2)
        else:
            targets.append(arg)
        i += 1
    if not targets:
        sys.stderr.write("error: provide at least one .apk, .aab, or .so path\n")
        sys.exit(2)
    return targets, extra, include_home, require_libapp


def build_patterns(extra_prefixes, include_home):
    # Case-sensitive for /home/ and /Users/ so lowercase API routes such as
    # /v1/users/ do not false-positive.
    raw_regexes = [
        rb"/home/[A-Za-z0-9._-]+/",
        rb"/Users/[A-Za-z0-9._-]+/",
        rb"[A-Za-z]:[/\\]Users[/\\][A-Za-z0-9._ -]+[/\\]",
    ]

    literal_prefixes = list(extra_prefixes)
    if include_home:
        home = os.environ.get("HOME", "")
        if home and home not in ("/", "/tmp", "/var/tmp"):
            norm = home.rstrip("/") + "/"
            literal_prefixes.append(norm)
            try:
                real = os.path.realpath(home)
                if real and real not in ("/", "/tmp", "/var/tmp") and real != home:
                    literal_prefixes.append(real.rstrip("/") + "/")
            except OSError:
                pass

    seen = set()
    for prefix in literal_prefixes:
        if prefix in seen:
            continue
        seen.add(prefix)
        raw_regexes.append(re.escape(prefix.encode("utf-8")))

    ascii_patterns = [re.compile(r) for r in raw_regexes]

    # Also scan UTF-16LE encodings of literal home prefixes (Linux, macOS, Windows).
    utf16_literals = [b"/home/", b"/Users/", b":\\Users\\", b":/Users/"]
    for prefix in seen:
        utf16_literals.append(prefix.encode("utf-8"))
    utf16_patterns = [
        re.compile(re.escape(lit.decode("utf-8").encode("utf-16le")))
        for lit in utf16_literals
    ]
    return ascii_patterns, utf16_patterns


def extract_printable(data, start, end):
    lo = start
    while lo > 0 and lo > start - 200 and 32 <= data[lo - 1] < 127:
        lo -= 1
    hi = end
    limit = min(len(data), end + 200)
    while hi < limit and 32 <= data[hi] < 127:
        hi += 1
    return data[lo:hi].decode("utf-8", errors="replace")


def scan_bytes(data, ascii_patterns, utf16_patterns):
    hits = []
    seen_spans = set()
    for pat in ascii_patterns:
        for m in pat.finditer(data):
            text = extract_printable(data, m.start(), m.end())
            if text not in seen_spans:
                seen_spans.add(text)
                hits.append(text)
    for pat in utf16_patterns:
        for m in pat.finditer(data):
            lo = max(0, m.start() - 160)
            hi = min(len(data), m.end() + 160)
            # Align to 2-byte boundary relative to match start.
            lo += (m.start() - lo) % 2
            hi -= (hi - m.end()) % 2
            try:
                decoded = data[lo:hi].decode("utf-16le", errors="ignore")
            except Exception:
                decoded = repr(m.group(0))
            cleaned = "".join(ch if 32 <= ord(ch) < 127 else " " for ch in decoded).strip()
            if cleaned not in seen_spans:
                seen_spans.add(cleaned)
                hits.append(f"(utf-16le) {cleaned}")
    return hits


def is_archive(path):
    lower = path.lower()
    if lower.endswith(".so"):
        return False
    return lower.endswith(".apk") or lower.endswith(".aab") or zipfile.is_zipfile(path)


def check_target(path, ascii_patterns, utf16_patterns, require_libapp):
    if not os.path.isfile(path):
        sys.stderr.write(f"FAIL {path}: file not found\n")
        return False

    ok = True
    if is_archive(path):
        try:
            zf = zipfile.ZipFile(path, "r")
        except zipfile.BadZipFile as exc:
            sys.stderr.write(f"FAIL {path}: invalid archive ({exc})\n")
            return False
        with zf:
            so_entries = sorted(
                name
                for name in zf.namelist()
                if name.endswith(".so")
                and (name.startswith("lib/") or "/lib/" in name)
            )
            if not so_entries:
                sys.stderr.write(f"FAIL {path}: archive contains no lib/**/*.so entries\n")
                return False
            has_libapp = any(os.path.basename(e) == "libapp.so" for e in so_entries)
            if require_libapp and not has_libapp:
                sys.stderr.write(f"FAIL {path}: archive contains no libapp.so\n")
                return False
            for entry in so_entries:
                data = zf.read(entry)
                hits = scan_bytes(data, ascii_patterns, utf16_patterns)
                if hits:
                    ok = False
                    sys.stderr.write(
                        f"FAIL {path}:{entry}: found {len(hits)} embedded home-directory path(s):\n"
                    )
                    for sample in hits[:10]:
                        sys.stderr.write(f"  {sample}\n")
                else:
                    print(f"OK   {path}:{entry}")
    else:
        with open(path, "rb") as fh:
            data = fh.read()
        hits = scan_bytes(data, ascii_patterns, utf16_patterns)
        if hits:
            ok = False
            sys.stderr.write(
                f"FAIL {path}: found {len(hits)} embedded home-directory path(s):\n"
            )
            for sample in hits[:10]:
                sys.stderr.write(f"  {sample}\n")
        else:
            print(f"OK   {path}")
    return ok


def main():
    targets, extra, include_home, require_libapp = parse_args(sys.argv[1:])
    ascii_patterns, utf16_patterns = build_patterns(extra, include_home)
    all_ok = True
    for target in targets:
        if not check_target(target, ascii_patterns, utf16_patterns, require_libapp):
            all_ok = False
    sys.exit(0 if all_ok else 1)


if __name__ == "__main__":
    main()
PY
