#!/bin/bash
# Build and validate one committed macOS release without installing or launching it.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "$*" >&2; exit 1; }
hash_file() { shasum -a 256 "$1" | awk '{print $1}'; }

commit=$(git rev-parse HEAD)
changes=$(git status --porcelain --untracked-files=all)
[[ -z "$changes" ]] || fail "Packaging requires a clean checkout."
version=$(xcodebuild -project PhotoSync.xcodeproj -target PhotoSync -configuration Release \
    -showBuildSettings -json | /usr/bin/jq -er '.[0].buildSettings.MARKETING_VERSION')
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Invalid release version: $version"

root="$PWD/outputs/releases"
release="$root/$version"
lock="$root/.$version.lock"
mkdir -p "$root" work
[[ ! -e "$release" && ! -L "$release" ]] || fail "Release already exists: $release"
mkdir "$lock" || fail "Release locked: $lock"
trap 'rmdir "$lock"' EXIT

work=$(mktemp -d "$PWD/work/release-$version.XXXXXXXX")
src="$work/source"
out="$work/package"
mkdir "$src" "$out" "$work/image"
echo "Build evidence: $work"
git archive --format=tar --output="$work/source.tar" "$commit"
tar -xf "$work/source.tar" -C "$src"
model=Sources/PhotoSyncCore/Resources/AdvancedDedup
weights="$model/SSCDLarge.mlpackage/Data/com.apple.CoreML/weights/weight.bin"
oid=$(git show "$commit:$weights" | awk -F: '/^oid sha256:/ {print $2}')
[[ "$(hash_file "$src/$weights")" == "$oid" ]] || fail "Check Git LFS model weights."

(
    cd "$src"
    echo "Testing $commit"
    xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync -configuration Debug \
        -destination 'platform=macOS' -derivedDataPath "$work/Tests" \
        -resultBundlePath "$work/Tests.xcresult" test > "$work/tests.log" 2>&1
    xcrun xcresulttool get test-results summary --path "$work/Tests.xcresult" > "$out/tests.json"
    /usr/bin/jq -e '.result == "Passed" and .totalTestCount > 0 and .failedTests == 0
        and .skippedTests == 0 and .passedTests == .totalTestCount' "$out/tests.json" >/dev/null \
        || fail "Incomplete or unsuccessful test run. See $work/tests.log"
    echo "Building Universal PhotosYNC $version"
    xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync -configuration Release \
        -destination 'generic/platform=macOS' -derivedDataPath "$work/Release" \
        ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO build > "$work/build.log" 2>&1
)

app="$out/PhotosYNC.app"
ditto "$work/Release/Build/Products/Release/PhotosYNC.app" "$app"
plist="$app/Contents/Info.plist"
resources="$app/Contents/Resources"
binary="$app/Contents/MacOS/PhotosYNC"
[[ "$(plutil -extract CFBundleShortVersionString raw "$plist")" == "$version" ]]
build=$(plutil -extract CFBundleVersion raw "$plist")
[[ "$(plutil -extract LSUIElement raw "$plist")" == true ]]
[[ -n "$(plutil -extract NSPhotoLibraryUsageDescription raw "$plist")" ]]
lipo "$binary" -verify_arch arm64
lipo "$binary" -verify_arch x86_64
cmp "$src/Sources/Sync/Schema.sql" "$resources/Schema.sql"
cmp "$src/$model/LICENSE-SSCD.txt" "$resources/LICENSE-SSCD.txt"
cmp "$src/$weights" "$resources/SSCDLarge.mlmodelc/weights/weight.bin"
[[ -s "$resources/Assets.car" && -s "$resources/PhotosYNC.icns" ]]
codesign --force --sign - --timestamp=none "$app"
codesign --verify --deep --strict --all-architectures "$app"

ditto "$app" "$work/image/PhotosYNC.app"
ln -s /Applications "$work/image/Applications"
hdiutil create -volname "PhotosYNC $version" -fs HFS+ -format UDZO \
    -srcfolder "$work/image" "$out/PhotosYNC.dmg"
hdiutil verify "$out/PhotosYNC.dmg"
(
    cd "$out"
    {
        echo "source_commit=$commit"
        echo "source_archive_sha256=$(hash_file "$work/source.tar")"
        echo "version=$version"
        echo "build=$build"
        echo "architectures=$(lipo -archs "$binary")"
        echo "signing=ad-hoc"
        echo "model_sha256=$oid"
        echo "test_count=$(/usr/bin/jq -r .passedTests tests.json)"
        echo "test_report_sha256=$(hash_file tests.json)"
        echo "executable_sha256=$(hash_file "$binary")"
        echo "dmg_sha256=$(hash_file PhotosYNC.dmg)"
        xcodebuild -version
    } > PhotosYNC.provenance
    find . -type f ! -name SHA256SUMS -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 > SHA256SUMS
    shasum -a 256 -c SHA256SUMS > "$work/checksums.log"
)
[[ "$(git rev-parse HEAD)" == "$commit" ]] || fail "Checkout changed during packaging."
# Fail even if the destination appears between the initial check and publication.
xcrun swift -e '
    import Darwin
    if renamex_np(CommandLine.arguments[1], CommandLine.arguments[2], UInt32(RENAME_EXCL)) != 0 {
        perror("Publish release")
        exit(1)
    }
' "$out" "$release"
echo "Packaged $release"
