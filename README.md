# Legion 6800H Stability Guard (Windows + Linux)

Набор без единого готового бинарника (**zero-binary**) для стабилизации ноутбуков на AMD Ryzen 7 6800H (включая Lenovo Legion 5 Pro 16ARH7H), у которых конкретное ядро теряет стабильность на сверхнизковольтных P-states / глубоких C-states (`CC6`) в простое.

Сохраняет **все 8 ядер / 16 потоков и турбобуст** без потери производительности.

---

## Быстрая установка одной командой

### Windows 10 / 11 (PowerShell от администратора)

Установка (скачивает только текстовые исходники в `C:\LegionStability\`, локально компилирует службу встроенным `csc.exe` и сразу проверяет результат):
```powershell
irm https://raw.githubusercontent.com/bekxkan/legion-6800h-stability/main/windows/install.ps1 | iex
```

Проверка состояния и C-states:
```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/bekxkan/legion-6800h-stability/main/windows/install.ps1))) -Status
```
*(или после установки: `C:\LegionStability\Check_Status.bat`)*

Удаление:
```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/bekxkan/legion-6800h-stability/main/windows/install.ps1))) -Uninstall
```
*(или `C:\LegionStability\Uninstall_Windows.bat`)*

### Linux (любой дистрибутив — `systemd`, `OpenRC`, `runit`, `SysV`)

Установка:
```sh
curl -fsSL https://raw.githubusercontent.com/bekxkan/legion-6800h-stability/main/linux/install.sh | sudo sh
```
*(без `curl`: `wget -qO- https://raw.githubusercontent.com/bekxkan/legion-6800h-stability/main/linux/install.sh | sudo sh`)*

Проверка состояния и C-states BIOS:
```sh
curl -fsSL https://raw.githubusercontent.com/bekxkan/legion-6800h-stability/main/linux/install.sh | sh -s -- --status
```

Удаление:
```sh
curl -fsSL https://raw.githubusercontent.com/bekxkan/legion-6800h-stability/main/linux/install.sh | sudo sh -s -- --uninstall
```

---

## Офлайн-установка из локальной папки / клона репозитория

### Windows
* Двойной клик по [`install.bat`](install.bat) (сам запросит права администратора), **либо** в PowerShell от администратора:
  ```powershell
  powershell -ExecutionPolicy Bypass -File .\windows\install.ps1
  ```
* Дополнительные параметры `windows\install.ps1`:
  * `-MinPercent 80` — минимальный порог состояния процессора в процентах (`50..100`).
  * `-Mode Auto | Policy | Service | Both` — режим работы (`Auto` при активной защите Modern Standby ставит нативную службу `LegionPowerGuard`, поскольку Policy не защищает `STANDBYIDLE`/`VIDEOIDLE`/`CPMINCORES`).
  * `-NoSleepGuard` — отключить защиту от S0 Modern Standby (оставляет только `PROCTHROTTLEMIN` и `CPMINCORES`).

### Linux
```sh
sudo sh ./install.sh
sh ./install.sh --status
sudo sh ./install.sh --min-pct 80
sudo sh ./install.sh --min-khz 2560000
sudo sh ./install.sh --offline-core 3 --no-sleep-guard   # опционально: отключить Core 3 и разрешить s2idle
sudo sh ./install.sh --uninstall
```

---

## Как это работает

Полная защита состоит из двух уровней:

1. **BIOS / NVRAM (`Global C-state Control = Disabled`)** — отключает глубокий сон `C3/CC6` в прошивке материнской платы. Сохраняется при переустановке Windows и Linux, но может сброситься при обновлении или сбросе BIOS.
2. **Уровень ОС (этот репозиторий):**
   * **Windows:**
     * На `Pro / Enterprise / Education` при `-NoSleepGuard` сначала проверяется политика `HKLM\SOFTWARE\Policies\Microsoft\Power\PowerSettings\893dee8e-2bef-41e0-89c6-b55d0929964c`.
     * По умолчанию (и на `Home`, или если политика не блокирует понижение `PROCTHROTTLEMIN`) скрипт **локально компилирует** мини-службу из открытого [windows/LegionPowerGuard.cs](windows/LegionPowerGuard.cs) с помощью встроенного `csc.exe` (.NET Framework 4.x) — без готовых `.exe` и предупреждений SmartScreen.
     * Служба `LegionPowerGuard` работает без поллинга (**0% CPU в простое**): подписывается на Win32 `PowerSettingRegisterNotification` (включая `POWER_SAVING_STATUS`), `RegNotifyChangeKeyValue` (ветка схем питания) и события пробуждения/питания, мгновенно удерживая на всех схемах питания (от сети и батареи) **и** в скрытых overlay-схемах Windows 11 (`Power Mode`):
       * `PROCTHROTTLEMIN >= 80%` (`PROCTHROTTLEMIN1/2` если присутствуют) — минимальное состояние процессора;
       * `CPMINCORES = 100%` — запрет парковки ядер (на AC и DC);
       * **Отключение автоматического Energy Saver и защиту Power Mode overlays** (при заряде <= 30% Windows включает `Energy Saver` → overlay `961cc777-2547-4f9d-8174-7d86181b8a7a` со встроенным `PROCTHROTTLEMIN=5%` и `CPMINCORES=25%`, который перекрывает схему Balanced и роняет частоту Core 3 до ~43%): выставляет `ESBATTTHRESHOLD=0`, `ESPOLICY=0`, а также патчит `PROCTHROTTLEMIN >= 80%` и `CPMINCORES = 100%` в overlay-схемах `961cc777-...`, `ded574b5-...` и `3af9b8d9-...`;
       * **Блокировку S0 Modern Standby** (именно уход в S0 Modern Standby на батарее обходил `PROCTHROTTLEMIN=80%` и вызывал BSOD `0xA` на Core 3): `STANDBYIDLE=0`, `UNATTENDSLEEP=0`, `ALLOWSTANDBY=0`, `VIDEOIDLE=0`, `VIDEOCONLOCK=0`, переназначение действий «Сон» для кнопок/крышки/меню на «Гибернацию» (сохраняя `LIDACTION=Do Nothing` и `Shut Down` нетронутыми), скрытие пункта «Сон» в меню «Пуск», включение гибернации и безопасный порог критического разряда батареи (`BATLEVELCRIT DC = 7%` → Hibernate).
     * > **Почему не используется `PlatformAoAcOverride=0`?** Принудительное отключение S0 на уровне ACPI на S0-only прошивке Lenovo Legion ранее приводило к чёрным экранам; вместо этого используются штатные настройки `powrprof.dll` / `powercfg` и гибернация.
   * **Linux:**
     * Чистый POSIX `sh` скрипт без зависимостей от `bash`/`python`/`systemd`.
     * Ставит `/usr/local/sbin/legion-power-floor`, `udev`-правило `99-legion-power-floor.rules` (реакция на старт CPU и переключение AC/батареи) и хук под обнаруженную init-систему + обработчик выхода из сна.
     * Удерживает `scaling_min_freq >= 80%` от базовой частоты (~`2560 MHz` для Ryzen 7 6800H) для всех потоков.
     * **По умолчанию блокирует `s2idle` (S0ix)** через drop-in файлы `/etc/systemd/sleep.conf.d/99-legion-no-s2idle.conf` и `/etc/systemd/logind.conf.d/99-legion-no-s2idle.conf` (и `/etc/elogind/sleep.conf.d/...` при наличии `elogind`), оставляя гибернацию включённой; отключается флагом `--no-sleep-guard`.
     * Опционально поддерживает `--offline-core <N>` (например, `--offline-core 3` — отключает `cpu6`/`cpu7` на старте и после сна, полностью убирая сбои даже с `s2idle`; в этом случае можно передать `--no-sleep-guard`). `--uninstall` автоматически возвращает ядро в онлайн и удаляет drop-in файлы.

---

## Напоминание по BIOS (Lenovo Legion `F2`)

Для максимальной стабильности рекомендуется в обычном меню BIOS (`F2`) выставить:
1. **`Secure Boot`** → **`Enabled`**
2. **`UEFI Firmware Capsule Updates`** → **`Disabled`** (чтобы Windows Update не обновил BIOS и не сбросил скрытую настройку `Global C-state Control = Disabled`).

Если BIOS когда-либо был сброшен до заводских и в статусе снова появились глубокие C-states (`C2`/`C3`), нужно временно отключить `Secure Boot`, загрузиться с флешки `Smokeless_UMAF` (`F12`), выставить `Device Manager → AMD CBS → CPU Common Options → Global C-state Control = Disabled`, сохранить и снова включить `Secure Boot`.

---

## Quickstart (English)

Zero-binary mitigation for AMD Ryzen 7 6800H laptops experiencing low-voltage / deep idle (`CC6`) instability. Preserves all 8 cores / 16 threads and Boost clocks.

- **Windows (Admin PowerShell):** `irm https://raw.githubusercontent.com/bekxkan/legion-6800h-stability/main/windows/install.ps1 | iex`
- **Linux:** `curl -fsSL https://raw.githubusercontent.com/bekxkan/legion-6800h-stability/main/linux/install.sh | sudo sh`
