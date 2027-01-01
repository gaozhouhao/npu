#!/usr/bin/env bash
set -eu
ulimit -c 0
base=$(dirname "$(realpath "$0")")
model="$base/model"
run() {
  engine=$(realpath "$1")
  local tag=$2
  for case in single dot2 hybrid; do
    (cd "$model/$case"; mapfile -t args <args; stdbuf -oL "$engine" "${args[@]}" +TRACE) > "$model/$case/$tag.log" 2>&1 || { tail -8 "$model/$case/$tag.log";return 1; }
    grep -H '^PASS DDR256' "$model/$case/$tag.log"
  done
}
run "$1" sc &
a=$!
run "$2" rtl &
b=$!
wait "$a";wait "$b"
for case in single dot2 hybrid;do
    diff <(grep '^PASS DDR256' "$model/$case/sc.log") <(grep '^PASS DDR256' "$model/$case/rtl.log")
done
