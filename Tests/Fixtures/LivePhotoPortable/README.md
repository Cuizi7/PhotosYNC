# Portable Live Photo fixtures

The [manifest](manifest.json) describes the frozen 16 × 16 color blocks, synthetic metadata and a 440 Hz test tone. The media is dedicated to the public domain under CC0 1.0. No personal photos, audio or location data are present.

[MediaTests](../../SyncTests/MediaTests.swift) checks the actual HEIC, JPEG and MOV metadata, corrupt files, timing markers and durations. [LivePhotoTests](../../SyncTests/LivePhotoTests.swift) exercises replacement with an isolated simulated library. Do not regenerate these files as part of validation. The original generator is preserved in Git at `4d45f85`.
