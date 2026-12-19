#!/bin/bash
#
# Kiroku を Xcode なし (Command Line Tools のみ) でビルドするスクリプト。
#
#   ./build.sh            … デバッグビルド
#   ./build.sh release    … リリースビルド (-O)
#   ./build.sh run        … ビルドしてから起動
#   ./build.sh install    … リリースビルドして /Applications に入れる
#                            （Dock・Launchpad・Spotlight から起動できるようにする）
#   ./build.sh dist       … 配布用の universal binary を作って zip に固める
#   ./build.sh clean      … build/ と dist/ を削除
#
# 話者分離の補助ツール（tools/KirokuDiarizer、FluidAudio に依存）も SwiftPM でビルドして
# Kiroku.app/Contents/Helpers/ に入れる。初回は依存の取得とビルドに数分かかる。
# KIROKU_SKIP_DIARIZER=1 なら作らない（その場合、文字起こしはできるが話者分離はできない）。
#
# dist で公証まで行う場合は、次の 2 つを環境変数で渡す。
# どちらも未設定なら ad-hoc 署名のままパッケージだけ作る。
#
#   KIROKU_DEVELOPER_ID   例: "Developer ID Application: Your Name (TEAMID)"
#   KIROKU_NOTARY_PROFILE xcrun notarytool store-credentials で作った プロファイル名
#
set -euo pipefail

APP_NAME="Kiroku"
DEPLOYMENT_TARGET="13.0"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="$ROOT/$APP_NAME"
BUILD_DIR="$ROOT/build"
DIST_DIR="$ROOT/dist"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
MACOS_DIR="$APP_BUNDLE/Contents/MacOS"
RESOURCES_DIR="$APP_BUNDLE/Contents/Resources"

MODE="${1:-debug}"
RUN_AFTER_BUILD="no"
INSTALL_AFTER_BUILD="no"

case "$MODE" in
    clean)
        rm -rf "$BUILD_DIR" "$DIST_DIR"
        echo "🧹 build/ と dist/ を削除しました"
        exit 0
        ;;
    run)
        MODE="debug"
        RUN_AFTER_BUILD="yes"
        ;;
    install)
        MODE="release"
        INSTALL_AFTER_BUILD="yes"
        ;;
    debug|release|dist)
        ;;
    *)
        echo "使い方: ./build.sh [debug|release|run|install|dist|clean]" >&2
        exit 1
        ;;
esac

if [ "$MODE" = "debug" ]; then
    OPT_FLAGS=(-Onone -g -D DEBUG)
else
    OPT_FLAGS=(-O -whole-module-optimization)
fi

# 配布物は Intel Mac でも動くよう universal binary にする。
if [ "$MODE" = "dist" ]; then
    ARCHS=(arm64 x86_64)
else
    ARCHS=("$(uname -m)")
fi

SDK_PATH="$(xcrun --show-sdk-path)"

# Command Line Tools によっては、既定の（いちばん新しい）SDK だと SwiftUI の @State が
# マクロ扱いになり、そのマクロの実装が同梱されていないためビルドできないことがある。
# その場合は、同じ場所にある他の SDK を新しい順に試し、通るものを使う。
# SDKROOT を指定していればそれをそのまま使う。
sdk_can_build_swiftui() {
    local probe_dir
    probe_dir="$(mktemp -d)"
    printf 'import SwiftUI\nstruct Probe: View { @State var value = 0; var body: some View { Text("") } }\n' \
        > "$probe_dir/probe.swift"
    xcrun swiftc -typecheck -sdk "$1" -target "$(uname -m)-apple-macos${DEPLOYMENT_TARGET}" \
        "$probe_dir/probe.swift" >/dev/null 2>&1
    local status=$?
    rm -rf "$probe_dir"
    return $status
}

if [ -z "${SDKROOT:-}" ] && ! sdk_can_build_swiftui "$SDK_PATH"; then
    FALLBACK_SDK=""
    while IFS= read -r candidate; do
        if sdk_can_build_swiftui "$candidate"; then
            FALLBACK_SDK="$candidate"
            break
        fi
    done < <(
        # シンボリックリンク（MacOSX.sdk など）は除き、バージョンの新しい順に並べる。
        for sdk in "$(dirname "$SDK_PATH")"/MacOSX[0-9]*.sdk; do
            [ -L "$sdk" ] && continue
            version="$(basename "$sdk" .sdk)"
            echo "${version#MacOSX} $sdk"
        done | sort -rn | cut -d' ' -f2-
    )

    if [ -z "$FALLBACK_SDK" ]; then
        echo "❌ SwiftUI をビルドできる SDK が見つかりません（$SDK_PATH 以外も試しました）" >&2
        exit 1
    fi
    echo "⚠️  既定の SDK ($(basename "$SDK_PATH")) では SwiftUI をビルドできないため、$(basename "$FALLBACK_SDK") を使います"
    SDK_PATH="$FALLBACK_SDK"
fi

# --- ソース収集 -------------------------------------------------------------
SOURCES=()
while IFS= read -r file; do
    SOURCES+=("$file")
done < <(find "$SRC_DIR" -name '*.swift' | sort)

if [ ${#SOURCES[@]} -eq 0 ]; then
    echo "❌ $SRC_DIR に Swift ファイルが見つかりません" >&2
    exit 1
fi

echo "🔨 $APP_NAME をビルド中 (${MODE}, ${ARCHS[*]}, ${#SOURCES[@]} ファイル)"

# --- バンドル構築 -----------------------------------------------------------
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

# .dSYM は -o の隣に生成されるため、いったんバンドル外でリンクしてから
# 実行ファイルだけをバンドルへコピーする。
OBJ_DIR="$BUILD_DIR/intermediates"
rm -rf "$OBJ_DIR"
mkdir -p "$OBJ_DIR"

SLICES=()
for arch in "${ARCHS[@]}"; do
    [ ${#ARCHS[@]} -gt 1 ] && echo "   ↳ ${arch}"
    xcrun swiftc \
        "${SOURCES[@]}" \
        -o "$OBJ_DIR/$APP_NAME-$arch" \
        -sdk "$SDK_PATH" \
        -target "${arch}-apple-macos${DEPLOYMENT_TARGET}" \
        -swift-version 5 \
        -parse-as-library \
        "${OPT_FLAGS[@]}" \
        -framework AppKit \
        -framework SwiftUI \
        -framework ScreenCaptureKit \
        -framework CoreImage \
        -framework CoreMedia \
        -framework AVFoundation \
        -framework IOKit \
        -framework Vision \
        -framework Speech \
        -framework CoreAudio \
        -framework WebKit
    SLICES+=("$OBJ_DIR/$APP_NAME-$arch")
done

if [ ${#SLICES[@]} -gt 1 ]; then
    lipo -create -output "$MACOS_DIR/$APP_NAME" "${SLICES[@]}"
else
    cp "${SLICES[0]}" "$MACOS_DIR/$APP_NAME"
fi

cp "$SRC_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"
cp "$SRC_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"

# --- 話者分離の補助ツール ---------------------------------------------------
# 実行速度が大きく変わるので、デバッグビルドでも常に release でビルドする。
DIARIZER_DIR="$ROOT/tools/KirokuDiarizer"
HELPERS_DIR="$APP_BUNDLE/Contents/Helpers"
DIARIZER_BIN=""
if [ "${KIROKU_SKIP_DIARIZER:-}" = "1" ]; then
    echo "⏭  話者分離の補助ツールはビルドしません（KIROKU_SKIP_DIARIZER=1）"
else
    echo "🔨 話者分離の補助ツール (FluidAudio) をビルド中"
    DIARIZER_SLICES=()
    for arch in "${ARCHS[@]}"; do
        # 1 つのアーキテクチャだけなら既定の場所を使い、前回のビルドを使い回す。
        if [ ${#ARCHS[@]} -gt 1 ]; then
            SWIFTPM_ARGS=(-c release --package-path "$DIARIZER_DIR" --scratch-path "$DIARIZER_DIR/.build/$arch" --triple "${arch}-apple-macosx14.0")
        else
            SWIFTPM_ARGS=(-c release --package-path "$DIARIZER_DIR")
        fi
        LOG="$OBJ_DIR/diarizer-$arch.log"
        if ! swift build "${SWIFTPM_ARGS[@]}" > "$LOG" 2>&1; then
            echo "❌ 話者分離の補助ツールをビルドできませんでした（${LOG}）" >&2
            tail -20 "$LOG" >&2
            echo "   補助ツールなしでビルドするには KIROKU_SKIP_DIARIZER=1 を付けてください" >&2
            exit 1
        fi
        DIARIZER_SLICES+=("$(swift build "${SWIFTPM_ARGS[@]}" --show-bin-path)/kiroku-diarize")
    done
    mkdir -p "$HELPERS_DIR"
    DIARIZER_BIN="$HELPERS_DIR/kiroku-diarize"
    if [ ${#DIARIZER_SLICES[@]} -gt 1 ]; then
        lipo -create -output "$DIARIZER_BIN" "${DIARIZER_SLICES[@]}"
    else
        cp "${DIARIZER_SLICES[0]}" "$DIARIZER_BIN"
    fi
fi

# --- 署名 -------------------------------------------------------------------
if [ "$MODE" = "dist" ]; then
    # 配布物では自己署名 "Kiroku Dev" を使わない（他人の Mac では信頼されず、
    # かえって「壊れている」と判断されることがあるため）。
    if [ -n "${KIROKU_DEVELOPER_ID:-}" ]; then
        echo "🔏 署名 ID: $KIROKU_DEVELOPER_ID (hardened runtime)"
        if [ -n "$DIARIZER_BIN" ]; then
            codesign --force --sign "$KIROKU_DEVELOPER_ID" \
                --options runtime --timestamp "$DIARIZER_BIN"
        fi
        codesign --force --sign "$KIROKU_DEVELOPER_ID" \
            --options runtime --timestamp "$APP_BUNDLE"
    else
        echo "🔏 署名 ID: ad-hoc（未公証。受け取った人は Gatekeeper の解除操作が必要です）"
        [ -n "$DIARIZER_BIN" ] && codesign --force --sign - --timestamp=none "$DIARIZER_BIN" >/dev/null
        codesign --force --sign - --timestamp=none "$APP_BUNDLE" >/dev/null
    fi
else
    # ad-hoc 署名はビルドのたびに署名ハッシュが変わるため、画面収録の権限が
    # 毎回リセットされる。自己署名の証明書 "Kiroku Dev" がキーチェーンにあれば
    # そちらを使い、権限を維持できるようにする (作成: tools/create-signing-identity.sh)。
    # 旧名のころに作った "Shotter Dev" しか無ければ、それを使う（作り直さなくてよい）。
    SIGN_IDENTITY="-"
    IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    if printf '%s' "$IDENTITIES" | grep -q '"Kiroku Dev"'; then
        SIGN_IDENTITY="Kiroku Dev"
        echo "🔏 署名 ID: $SIGN_IDENTITY"
    elif printf '%s' "$IDENTITIES" | grep -q '"Shotter Dev"'; then
        SIGN_IDENTITY="Shotter Dev"
        echo "🔏 署名 ID: ${SIGN_IDENTITY}（旧名の証明書）"
    else
        echo "🔏 署名 ID: ad-hoc (権限を保持したい場合は tools/create-signing-identity.sh を実行)"
    fi
    [ -n "$DIARIZER_BIN" ] && codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$DIARIZER_BIN" >/dev/null
    codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP_BUNDLE" >/dev/null
fi

echo "✅ ビルド成功: $APP_BUNDLE"

# 指定した .app から起動している Kiroku だけを終了させ、終わるまで待つ。
# pkill -x Kiroku だと /Applications 版や別のチェックアウトのビルドなど、
# 動いている Kiroku をすべて巻き込んで落としてしまう (Issue #24)。
# 実行ファイルのフルパスを行頭で照合するので、同じパスを引数に含むシェルなどにも一致しない。
# open で起動したプロセスの引数は NFD (濁点が分かれた形) になるので、NFC と NFD の両方で照合する。
stop_app_at() {
    local exe="$1/Contents/MacOS/$APP_NAME"
    local nfc nfd pattern
    nfc="$(printf '%s' "$exe" | iconv -f UTF-8-MAC -t UTF-8 2>/dev/null || printf '%s' "$exe")"
    nfd="$(printf '%s' "$nfc" | iconv -f UTF-8 -t UTF-8-MAC 2>/dev/null || printf '%s' "$exe")"
    nfc="$(printf '%s' "$nfc" | sed 's/[][\\.*^$+?(){}|]/\\&/g')"
    nfd="$(printf '%s' "$nfd" | sed 's/[][\\.*^$+?(){}|]/\\&/g')"
    pattern="^($nfc|$nfd)( |\$)"
    pkill -f "$pattern" 2>/dev/null || return 0
    for _ in $(seq 1 50); do
        pgrep -f "$pattern" >/dev/null 2>&1 || return 0
        sleep 0.1
    done
}

if [ "$RUN_AFTER_BUILD" = "yes" ]; then
    # このビルドがすでに起動していれば一度終了させる (他の Kiroku には触らない)
    stop_app_at "$APP_BUNDLE"
    open "$APP_BUNDLE"
    echo "🚀 起動しました (メニューバー右側のアイコンを確認してください)"
fi

if [ "$INSTALL_AFTER_BUILD" = "yes" ]; then
    INSTALLED_APP="/Applications/$APP_NAME.app"
    # 置き換える /Applications 版だけを終了させる
    stop_app_at "$INSTALLED_APP"
    rm -rf "$INSTALLED_APP"
    ditto "$APP_BUNDLE" "$INSTALLED_APP"
    echo "📦 /Applications/$APP_NAME.app に入れました（Dock・Launchpad・Spotlight から起動できます）"
    open "$INSTALLED_APP"
    echo "🚀 起動しました (メニューバー右側のアイコンを確認してください)"
fi

[ "$MODE" = "dist" ] || exit 0

# --- 配布用パッケージ -------------------------------------------------------
VERSION="${KIROKU_VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_BUNDLE/Contents/Info.plist")}"
ZIP_PATH="$DIST_DIR/$APP_NAME-$VERSION.zip"

mkdir -p "$DIST_DIR"
rm -f "$ZIP_PATH"

# zip ではなく ditto を使う。バンドルの署名やシンボリックリンクが壊れないため。
ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

if [ -n "${KIROKU_NOTARY_PROFILE:-}" ]; then
    echo "📮 公証に提出中（数分かかります）…"
    xcrun notarytool submit "$ZIP_PATH" \
        --keychain-profile "$KIROKU_NOTARY_PROFILE" \
        --wait

    echo "📎 チケットを添付中…"
    xcrun stapler staple "$APP_BUNDLE"

    # staple 後のバンドルで zip を作り直す（オフラインでも検証が通るように）。
    rm -f "$ZIP_PATH"
    ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

    echo "🔎 Gatekeeper の判定:"
    spctl --assess --type execute --verbose=2 "$APP_BUNDLE" 2>&1 | sed 's/^/   /'
else
    echo "⚠️  公証はスキップしました（KIROKU_NOTARY_PROFILE が未設定）"
fi

echo
echo "📦 配布物: $ZIP_PATH"
echo "   バージョン: $VERSION"
lipo -archs "$MACOS_DIR/$APP_NAME" | sed 's/^/   アーキテクチャ: /'
du -h "$ZIP_PATH" | awk '{print "   サイズ: " $1}'
