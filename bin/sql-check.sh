#!/usr/bin/env bash
# What: SQL checks for Postgres / Supabase migrations -- pinned squawk (migration safety) plus four
#       Supabase rules no static tool covers: RLS on every new table, `(select auth.uid())` in
#       policies, `security definer` with a `set search_path`, no grant to anon/public.
# Where: quality-kit/bin. `sql-check.sh [--config FILE] FILE...` or `sql-check.sh --changed BASE`.
# Why:  the fleet ships SQL to prod Postgres with no check at all. Applied migrations are immutable,
#       so --changed lints only files added or modified since BASE (committed, staged, unstaged or
#       untracked): the legacy corpus would otherwise land ~130 squawk hits at once.
#       Fails CLOSED: no squawk, or any version but the pinned one, refuses (78) rather than
#       passing -- a missing tool that reads as green is the #40 hole. squawk's own exit status is
#       the lint verdict. Exit: 0 clean, 1 findings, 64 usage, 78 tool missing or not the pin.
#       A finding is waived by `-- sql-allow: <rule> <reason>` on its line or the line above; the
#       reason is required, so every exception is greppable.
set -euo pipefail
KIT="$(CDPATH= cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="$KIT/sql/squawk.toml" BASE="" FILES=()
while [ $# -gt 0 ]; do case "$1" in
  --config)  CONFIG="${2:?}"; shift 2 ;;
  --changed) BASE="${2:?}"; shift 2 ;;
  -*)        echo "usage: sql-check.sh [--config FILE] (--changed BASE | FILE...)" >&2; exit 64 ;;
  *)         FILES+=("$1"); shift ;;
esac; done
command -v python3 >/dev/null 2>&1 || { echo "sql-check: python3 is required" >&2; exit 78; }

PIN="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["squawk-cli"])' "$KIT/sql/pins.json")"
if [ -n "${SQUAWK_BIN:-}" ]; then SQUAWK="$SQUAWK_BIN"; else SQUAWK="squawk"; fi
ver="$("$SQUAWK" --version 2>&1 || true)"
[ "$ver" = "squawk $PIN" ] || {
  echo "sql-check: refusing -- need squawk $PIN (pip install squawk-cli==$PIN, then SQUAWK_BIN=...), got '$ver'" >&2
  exit 78
}

if [ -n "$BASE" ]; then
  [ "${#FILES[@]}" -eq 0 ] || { echo "sql-check: --changed and explicit files are exclusive" >&2; exit 64; }
  git rev-parse --verify --quiet "$BASE^{commit}" >/dev/null || { echo "sql-check: --changed: no commit '$BASE'" >&2; exit 64; }
  while IFS= read -r -d '' f; do FILES+=("$f"); done < <(
    { git diff --name-only -z --no-renames --diff-filter=AM "$BASE" -- '*.sql'; git ls-files -z -o --exclude-standard -- '*.sql'; } | sort -zu)
fi
[ "${#FILES[@]}" -gt 0 ] || { echo "sql-check: no SQL files to check"; exit 0; }

rc=0
"$SQUAWK" --config "$CONFIG" "${FILES[@]}" || rc=1

python3 -I - "${FILES[@]}" <<'PY' || rc=1
import re, sys
R = "quality-kit/sql-"
# One pass blanks comments, dollar-quoted bodies, strings and non-word quoted identifiers (newlines kept, so
# line numbers survive): a keyword inside a function body or a policy NAME must never count.
MASK = re.compile(r"--[^\n]*|/\*.*?\*/|(\$(?:[A-Za-z_]\w*)?\$).*?\1|'(?:[^']|'')*'|\"(?:[^\"]|\"\")*\"", re.S)
# A quoted identifier that is a plain word is how supabase db diff / pg_dump write names
# (`"public"."notes"`, `to "anon"`, `set "search_path"`). An all-lowercase one means exactly what
# the unquoted name does, so it is UNQUOTED here once and every rule sees it the same way. One with
# capitals keeps its quotes, because only that one differs from the folded name. A name with spaces
# or punctuation (a policy name) is blanked like the rest.
# Words the rules below key on: a quoted one is an identifier, not the keyword, so it becomes an inert
# `q_<word>` token (the same one everywhere, so a table named "grant" still pairs create with enable).
KEYWORDS = {"create", "alter", "or", "replace", "policy", "function", "table", "unlogged", "if", "exists", "only",
            "enable", "row", "level", "security", "definer", "set", "grant", "to", "select"}
def blank(m):
    t = m.group(0)
    # Padded with spaces: Postgres needs none before a quoted name (`to"anon"`), and dropping the
    # quotes must not glue it to the keyword before it (`toanon`).
    if re.fullmatch(r'"[a-z_][a-z0-9_]*"', t):
        return " " + ("q_" + t[1:-1] if t[1:-1] in KEYWORDS else t[1:-1]) + " "
    return " " + t + " " if re.fullmatch(r'"[A-Za-z_]\w*"', t) else re.sub(r"[^\n]", " ", t)
# Postgres folds an unquoted identifier to lower case and keeps a quoted one exact: "Notes" and
# notes are two tables.
ID = r'(?:"[A-Za-z_]\w*"|[A-Za-z_]\w*)'
fold = lambda t: t[1:-1] if t.startswith('"') else t.lower()
WRAPPED = re.compile(r"\(\s*select\s+auth\s*\.\s*(?:uid|jwt|role)\s*\(\s*\)\s*\)", re.I)
BARE = re.compile(r"\bauth\s*\.\s*(?:uid|jwt|role)\s*\(\s*\)", re.I)
CREATE_TABLE = re.compile(r"^\s*create\s+(?:unlogged\s+)?table\s+(?:if\s+not\s+exists\s+)?(?:(" + ID + r")\s*\.\s*)?(" + ID + ")", re.I)
RLS_ON = re.compile(r"^\s*alter\s+table\s+(?:if\s+exists\s+)?(?:only\s+)?(?:(" + ID + r")\s*\.\s*)?(" + ID + r")\s+enable\s+row\s+level\s+security", re.I)

findings, created, enabled, raws = [], [], set(), {}
for path in sys.argv[1:]:
    raw = open(path, encoding="utf-8", errors="replace").read()
    raws[path] = raw.split("\n")
    text, pos = MASK.sub(blank, raw), 0
    for stmt in text.split(";"):
        line = text.count("\n", 0, pos + len(stmt) - len(stmt.lstrip())) + 1
        pos += len(stmt) + 1
        s = " ".join(stmt.split())
        if not s:
            continue
        if (m := CREATE_TABLE.match(s)) and fold(m.group(1) or "public") == "public":
            created.append((path, line, fold(m.group(2))))
        elif (m := RLS_ON.match(s)) and fold(m.group(1) or "public") == "public":
            enabled.add(fold(m.group(2)))
        if re.match(r"(?:create|alter)\s+policy\b", s, re.I) and BARE.search(WRAPPED.sub("", s)):
            findings.append((path, line, R + "policy-initplan", "wrap in (select auth.uid()) so Postgres evaluates it once, not per row"))
        if re.match(r"create\s+(?:or\s+replace\s+)?function\b", s, re.I) and re.search(r"\bsecurity\s+definer\b", s, re.I) \
                and not re.search(r"\bset\s+search_path\b", s, re.I):
            findings.append((path, line, R + "definer-search-path", "security definer function needs `set search_path = ''` (or a fixed path)"))
        if re.match(r"grant\b", s, re.I) and re.search(r"\bto\b[^;]*\b(?:anon|public)\b", s, re.I):
            findings.append((path, line, R + "grant-public", "grant to anon/public exposes the object through the Data API; grant to a named role"))
for path, line, name in created:
    if name not in enabled:
        findings.append((path, line, R + "rls-enabled", f"table {name} has no `alter table {name} enable row level security` in the checked files"))

def waived(path, line, rule):
    pat = re.compile(r"--\s*sql-allow:\s*" + re.escape(rule) + r"\s+\S")
    return any(0 <= i < len(raws[path]) and pat.search(raws[path][i]) for i in (line - 2, line - 1))
live = [f for f in findings if not waived(f[0], f[1], f[2])]
for path, line, rule, msg in sorted(live):
    print(f"{path}:{line}: {rule} -- {msg}")
sys.exit(1 if live else 0)
PY
exit "$rc"
