export PATH=/Users/dwyane/fl-toolchain/flutter/bin:/Users/dwyane/fl-toolchain/flutter/bin/cache/dart-sdk/bin:/Users/dwyane/fl-toolchain/cargo/bin:/Users/dwyane/fl-toolchain/go/bin:$PATH
export RUSTUP_HOME=/Users/dwyane/fl-toolchain/rustup
export CARGO_HOME=/Users/dwyane/fl-toolchain/cargo
export FLUTTER_STORAGE_BASE_URL=https://storage.flutter-io.cn
export PUB_HOSTED_URL=https://pub.flutter-io.cn
export GOPROXY=https://goproxy.cn,direct
export RUSTUP_DIST_SERVER=https://mirrors.ustc.edu.cn/rust-static
[ -f /Users/dwyane/fl-toolchain/cargo/env ] && . /Users/dwyane/fl-toolchain/cargo/env
export PATH=/Users/dwyane/fl-toolchain/cmake-3.31.6-macos-universal/CMake.app/Contents/bin:$PATH
export BINDGEN_EXTRA_CLANG_ARGS_aarch64_apple_ios="--sysroot=$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null) --target=arm64-apple-ios"
