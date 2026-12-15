#!/usr/bin/env bash
# What: tests for ci/install-go-tools.sh's cache rules, offline: the single-user check on every
#       directory on the way, the reuse of a complete entry, and the hard errors on a tampered or
#       unfinished one. No case downloads anything: each that gets past the checks meets a ready entry.
# Where: quality-kit/ci.
# Why:  the cache is single-user by design and this check is what enforces it; an entry is trusted
#       only while its tools match the sha256 recorded at install. A check that quietly passed would
#       hand the gate whatever binaries sat there.
set -euo pipefail
DIR="$(CDPATH= cd "$(dirname "$0")" && pwd)"
KIT="$(dirname "$DIR")"
INST="$DIR/install-go-tools.sh"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) ;;
  *) echo "SKIP install-go-tools cases — the installer runs on linux-amd64 only"; echo "ALL PASS"; exit 0 ;;
esac
T="$(mktemp -d)"
trap 'chmod -R u+w "$T"; rm -r "$T"' EXIT
key="$(cat "$KIT/go/PINS" "$INST" | sha256sum | cut -c1-16)"
# run <xdg> — the installer against cache home <xdg>; sets rc and out
run() { rc=0; out="$(XDG_CACHE_HOME="$1" bash "$INST" 2>&1)" || rc=$?; }
# ready <xdg> — a complete entry for these pins: stub tools and their recorded sha256
ready() {
  local e="$1/quality-kit-go-tools/$key" t
  mkdir -p -m 700 "$1/quality-kit-go-tools" "$e" "$e/bin"
  for t in go gofmt gofumpt goimports govulncheck golangci-lint; do printf '#!/bin/sh\necho %s\n' "$t" >"$e/bin/$t"; done
  (cd "$e" && sha256sum bin/go bin/gofmt bin/gofumpt bin/goimports bin/govulncheck bin/golangci-lint >.complete)
  echo "$e"
}

X="$T/args"; mkdir -m 700 "$X"
rc=0; out="$(XDG_CACHE_HOME="$X" bash "$INST" somewhere 2>&1)" || rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"no arguments"* ]] && ok "an argument is refused" || bad "an argument is refused" "rc=$rc $out"

X="$T/reuse"; mkdir -m 700 "$X"; E="$(ready "$X")"
run "$X"
[ "$rc" = 0 ] && [ "$out" = "$E/bin" ] && ok "a complete, intact entry is reused without a download" || bad "a complete, intact entry is reused without a download" "rc=$rc $out"

printf '#!/bin/sh\necho swapped\n' >"$E/bin/golangci-lint"
run "$X"
[ "$rc" = 1 ] && [[ "$out" == *"$E"*"no longer matches the sha256"* ]] && grep -q swapped "$E/bin/golangci-lint" \
  && ok "a tool changed since install is a hard error naming the entry, the entry untouched" \
  || bad "a tool changed since install is a hard error naming the entry, the entry untouched" "rc=$rc $out"

X="$T/nomarker"; mkdir -m 700 "$X"; E="$(ready "$X")"; rm "$E/.complete"
run "$X"
[ "$rc" = 1 ] && [[ "$out" == *"$E has no .complete marker"* ]] && [ -d "$E/bin" ] \
  && ok "an entry without its marker is never used, nor removed" || bad "an entry without its marker is never used, nor removed" "rc=$rc $out"

for mode in 770 707 775; do
  X="$T/mode$mode"; mkdir -m 700 "$X"; E="$(ready "$X")"; chmod "$mode" "$X/quality-kit-go-tools"
  run "$X"
  [ "$rc" = 1 ] && [[ "$out" == *"quality-kit-go-tools is writable by its group or by others (mode $mode)"*"single-user by design"* ]] \
    && ok "a cache root of mode $mode is refused" || bad "a cache root of mode $mode is refused" "rc=$rc $out"
done
X="$T/sharedcache"; mkdir -m 700 "$X"; E="$(ready "$X")"; chmod 777 "$X"
run "$X"
[ "$rc" = 1 ] && [[ "$out" == *"is writable by its group or by others"* ]] \
  && ok "a world-writable cache home is refused" || bad "a world-writable cache home is refused" "rc=$rc $out"
chmod 700 "$X"
X="$T/linked"; mkdir -m 700 "$X" "$T/elsewhere"; ln -s "$T/elsewhere" "$X/quality-kit-go-tools"
run "$X"
[ "$rc" = 1 ] && [[ "$out" == *"quality-kit-go-tools is a symlink or not a directory"* ]] \
  && ok "a symlinked cache dir is refused" || bad "a symlinked cache dir is refused" "rc=$rc $out"
X="$T/entrymode"; mkdir -m 700 "$X"; E="$(ready "$X")"; chmod 770 "$E"
run "$X"
[ "$rc" = 1 ] && [[ "$out" == *"$E is writable by its group or by others"* ]] \
  && ok "an entry its group can write is refused" || bad "an entry its group can write is refused" "rc=$rc $out"

# A cold install from nothing, under a permissive umask, stopped at its first download by a proxy that
# refuses every connection: the cache dirs the installer itself made are 0700, and its staging dir is gone.
X="$T/cold/home"
# NO_PROXY/no_proxy unset: an inherited bypass (say NO_PROXY='*') would skip the proxy and really download.
rc=0; out="$(umask 022; env -u NO_PROXY -u no_proxy https_proxy=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 \
  http_proxy=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 XDG_CACHE_HOME="$X" bash "$INST" 2>&1)" || rc=$?
modes="$(stat -c %a "$X" "$X/quality-kit-go-tools" 2>&1 | tr '\n' ' ')"
left="$(ls -A "$X/quality-kit-go-tools" 2>&1)"
[ "$rc" = 1 ] && [[ "$out" == *"cannot download"* ]] && [ "$modes" = "700 700 " ] && [ -z "$left" ] \
  && ok "a cold install makes its cache dirs 0700 and leaves no stage on failure" \
  || bad "a cold install makes its cache dirs 0700 and leaves no stage on failure" "rc=$rc modes=$modes left=[$left] $out"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
