#!/usr/bin/env bash
# What: diff-aware turn-end gate — an agent cannot end its turn with the
#       working tree failing validate:fast.
# Where: stamped as .quality/stop-validate.sh; run by the stamped Claude Stop hook and by the
#       user-level Codex Stop hook (hooks/codex-stop.sh).
# Why:  closes "agent declares done without checking". exit 2 + stderr is the
#       block protocol in both runtimes. stop_hook_active releases after one
#       blocked round to avoid livelock — pre-commit and CI still gate behind it.
set -uo pipefail
payload="$(cat 2>/dev/null || true)"

# Resolve the repo from the SESSION'S cwd, not the hook process's own.
#
# Both runtimes launch a Stop hook with cwd set to the PROJECT dir, which is not necessarily the
# tree the session edited: a session working in a linked worktree would otherwise have the
# project dir validated, and every dirty file there attributed to it. On a box where several sessions share one primary checkout, that makes a
# peer's in-flight work block a session that never opened those files, and the message it prints
# ("fix before ending the turn") tells that session to fix work it does not own. Reproduced:
# a clean session worktree, a project dir carrying an unrelated session's broken untracked file,
# and this gate exits 2.
#
# Falls back to the hook's own cwd whenever the payload carries no usable directory, so a runtime
# that omits the field, or names one that has since been removed, behaves exactly as before.
# Preserve pathname newlines while removing only the command's output terminator.
capture_line() {
  local value
  value="$("$@" && printf '.')" || return 1
  value=${value%.}
  REPLY=${value%$'\n'}
}
capture_line python3 -c "import json,sys
try: print(json.load(sys.stdin).get('cwd','') or '')
except Exception: print('')" <<<"$payload" 2>/dev/null || REPLY=""
session_cwd=$REPLY
root=""
if [ -n "$session_cwd" ] && [ -d "$session_cwd" ]; then
  capture_line git -C "$session_cwd" rev-parse --show-toplevel 2>/dev/null && root=$REPLY
fi
if [ -z "$root" ]; then
  capture_line git rev-parse --show-toplevel 2>/dev/null || exit 0
  root=$REPLY
fi
[ -n "$root" ] || exit 0

# ...but only this project's own trees. The session's cwd can be any directory, including a clone
# of some other repository; this hook belongs to the project it is stamped into and validates
# that project's primary checkout and linked worktrees, nothing else. A tree belongs to the
# project when it shares its git common dir with the directory this script is installed in. The
# anchor is the script's location and not the process cwd, because the runtime's config names
# this file by path while the cwd it launches hooks from is the runtime's choice. Both sides are
# resolved to a physical absolute path first: `--git-common-dir` prints `.git` for a primary
# checkout and an absolute path for a worktree, and either may sit behind a symlink.
# Any other tree, a submodule included (its common dir is its own), exits 0 untouched.
physical_dir() { (cd "$1" && cd "$2" && pwd -P); }
common_dir() { # $1=dir inside a work tree → physical absolute path of its git common dir in REPLY
  local g
  capture_line git -C "$1" rev-parse --git-common-dir 2>/dev/null || return 1
  g=$REPLY
  [ -n "$g" ] || return 1
  capture_line physical_dir "$1" "$g" 2>/dev/null
}
capture_line dirname "${BASH_SOURCE[0]}" || exit 0
common_dir "$REPLY" || exit 0
own=$REPLY
common_dir "$root" || exit 0
theirs=$REPLY
[ -n "$own" ] && [ "$own" = "$theirs" ] || exit 0

cd "$root" || exit 0
[ -f .quality-kit.json ] || exit 0

# Skip only if every path in a successful, well-formed status is docs-only. In -z
# format a rename/copy has a second NUL-terminated path (the source).
if python3 -c '
import subprocess, sys
try:
    data = subprocess.check_output(["git", "status", "--porcelain", "-z", "--untracked-files=all"])
    if data and not data.endswith(b"\0"):
        sys.exit(1)
    records = iter(data[:-1].split(b"\0") if data else [])
    # Porcelain v1 XY combinations documented by git-status; unknown means validate.
    statuses = {bytes((x, y)) for x in b"MTARC" for y in b" MTD"} | {
        b" A", b" M", b" T", b" D", b" R", b" C", b"D ",
        b"DD", b"AU", b"UD", b"UA", b"DU", b"AA", b"UU", b"??",
    }
    for record in records:
        if len(record) < 4 or record[2:3] != b" " or record[:2] not in statuses:
            sys.exit(1)
        paths = [record[3:]]
        if b"R" in record[:2] or b"C" in record[:2]:
            paths.append(next(records))
        for path in paths:
            if (any(part in (b"", b".", b"..") for part in path.split(b"/")) or
                    not (path.startswith(b"docs/") or path.endswith((b".md", b".txt")))):
                sys.exit(1)
except Exception:
    sys.exit(1)
' 2>/dev/null; then
  exit 0
fi

# Skip a tree this hook already validated GREEN when nothing in it changed since: same
# HEAD, same status, same content in every listed path. A red run records nothing, so an unchanged
# red tree is blocked again on every turn end rather than once (kit#160). The record lives in this tree's own git
# dir, so each worktree keeps its own and none of it shows in the tree. A fingerprint that cannot
# be computed (failed status, a listed directory or special file) leaves fp_file empty and the gate
# runs as before.
fp_file=""
if capture_line git rev-parse --absolute-git-dir 2>/dev/null && [ -n "$REPLY" ] && fp="$(python3 -c '
import hashlib, os, stat, subprocess, sys
h = hashlib.sha256(subprocess.check_output(["git", "rev-parse", "--verify", "HEAD"]))
data = subprocess.check_output(["git", "status", "--porcelain", "-z", "--untracked-files=all"])
h.update(data)
records = iter(data[:-1].split(b"\0") if data else [])
for record in records:
    paths = [record[3:]]
    if b"R" in record[:2] or b"C" in record[:2]:
        paths.append(next(records))
    for path in paths:
        h.update(path + b"\0")
        try:
            st = os.lstat(path)
        except (FileNotFoundError, NotADirectoryError):
            h.update(b"missing\0")
            continue
        if stat.S_ISLNK(st.st_mode):
            h.update(b"link\0" + os.readlink(path) + b"\0")
        elif stat.S_ISREG(st.st_mode):
            content = hashlib.sha256()
            with open(path, "rb") as f:
                for chunk in iter(lambda: f.read(1 << 20), b""):
                    content.update(chunk)
            h.update(b"file\0" + content.digest())
        else:
            sys.exit(1)
print(h.hexdigest())
' 2>/dev/null)" && [ -n "$fp" ]; then
  fp_file="$REPLY/quality-kit-stop-fingerprint"
  [ "$(cat "$fp_file" 2>/dev/null)" = "$fp" ] && exit 0
fi

stop_hook_active() { # prints True when the payload says this stop was already blocked once
  printf '%s' "$payload" | python3 -c "import json,sys
try: print(json.load(sys.stdin).get('stop_hook_active',False))
except Exception: print(False)" 2>/dev/null
}

if runner="$(python3 -c '
import json, sys
try:
    with open(".quality-kit.json") as f:
        config = json.load(f)
    if not isinstance(config, dict):
        sys.exit(1)
    runner = config.get("runner", "npm")
    if not isinstance(runner, str) or runner not in ("npm", "make"):
        sys.exit(1)
    print(runner)
except Exception:
    sys.exit(1)
' 2>/dev/null)"; then
  case "$runner" in
    npm)  cmd=(npm run --silent validate:fast) ;;
    make) cmd=(make validate-fast) ;;
  esac
  # One validate per project at a time (all trees share one git common dir). fd 9 holds a flock(2)
  # on a file in that dir until this hook exits, whatever the result; the runner gets fd 9 closed
  # so nothing it leaves behind can keep the lock. A busy lock does not wait: it blocks the turn
  # (this tree went unvalidated) and records no fingerprint, released like a red run after one
  # blocked round (kit#172). A lock that cannot be opened or taken for any other reason runs the
  # gate unlocked, as before.
  if { exec 9>>"$own/quality-kit-validate.lock"; } 2>/dev/null; then
    python3 -c '
import fcntl, sys
try:
    fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(3)
' 2>/dev/null
    if [ $? -eq 3 ]; then
      if [ "$(stop_hook_active)" = "True" ]; then
        echo "[quality-kit] another validate:fast is still running for this project after a blocked round — releasing stop; pre-commit and CI will gate." >&2
        exit 0
      fi
      echo "[quality-kit] another validate:fast is running for this project — could not validate this tree; run validate:fast yourself before ending the turn." >&2
      exit 2
    fi
  fi
  # The run is bounded by QK_STOP_BUDGET seconds from hook start (default 105, at most 110; with
  # the kill's 2s grace that stays under the stamped Stop hook's 120s timeout, kit#174). Past the
  # timeout the runtime kills this hook, and a killed Stop hook ends the turn unvalidated. So the
  # run gets its own session and the time left; an overrun gets TERM, then KILL for its whole
  # process group after at most 2s, and the turn is BLOCKED unvalidated with the same one-round
  # stop_hook_active release as a red run. No fingerprint is recorded.
  budget="${QK_STOP_BUDGET:-105}"
  [[ "$budget" =~ ^[0-9]{1,3}$ ]] || budget=105
  budget=$((10#$budget))  # base 10: a zero-padded 08 is not octal
  [ "$budget" -le 110 ] || budget=110
  left=$((budget - SECONDS))
  if [ "$left" -le 0 ]; then
    out=""; status=124
  else
    # Exit 124 means the deadline expired; the run's own 124 is reported as 1 (still red, output
    # kept). The deadline covers the run's output too: the wrapper reads it to EOF itself, so a
    # descendant left holding the pipe after the runner exits is an overrun, not a hang of `$(...)`.
    # A signal to this hook's process group does not reach the run in its own session, so the wrapper
    # ends the run on it the way the deadline does (#208). A signal to this shell alone reaches
    # neither: the run then keeps its deadline, and the project lock through the `$(...)` subshell.
    out="$(python3 -c '
import os, signal, subprocess, sys
p, got, signals = None, [], (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)
def end(status):
    # Further signals are ignored from here: each would start the 2s of grace again.
    for s in signals: signal.signal(s, signal.SIG_IGN)
    # TERM, at most 2s of grace, then KILL the whole group whether or not the leader has gone:
    # a descendant that ignores TERM must not outlive the hook. The pipe is not drained again.
    try:
        os.killpg(p.pid, signal.SIGTERM)
        try: p.wait(timeout=2)
        except subprocess.TimeoutExpired: pass
        os.killpg(p.pid, signal.SIGKILL)
    except ProcessLookupError: pass
    os._exit(status)
def on_signal(num, _):
    # Ends the run here, whatever it interrupts: raising could be lost in another handler. While
    # the run is being started there is no group to end yet; the check after the start does it.
    got.append(num)
    if p: end(128 + num)
for s in signals:
    if signal.getsignal(s) != signal.SIG_IGN: signal.signal(s, on_signal)
p = subprocess.Popen(sys.argv[2:], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                     start_new_session=True)
if got: end(128 + got[0])
try:
    data, _ = p.communicate(timeout=int(sys.argv[1]))
except subprocess.TimeoutExpired:
    end(124)
sys.stdout.buffer.write(data)
rc = p.returncode
sys.exit(128 - rc if rc < 0 else (1 if rc == 124 else rc))
' "$left" "${cmd[@]}" 2>&1 9>&-)"; status=$?
  fi
  if [ "$status" -eq 124 ]; then
    if [ "$(stop_hook_active)" = "True" ]; then
      echo "[quality-kit] validate:fast overran the turn-end budget (${budget}s) again after a blocked round — releasing stop; pre-commit and CI will gate." >&2
      exit 0
    fi
    echo "[quality-kit] validate:fast did not finish within the turn-end budget (${budget}s) — could not validate this tree; run validate:fast yourself before ending the turn." >&2
    exit 2
  fi
  # Only a green run is recorded; a red tree must keep blocking. Best-effort: if it cannot be
  # written, the next run on this tree simply validates.
  [ "$status" -ne 0 ] || [ -z "$fp_file" ] || printf '%s\n' "$fp" 2>/dev/null > "$fp_file"
else
  out="Invalid or unreadable .quality-kit.json configuration (runner must be npm or make)."
  status=1
fi
[ "$status" -eq 0 ] && exit 0

if [ "$(stop_hook_active)" = "True" ]; then
  echo "[quality-kit] validate:fast still red after a blocked round — releasing stop; pre-commit and CI will gate." >&2
  exit 0
fi
{ echo "[quality-kit] validate:fast FAILED — fix before ending the turn:"; printf '%s\n' "$out" | tail -40; } >&2
exit 2
