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
  * `-Mode Auto | Policy | Service | Both` — режим работы (`Auto` сначала проверяет эффективность Policy на `Pro/Enterprise` и при необходимости запускает нативную службу `LegionPowerGuard`).

### Linux
```sh
sudo sh ./install.sh
sh ./install.sh --status
sudo sh ./install.sh --min-pct 80
sudo sh ./install.sh --min-khz 2560000
sudo sh ./install.sh --uninstall
```

---

## Как это работает

Полная защита состоит из двух уровней:

1. **BIOS / NVRAM (`Global C-state Control = Disabled`)** — отключает глубокий сон `C3/CC6` в прошивке материнской платы. Сохраняется при переустановке Windows и Linux, но может сброситься при обновлении или сбросе BIOS.
2. **Уровень ОС (этот репозиторий):**
   * **Windows:**
     * На `Pro / Enterprise / Education` сначала проверяется политика `HKLM\SOFTWARE\Policies\Microsoft\Power\PowerSettings\893dee8e-2bef-41e0-89c6-b55d0929964c`.
     * Если политика не блокирует понижение `PROCTHROTTLEMIN` (на Windows 11 Pro Build 26300 политика не блокирует `powercfg`) или установлена редакция `Home`, скрипт **локально компилирует** мини-службу из открытого [windows/LegionPowerGuard.cs](windows/LegionPowerGuard.cs) с помощью встроенного `csc.exe` (.NET Framework 4.x) — без готовых `.exe` и предупреждений SmartScreen.
     * Служба `LegionPowerGuard` работает без поллинга (**0% CPU в простое**): подписывается на Win32 `PowerSettingRegisterNotification`, `RegNotifyChangeKeyValue` (ветка схем питания) и события пробуждения/питания, мгновенно возвращая `PROCTHROTTLEMIN >= 80%` при любом сбросе (`Fn+Q`, Lenovo Vantage, `powercfg`, драйвер AMD).
   * **Linux:**
     * Чистый POSIX `sh` скрипт без зависимостей от `bash`/`python`/`systemd`.
     * Ставит `/usr/local/sbin/legion-power-floor`, `udev`-правило `99-legion-power-floor.rules` (реакция на старт CPU и переключение AC/батареи) и хук под обнаруженную init-систему + обработчик выхода из сна.
     * Удерживает `scaling_min_freq >= 80%` от базовой частоты (~`2560 MHz` для Ryzen 7 6800H) для всех потоков.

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
