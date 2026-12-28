#!/bin/bash
# アプリのビルドとテストを同時に実行し、英語の訳がそろっているかも調べて、エラーと結果だけを表示する。
cd "$(dirname "$0")/.." && . scripts/env.sh
log=$(mktemp -d)
swift build -c release --product GPUTally --scratch-path .build/release-scratch "${link[@]}" >"$log/build" 2>&1 & b=$!
mkdir -p .build/strings
swift test -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$PWD/.build/strings" >"$log/test" 2>&1 & t=$!
wait $b; rb=$?; wait $t; rt=$?
clean() { sed $'s/\x1b\\[[0-9;]*m//g' "$1" | grep -v 'search path' | sed "s|$PWD/||"; }
echo "== ビルド ($rb)"; clean "$log/build" | grep -E '^[^ ]*(error|warning):|^[^ ]+: (error|warning):' | sort -u | head -30
echo "== テスト ($rt)"; clean "$log/test" | grep -E ': error:|✘|Test run with' | sort -u | head -40
echo "== 英語の訳"; scripts/check-strings.py .build/strings; rs=$?
rm -r "$log"
exit $((rb | rt | rs))
