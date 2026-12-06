# NV Vibrance Monitor (`autoVibrance-Nvidia`)

A lightweight Windows system tray utility that automatically boosts **NVIDIA Digital Vibrance** whenever specified games or applications are running (each with its own `0-100%` level), and restores your driver's stock (default) vibrance level as soon as they close. It can also disable any CPU cores and set the process priority for chosen apps while they run.

---

## Features

- **Automatic Vibrance Switching:** Polls running processes every 2 seconds and switches Digital Vibrance between the running app's vibrance level (`100%` by default) and stock.
- **Per-App Vibrance Toggle:** Each app in the list has its own **Vibrance** checkbox, so you can keep an app on the watch list (for example, for the Core 0 option) without it changing your vibrance.
- **Per-App Vibrance Level (0-100%):** Select one or more apps in the list and drag the slider under the list to set their Digital Vibrance. The **Level** column shows each app's value. If the app is already running, the change is applied live a moment after you stop dragging.
- **Foreground-Aware Level Selection:** If several vibrance-enabled apps are running at once, the one in the foreground decides the level. If none of them is in the foreground, the highest level among them is used.
- **Per-App CPU Core Control:** Tick **Disable Core 0** for a quick Core 0 toggle, or open **Cores / Priority...** (button, or double-click a row) to enable or disable *any* logical core for the app via processor affinity. The **Cores Off** column summarizes what is disabled. At least one core always stays enabled, and unticking a core restores it.
- **Per-App Task Priority:** In the same dialog, choose `Idle`, `Below Normal`, `Normal`, `Above Normal` or `High` for the app's process priority (`Default` leaves it alone). The original priority is restored if you set it back to `Default`. `Realtime` is intentionally not offered.
- **NVIDIA-Only Display Filtering:** Only adjusts displays driven by an NVIDIA GPU via `nvapi64.dll`. Displays connected to integrated graphics (AMD/Intel iGPUs) are untouched.
- **Extended and Legacy NvAPI Support:** Uses the extended Digital Vibrance API and automatically falls back to the legacy API when the extended call fails (seen on some newer GPUs). Your 0-100% value is scaled onto whichever range the driver reports.
- **System Tray Manager:** Double-click the tray icon (or right-click -> **Open / Manage list**) to add or remove `.exe` files from your watch list. Closing the window just hides it; the app keeps running in the tray, and the tray tooltip shows the current state (`Stock` or `Active (NN%)`).
- **Smart File Picker Start Folder:** When you click **Add...**, the picker opens in the folder containing `cs2.exe` if Counter-Strike 2 is found (running process or any Steam library folder) and `cs2.exe` is not yet in your list. Otherwise it opens in the last folder you picked an `.exe` from.
- **Check for Updates:** Right-click the tray icon and choose **Check for Updates...** to compare your installed version (shown in the manager window's title bar) with the latest script published on GitHub. If a newer version exists you are asked whether to download it; the script is syntax-checked, replaces the running copy (and the autostart copy, if there is one), and the app restarts itself. Optionally tick **Check for updates at startup** for a silent check shortly after launch.
- **Single Instance:** Launching a second copy shows a notice instead of starting a duplicate.
- **Self-Installing Autostart:** Toggle **Launch at Startup** from the tray menu to save a local copy to `%LOCALAPPDATA%\NVVibrance` and register a Windows Startup shortcut automatically.
- **Custom Tray Icon with Built-In Fallback:** Uses `vibrance.png` (or `vibrance.ico`) if found next to the script or in `%LOCALAPPDATA%\NVVibrance\`. If none exists, it tries to download `vibrance.png` from this repository into `%LOCALAPPDATA%\NVVibrance\`. If that fails (for example, when offline), it falls back to a small icon embedded in the script, so no external image file is required.
- **Safe Restoration:** Automatically restores your stock vibrance level when exiting the tray app or logging off Windows.

---

## Quick Start

### Option 1: Run from PowerShell (Recommended)

Open **PowerShell** (or **Windows Terminal**) and run:

```powershell
Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile -ExecutionPolicy Bypass -Command "irm ''https://raw.githubusercontent.com/ranalli/autoVibrance-Nvidia/refs/heads/main/NVVibranceMonitor.ps1'' | iex"'
exit
```

> **Note:** Avoid running `irm | iex` from the `Win + R` Run dialog. Launching PowerShell commands directly from Windows Explorer (`Win + R`) triggers strict behavioral heuristics in antivirus tools like ESET (`PowerShell/Runner.E`). Running from an open PowerShell terminal avoids this.

### Option 2: Download and Run Locally (Antivirus-Friendly Fallback)

If your security software blocks in-memory `irm | iex` execution on new repositories, download the script to `%LOCALAPPDATA%\NVVibrance` first and launch it normally:

```powershell
mkdir "$env:LOCALAPPDATA\NVVibrance" -Force | Out-Null
irm "https://raw.githubusercontent.com/ranalli/autoVibrance-Nvidia/refs/heads/main/NVVibranceMonitor.ps1" -OutFile "$env:LOCALAPPDATA\NVVibrance\NVVibranceMonitor.ps1"
Start-Process powershell -ArgumentList '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%LOCALAPPDATA%\NVVibrance\NVVibranceMonitor.ps1"'
```

---

## Usage

![NV Vibrance Monitor manager window with the Cores & Priority dialog open](screenshots/manager-window.png)

*The manager window with the **Cores / Priority...** dialog open for `cs2.exe`.*

1. Once launched, look for the **NV Vibrance Monitor** icon in your Windows system tray (near the clock).
2. **Double-click** the tray icon (or right-click and choose **Open / Manage list**) to open the manager window.
3. Click **Add...** and select any `.exe` files you want to trigger Digital Vibrance (for example, `cs2.exe`, `VALORANT-Win64-Shipping.exe`, or `javaw.exe`). New apps start with **Vibrance** on at `100%`.
4. Adjust each app in the list:
   - **Vibrance** checkbox: click to turn vibrance switching on or off for that app.
   - **Level** / slider: select one or more apps, then drag the slider (`0-100%`) to set their Digital Vibrance. The Level column is greyed out while an app's Vibrance checkbox is off.
   - **Disable Core 0** checkbox: click to quickly remove CPU Core 0 from that app's processor affinity while it runs.
   - **Cores / Priority...** (or double-click a row): choose exactly which cores the app may use and set its process priority. Select several apps first to apply the same settings to all of them.
5. To remove apps, select them and click **Remove** (or press `Delete`).
6. Right-click the tray icon and choose **Check for Updates...** whenever you want to see if a new version has been published.
7. Right-click the tray icon and check **Launch at Startup** if you want the monitor to start automatically with Windows.

> **Note:** Changing CPU affinity or priority can be denied for protected or anti-cheat processes unless the script is run elevated. Such failures are ignored silently and do not affect the vibrance feature.

---

## Configuration & Logs

All configuration and diagnostic logs are stored in `%LOCALAPPDATA%\NVVibrance\`:

- **`config.json`**: Stores your watched applications list and their settings. Changes made in the manager window are saved automatically. Fields:
  - `TargetLevel` (default `100`): the default vibrance level given to newly added apps, and to apps from older configs that have no level of their own. You can edit it (0–100) in any text editor and restart the app.
  - `AutoCheckUpdates` (default `false`): whether to check GitHub for a new version shortly after startup (the **Check for updates at startup** tray option).
  - `LastPickDir`: the last folder you picked an `.exe` from, used as the file picker's start folder.
  - `Apps`: the watch list. Each entry has `Name` (process name without `.exe`), `Path`, `Vibrance` (`true`/`false`), `VibranceLevel` (`0`-`100`), `DisabledCores` (list of logical core numbers to disable, starting at `0`) and `Priority` (`Default`, `Idle`, `BelowNormal`, `Normal`, `AboveNormal` or `High`). Older configs with a `DisableCore0` flag are converted automatically.
- **`vibrance_log.txt`**: Logs GPU detection, display updates, per-app level changes, core/affinity changes, priority changes, and any NvAPI errors (automatically rotated at 1 MB).
- **`NVVibranceMonitor.ps1`**: Local copy saved automatically when **Launch at Startup** is enabled.

Example `config.json`:

```json
{
  "TargetLevel": 100,
  "LastPickDir": "C:\\Games",
  "AutoCheckUpdates": false,
  "Apps": [
    {
      "Name": "cs2",
      "Path": "C:\\Program Files (x86)\\Steam\\steamapps\\common\\Counter-Strike Global Offensive\\game\\bin\\win64\\cs2.exe",
      "DisabledCores": [0],
      "Priority": "High",
      "Vibrance": true,
      "VibranceLevel": 80
    }
  ]
}
```

---

## Uninstall

1. **Exit the app first.** Right-click the tray icon and choose **Exit**. This restores your stock vibrance level before the app closes.
2. **Remove everything with one command.** Open **PowerShell** and paste this single line. It stops any leftover copy, removes the Startup shortcut, and deletes the `%LOCALAPPDATA%\NVVibrance` folder (the saved script copy, `config.json`, logs and any downloaded icon):

```powershell
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*NVVibranceMonitor*' -and $_.ProcessId -ne $PID } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }; Start-Sleep -Seconds 1; Remove-Item "$([Environment]::GetFolderPath('Startup'))\NVVibranceMonitor.lnk" -Force -ErrorAction SilentlyContinue; Remove-Item "$env:LOCALAPPDATA\NVVibrance" -Recurse -Force -ErrorAction SilentlyContinue
```

> **Notes:**
> - If you saved `NVVibranceMonitor.ps1` somewhere else (for example your Downloads folder), delete that file manually. The command above only removes the copy in `%LOCALAPPDATA%\NVVibrance`.
> - If the app was force-closed while vibrance was boosted, it could not restore your stock level. Reset it in **NVIDIA Control Panel** > **Adjust desktop color settings** (or reboot) if the colors still look too saturated.
> - Any CPU core or priority changes the app made only last for the running game and are gone once that game restarts.

**Prefer to do it by hand?** Right-click the tray icon and untick **Launch at Startup**, choose **Exit**, then delete the `%LOCALAPPDATA%\NVVibrance` folder.

---

## Requirements

- **OS:** Windows 10 or Windows 11 (64-bit)
- **PowerShell:** Windows PowerShell 5.1 or newer (built into Windows)
- **Hardware:** NVIDIA GPU with NVIDIA display drivers installed (`nvapi64.dll`)

---

## Publishing a New Version (for maintainers)

The updater reads the version number from the `$script:AppVersion = 'x.y.z'` line near the top of `NVVibranceMonitor.ps1` on the `main` branch. Before you push a new copy to GitHub, increase that number (for example `2.0.0` -> `2.1.0`). Installed copies only offer an update when the published version is higher than their own.
