#!/bin/bash
# Default is database-only. --catalog-only reads Photos metadata, never source media.
set -euo pipefail
umask 077
repo="$(cd "$(dirname "$0")/../.." && pwd -P)"
mkdir -p "$repo/work"
build="$(mktemp -d "$repo/work/migrate.XXXXXXXX")"
app="$build/PhotosYNC Migration.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$repo/Tools/Migrate/Info.plist" "$app/Contents/"
cp "$repo/Sources/Sync/Schema.sql" "$app/Contents/Resources/"
export PHOTOSYNC_MIGRATION_MODEL="$repo/Sources/PhotoSyncCore/Resources/AdvancedDedup/SSCDLarge.mlpackage"
xcrun swiftc -swift-version 5 -parse-as-library -O -module-cache-path "$repo/work/MigrationModules" \
    "$repo"/Sources/Sync/*.swift "$repo/Sources/Mac/PhotoKitLibrary.swift" \
    "$repo"/Tools/Migrate/Core/*.swift "$repo/Tools/Migrate/Main.swift" -o "$app/Contents/MacOS/Migrate"
codesign --force --sign - --timestamp=none "$app"
exec "$app/Contents/MacOS/Migrate" "$@"
