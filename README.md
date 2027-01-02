# RisingOS-Revived seventeen-qpr2 / Xiaomi emerald

Форк [RisingOS-Revived/android](https://github.com/RisingOS-Revived/android/tree/seventeen-qpr2) (Android 17 QPR2 / `android-17.0.0_r2`).
Добавления для `emerald` собраны в [snippets/emerald.xml](snippets/emerald.xml): дерево устройства, ядро GKI 6.12.92, приватный vendor HyperOS 4, Xiaomi Camera и общие MTK-проекты.

## Инициализация и синхронизация

> Перед `sync` нужен read-only SSH deploy key с доступом к приватному `emeraldhos3/vendor_xiaomi_emerald`.

```bash
repo init -u https://github.com/emeraldhos3/manifest -b rising-seventeen-qpr2 --git-lfs
repo sync -c --no-clone-bundle --optimized-fetch --prune --force-sync -j$(nproc --all)
```

Если нужен скрипт подготовки выделенного Ubuntu 24.04 сервера и обёртка синхронизации:

```bash
git clone --depth 1 -b rising-seventeen-qpr2 https://github.com/emeraldhos3/manifest.git emerald-build
cd emerald-build
sudo ./scripts/prepare-server.sh --build-user builder
./scripts/sync-sources.sh --checkout "$HOME/rising"   # флаги: --branch, --force-sync, --dry-run
```

Подробности очистки окружения — в [docs/cleanup.md](docs/cleanup.md).

## Сборка

```bash
. build/envsetup.sh
riseup emerald userdebug
rise b
```

- `rise fb` — fastboot update package; `gk -s` — подпись release-ключами; `rise sb` — полностью подписанный OTA.
- GMS-флаги из upstream [README.mkdn](README.mkdn): `WITH_GMS=true/false`, `TARGET_USES_PICO_GAPPS=true`, `WITH_MICROG=true`.
- Справка по командам: `rise help`.

## Проверки

```bash
python3 tests/check_manifest.py
python3 -m unittest discover -s tests -v
```
