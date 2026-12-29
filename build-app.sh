#!/bin/zsh
# 配布用アプリを .build/app に作る。使い方: zsh build-app.sh 0.1.0
# SPARKLE_FEED_URL と SPARKLE_PUBLIC_ED_KEY の両方があるときだけ、アップデート確認が有効になる。
set -eu
cd -- "${0:A:h}"
name="Lexvire"
identifier="com.sakana.lexvire"
target=14.0
version=${1:?バージョンを X.Y.Z で指定する}
feed=${SPARKLE_FEED_URL:-}
key=${SPARKLE_PUBLIC_ED_KEY:-}

[[ $version =~ '^([0-9]+)\.([0-9]{1,2})\.([0-9]{1,2})$' ]] || { print -u2 "バージョンは X.Y.Z（Y と Z は99まで）: $version"; exit 1; }
# Sparkleが新旧の比較に使うのはこの番号だけなので、必ずバージョンから導く。
build=$((10#$match[1] * 10000 + 10#$match[2] * 100 + 10#$match[3]))
[[ -n $feed && -n $key || -z $feed && -z $key ]] || { print -u2 "SPARKLE_FEED_URL と SPARKLE_PUBLIC_ED_KEY は両方必要"; exit 1; }

zsh build-zenz.sh $target
sparkle=.build/sparkle
if [[ ! -d $sparkle/Sparkle.xcframework ]]; then
    mkdir -p $sparkle
    curl -fL https://github.com/sparkle-project/Sparkle/releases/download/2.10.0/Sparkle-for-Swift-Package-Manager.zip -o $sparkle.zip
    print -r -- "17e28312b8e18ab7cdbbe09a6fb28cc55a5479ec6c371dbc07cdecd2a14fd959  $sparkle.zip" | shasum -a 256 -c - >/dev/null
    ditto -x -k $sparkle.zip $sparkle
fi
frameworks=$sparkle/Sparkle.xcframework/macos-arm64_x86_64
llama=(.build/zenz/llama.cpp-*(/))

app=.build/app/$name.app
rm -rf $app
mkdir -p $app/Contents/{MacOS,Frameworks,Resources}
libraries=(${(f)"$(find .build/zenz/build-macos$target -name '*.a')"})
xcrun swiftc -swift-version 6 -Osize -wmo -target arm64-apple-macos$target -Xlinker -dead_strip -Xlinker -S -Xlinker -x \
    -parse-as-library -import-objc-header $llama[1]/include/llama.h -Xcc -I$llama[1]/ggml/include \
    -F $frameworks -framework Sparkle -framework ServiceManagement -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    App.swift Exclusions.swift Assistant.swift CandidateList.swift Overlay.swift AcceptKey.swift KeyHold.swift Typing.swift Romaji.swift Correction.swift Refusals.swift WordFiles.swift WordFilesView.swift ModelFile.swift NameList.swift Zenz.swift Engine.swift $libraries \
    -lc++ -framework Accelerate -framework Metal -framework MetalKit -framework Foundation -o $app/Contents/MacOS/$name
cp .build/zenz/build-macos$target/default.metallib .build/zenz/build-macos$target/bin/ggml-tensor.metallib $app/Contents/Resources/
ditto --arch arm64 $frameworks/Sparkle.framework $app/Contents/Frameworks/Sparkle.framework
rm -rf $app/Contents/Frameworks/Sparkle.framework/{,Versions/B/}{Headers,PrivateHeaders,Modules}
{
    print "変換モデル: zenz-v3.2-small（Miwa-Keita、CC BY-SA 4.0）\n初回に https://huggingface.co/Miwa-Keita/zenz-v3.2-small-gguf から取得します。\n\n固有名詞の辞書（選んだときだけ https://github.com/utuhiro78 から取得）\n人名: mozcdic-ut-personal-names（Apache License 2.0）\n地名: mozcdic-ut-place-names（日本郵便の郵便番号データ、パブリックドメイン）\n会社名・作品名など: mozcdic-ut-sudachidict（SudachiDict、Apache License 2.0）\nWikipedia: mozcdic-ut-jawiki（CC BY-SA）\n\n--- llama.cpp ---"
    cat $llama[1]/LICENSE
    print "\n--- Sparkle ---"
    cat $sparkle/LICENSE
} > $app/Contents/Resources/Credits.txt

plist=$app/Contents/Info.plist
plutil -create xml1 $plist
set_value() { plutil -insert $1 -$2 "$3" $plist; }
set_value CFBundleName string $name
set_value CFBundleExecutable string $name
set_value CFBundleIdentifier string $identifier
set_value CFBundlePackageType string APPL
set_value CFBundleShortVersionString string $version
set_value CFBundleVersion string $build
set_value CFBundleDevelopmentRegion string ja
set_value CFBundleLocalizations json '["ja"]'
set_value LSMinimumSystemVersion string $target
set_value NSHighResolutionCapable bool true
# Dockにもメニューバーにも出さず、裏で動かす。
set_value LSUIElement bool true
if [[ -n $feed ]]; then
    set_value SUFeedURL string $feed
    set_value SUPublicEDKey string $key
    set_value SUEnableAutomaticChecks bool true
    set_value SUAutomaticallyUpdate bool true
fi

# 署名が毎回変わると、macOSはアクセシビリティの許可を取り消す。local-signing.sh の証明書があれば使う。
signing=~/Library/Application\ Support/com.sakana.lexvire-signing
if [[ -z ${CODESIGN_IDENTITY:-} && -f $signing/signing.keychain-db ]]; then
    security unlock-keychain -p "$(<$signing/password)" $signing/signing.keychain-db
    codesign --force --deep --keychain $signing/signing.keychain-db --sign "Lexvire Local Signing" $app
else
    codesign --force --deep --sign "${CODESIGN_IDENTITY:--}" $app
fi
codesign --verify --deep --strict $app
print "$app ($version, build $build, アップデート$([[ -n $feed ]] && print 有効 || print 未設定))"
