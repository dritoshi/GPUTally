# ビルドに使う SDK を決める。
# macOS 27 の SDK は SwiftUI のマクロ用プラグインを必要とし、それは Xcode 本体にしか入っていない。
# Command Line Tools だけの環境では、同梱されている macOS 26 の SDK を使う。
if [ -z "$SDKROOT" ] && [ "$(xcode-select -p)" = /Library/Developer/CommandLineTools ]; then
  sdk=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.*.sdk 2>/dev/null | sort -V | tail -1)
  [ -n "$sdk" ] && export SDKROOT="$sdk"
fi

# SwiftPM は SDK の版として最低対応の macOS 14 を記録することがあり、そうなると macOS が旧デザインで動かす。
# 実際に使う SDK の版を記録させる。
link=(-Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$(xcrun --show-sdk-version)")
