#!/bin/bash
# アプリのビルドとテストを同時に実行し、エラーと結果だけを表示する。
cd "$(dirname "$0")/.." && . scripts/env.sh
log=$(mktemp -d)
swift build -c release --product GPUTally --scratch-path .build/release-scratch "${link[@]}" >"$log/build" 2>&1 & b=$!
swift test >"$log/test" 2>&1 & t=$!
wait $b; rb=$?; wait $t; rt=$?
clean() { sed $'s/\x1b\\[[0-9;]*m//g' "$1" | grep -v 'search path' | sed "s|$PWD/||"; }
echo "== ビルド ($rb)"; clean "$log/build" | grep -E '^[^ ]*(error|warning):|^[^ ]+: (error|warning):' | sort -u | head -30
echo "== テスト ($rt)"; clean "$log/test" | grep -E ': error:|✘|Test run with' | sort -u | head -40
rm -r "$log"
exit $((rb | rt))
