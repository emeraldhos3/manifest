# Очистка перед подготовкой сервера

Ниже сохранены запрошенные команды. `prepare-server.sh` выполняет эти операции
по умолчанию на Ubuntu 24.04; NVIDIA-драйверы — автоматически при отсутствии
обнаруженного NVIDIA PCI/device GPU либо явно с `--purge-nvidia`.

## 1. Пакеты CUDA и драйверы

```bash
sudo apt-get --purge remove -y "*cuda*" "*cublas*" "*cufft*" "*cufile*" "*curand*" "*cusolver*" "*cusparse*" "*gds-tools*" "*npp*" "*nvjpeg*" "nsight*" "*nvvm*" "*cudnn*" "*tensorrt*"
```

Если GPU нет или драйверы не нужны:

```bash
sudo apt-get --purge remove -y "*nvidia*"
```

В скрипте quoted patterns сначала сопоставляются с dpkg-пакетами в состояниях
installed/config-files. Apt получает существующие имена, включая multiarch:
отсутствие одного из семейств не приводит к «Unable to locate package».
`--keep-nvidia` отключает отдельную операцию purge по `*nvidia*`.

## 2. Остатки в /usr/local и системных каталогах

```bash
sudo rm -rf /usr/local/cuda*
sudo rm -f /etc/ld.so.conf.d/cuda*.conf /etc/apt/sources.list.d/cuda*.list
sudo ldconfig
```

Скрипт также учитывает новый формат `cuda*.sources`. При отсутствии файлов
nullglob не оставляет буквальный `*` в аргументах rm.

## 3. Осиротевшие зависимости и apt cache

```bash
sudo apt autoremove --purge -y && sudo apt clean
```

В автоматическом скрипте используется apt-get; очистка выполняется и после
установки/обновления пакетов.

## 4. Snapd

```bash
sudo systemctl stop snapd.service snapd.socket
sudo apt purge -y snapd
sudo rm -rf ~/snap /snap /var/snap /var/lib/snapd
```

Скрипт допускает уже отсутствующие unit/package, удаляет snap-данные вызывающего
и сборочного пользователей, а оставшиеся snap squashfs-mounts сначала снимает
обычным umount. Другие mountpoints не снимает, force/lazy umount не использует.

Это очистка выделенного build server: установленные snap-приложения и их данные
также удаляются. На локальном рабочем ПК скрипт подготовки не запускался.
