# RisingOS-Revived seventeen-qpr2 / Xiaomi emerald — сервер

Форк [RisingOS-Revived/android](https://github.com/RisingOS-Revived/android/tree/seventeen-qpr2)
для Android 17 QPR2 (`android-17.0.0_r2`). Сохраняет платформу RisingOS и добавляет
деревья emerald, ядро GKI 6.12.92, официальные общие MTK-проекты LOS, камеру и
приватный snapshot vendor HyperOS 4.
Файлы платформы не заменены старыми форками emerald-lineage.

## 1. Подготовить окружение

На **выделенном Ubuntu 24.04 x86_64 build server**:

```bash
git clone --depth 1 -b rising-seventeen-qpr2 https://github.com/emeraldhos3/manifest.git emerald-build
cd emerald-build
sudo ./scripts/prepare-server.sh --build-user builder
```

`builder` можно заменить существующим обычным пользователем. Если его нет,
скрипт создаёт пользователя без пароля и без новых SSH/sudo-разрешений. При запуске
через sudo без `--build-user` используется вызывающий пользователь; при прямом
запуске от root — `builder`.

Скрипт сохраняет запрошенную очистку: удаляет CUDA/cuDNN/TensorRT/Nsight, остатки
`/usr/local/cuda*` и CUDA sources/configs, orphan dependencies, apt cache и snapd
с его данными. NVIDIA-драйверы удаляет при отсутствии обнаруженного GPU;
`--keep-nvidia` и `--purge-nvidia` задают поведение явно.

Затем обновляет Ubuntu, устанавливает 51 актуальный пакет, официальный repo
launcher 2.71 с проверкой SHA-256, Git LFS и ccache. Не использует устаревшие
пакеты `libesd0-dev`/`libncurses5` и системный JDK 11: Android 17 берёт JDK из
исходников. При отсутствии Git identity задаёт локальное `emeraldhos3 Builder /
builder@localhost`, сохраняя уже заданную личную identity.

Настройки: `~/.config/emeraldhos3/env.sh`, ccache по умолчанию 50G,
команда синхронизации: `~/.local/bin/evox-sync`. Размер cache меняется флагом
`--ccache-size 100G`. Повторный запуск не дублирует строки профилей.

Готовность или ошибка отмечаются сообщением и терминальным BEL: один сигнал при
успехе, три при ошибке. Нужна поддержка bell в твоём терминале. Лог подготовки —
`/var/log/emeraldhos3/`. Если Ubuntu требует reboot, скрипт сообщает об этом,
но сам сервер не перезагружает. Исходники и сборку этот скрипт не запускает.

План без изменений системы и без sudo:

```bash
./scripts/prepare-server.sh --dry-run --build-user builder
```

[Точная политика очистки и исходные команды](docs/cleanup.md).

## 2. Один раз дать build user доступ к приватному vendor

Доступ нужен **пользователю builder**, а не только root. Если рабочего GitHub SSH
ключа ещё нет, под этим пользователем можно создать отдельный ключ:

```bash
sudo -iu builder
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519 -C "emerald build server"
cat ~/.ssh/id_ed25519.pub
```

Публичный ключ добавляется как **read-only Deploy key** в
`emeraldhos3/vendor_xiaomi_emerald → Settings → Deploy keys`. Приватный ключ остаётся
на сервере. Не перезаписывай существующий ключ: при его наличии используй его
или отдельный файл с соответствующей настройкой SSH.

Один раз выполни `ssh -T git@github.com`, проверив fingerprint GitHub по
[официальной странице](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints).
Сообщение GitHub «successfully authenticated, but ... no shell access» нормально;
эта команда может вернуть код 1 при успешной аутентификации. Скрипт не отключает
проверку host key и не создаёт/публикует ключи автоматически.

## 3. Синхронизировать исходники

От сборочного пользователя:

```bash
evox-sync --checkout "$HOME/evox"
```

Или из клона manifest: `./scripts/sync-sources.sh --checkout "$HOME/evox"`.
По умолчанию используется именно `emeraldhos3/manifest`, ветка `rising-seventeen-qpr2` — отдельный
local manifest скачивать не требуется.

Скрипт:

- сначала проверяет read-доступ к приватному vendor;
- проверяет место, case-sensitive FS и конфликтующие старые local manifests;
- выполняет `repo init --git-lfs --depth=1` и `repo sync`, ограничивая параллелизм
  CPU/RAM и одним checkout worker; `--jobs N` задаёт свой предел;
- проверяет vendor через `verify.sh` и сохраняет полный снимок ревизий в
  `.repo/emerald-manifest.lock.xml`;
- сообщает результат и подаёт терминальный сигнал. Лог —
  `~/.local/state/emeraldhos3/` (либо `$XDG_STATE_HOME/emeraldhos3/`).

При ошибке возвращает ненулевой код и не пишет «ГОТОВО». Повторный запуск
продолжает обычную синхронизацию; `--force-sync`, `--force-checkout`, reset/clean
не применяются. `--full-history` убирает `--depth=1` при init, но не обещает
автоматически развернуть историю уже существующих shallow-проектов.

Для нового checkout по умолчанию проверяется 200 GiB свободного места, для
повторного sync — 20 GiB; `--min-free-gib N` меняет порог. Это порог sync, не оценка
места под готовую сборку: под Android source + out + ccache закладывай значительно
больше места. Wiki указывает 64 GiB RAM / 12 CPU как ориентир для сборки; sync не
означает, что этих ресурсов достаточно для конкретной конфигурации cnb.

План без скачивания:

```bash
evox-sync --dry-run --checkout "$HOME/evox"
```

### Если исходники уже были синхронизированы

Проверь старые `.repo/local_manifests/*.xml`: наш основной manifest уже включает
пять проектов из прежнего `emerald-cnb.xml`. Старые дубли скрипт покажет и оставит
нетронутыми; после проверки перенеси их за пределы `local_manifests`.
Для checkout с другим manifest URL после проверки изменений используй
`evox-sync --switch-manifest --checkout ...`. Флаг меняет источник manifest,
не даёт разрешения затирать локальные файлы проектов.

## 4. Сборка — отдельный ручной шаг

Только на сервере, после успешного sync:

```bash
cd "$HOME/evox"
source "$HOME/.config/emeraldhos3/env.sh"
source build/envsetup.sh
riseup emerald userdebug
rise b
```

Команды `riseup` / `rise b` взяты из README ветки `seventeen-qpr2`
[RisingOS-Revived/android](https://github.com/RisingOS-Revived/android/tree/seventeen-qpr2).
Имена `lineage_*` и путь `vendor/lineage` используются самой RisingOS.

Скрипты не запускают envsetup/lunch/Soong/компиляцию. Они не генерируют и не
подменяют ROM signing keys; для Unofficial подключение private keys в текущей
EvoX optional. Создание своих release keys — отдельный шаг перед распространением
ROM; ключи нельзя коммитить в этот публичный manifest.

## Статус интеграции и замены проектов

Список наших добавлений — [snippets/emerald.xml](snippets/emerald.xml). Приватный
vendor закреплён на проверенном payload-коммите 308; stock на сервер не скачивается.
Публичное дерево устройства берётся из `evox-cnb-q2`, чтобы получать его исправления.

Платформенные проекты остаются RisingOS; device/xiaomi/emerald/build/apply-patches.sh применяет
проверяемые исходные патчи build/make и LightsService. Вибрация, audio/light ABI,
Wi-Fi и vendor-зависимости подготовлены в дереве, но требуют новой серверной
сборки и проверки на устройстве. Все 23 старых форка автоматически не импортируются.
Если конкретный проект требует правки, его настоящий fork с изменением добавляется
в manifest вместо исходного project; одинаковые пути не дублируются.

[Аппаратный аудит](https://github.com/emeraldhos3/device_xiaomi_emerald/blob/evox-cnb-q2/ADB-READINESS-AUDIT.md)
и [TODO](https://github.com/emeraldhos3/device_xiaomi_emerald/blob/evox-cnb-q2/TODO-EVOX.md)
сохраняют границы проверки. Скрипты подготовлены и протестированы с mock-командами;
реальная установка Ubuntu, полный Android sync и ROM build на локальном ПК не выполнялись.

## Проверки скриптов

```bash
python3 -m unittest discover -s tests -v
python3 tests/check_manifest.py
```

Тесты подменяют apt/Git/repo; ничего не удаляют и не синхронизируют платформу.
Пакеты сверены с официальными main/universe индексами Ubuntu Noble amd64.
Bootstrap repo закреплён на upstream commit и SHA-256 в prepare-server.sh.

Источники: [EvoX lunch](https://wiki.evolution-x.org/en/lunch),
[Build Environment](https://wiki.evolution-x.org/setting-up-env),
[Onboarding](https://wiki.evolution-x.org/onboarding),
[upstream cnb README](https://github.com/Evolution-X/manifest/tree/cnb),
[AOSP prerequisites](https://source.android.com/docs/setup/start/requirements).

### Ядро и временный логгер

Kernel pin `84b9d37` содержит сертифицированный GKI 6.12.38-android16-5 и
соответствующие подписанные system_dlkm-модули из build 16966449. Проверка входов:
`python3 device/xiaomi/emerald-kernel/verify-gki.py`.
В debug-сборку включён временный bootlog из device tree; его не требуется
возвращать поверх ZIP. Загрузка нового ядра ещё не проверена на устройстве.
