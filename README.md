# RisingOS-Revived seventeen-qpr2 / Xiaomi emerald

Fork of [RisingOS-Revived/android](https://github.com/RisingOS-Revived/android/tree/seventeen-qpr2) (Android 17 QPR2 / `android-17.0.0_r2`).
Additions for `emerald` live in [snippets/emerald.xml](snippets/emerald.xml): device tree, GKI 6.12.92 kernel (with patched `hq_pd_adapter.ko`), private HyperOS 4 vendor, Xiaomi Camera, and shared MTK projects.

## Getting Started

> A read-only SSH deploy key with access to the private `emeraldhos3/vendor_xiaomi_emerald` repo is required before syncing.

```bash
repo init -u https://github.com/emeraldhos3/manifest -b rising-seventeen-qpr2 --git-lfs
repo sync -c --no-clone-bundle --optimized-fetch --prune --force-sync -j$(nproc --all)
```

Optional server setup and sync wrapper for a dedicated Ubuntu 24.04 host:

```bash
git clone --depth 1 -b rising-seventeen-qpr2 https://github.com/emeraldhos3/manifest.git emerald-build
cd emerald-build
sudo ./scripts/prepare-server.sh --build-user builder
./scripts/sync-sources.sh --checkout "$HOME/rising"   # flags: --branch, --force-sync, --dry-run
```

See [docs/cleanup.md](docs/cleanup.md) for environment cleanup details.

## Building

```bash
. build/envsetup.sh
riseup emerald userdebug
rise b
```

- `rise fb` — fastboot update package; `gk -s` — sign with release keys; `rise sb` — fully signed OTA.
- GMS flags from upstream [README.mkdn](README.mkdn): `WITH_GMS=true/false`, `TARGET_USES_PICO_GAPPS=true`, `WITH_MICROG=true`.
- Command reference: `rise help`.

## Verification

```bash
python3 tests/check_manifest.py
python3 -m unittest discover -s tests -v
```
