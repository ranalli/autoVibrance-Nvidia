#Requires -Version 5.1
<#
  NVVibranceMonitor.ps1
  System tray app: while a monitored .exe is running, sets NVIDIA Digital Vibrance to that
  app's own level (0-100%, set with the slider). When they all close, restores the driver's
  stock (default) level.
  Per-app options in the list: a Vibrance on/off checkbox, a Vibrance level (slider under the
  list), a quick "Disable Core 0" checkbox, and a Cores / Priority dialog (double-click a row or
  use the button) to disable any logical CPU core (Processor Affinity) and set the process priority.
  If several vibrance-enabled apps run at once, the one in the foreground wins; otherwise the
  highest level among them is used.

  - Only touches displays that are driven by an NVIDIA GPU (the AMD iGPU is ignored).
  - Tray icon: double-click (or right-click > Open) to manage the list.
  - Config + log: %LOCALAPPDATA%\NVVibrance\ (config.json, vibrance_log.txt)
  - Optional custom icon: put vibrance.png (or vibrance.ico) next to this script or in %LOCALAPPDATA%\NVVibrance\.
  - Updates: tray menu > "Check for Updates..." compares $script:AppVersion (below) with the copy on GitHub.
    When you publish a new copy, bump $script:AppVersion in it so existing installs see the update.
#>

# ---------- Single instance ----------
$script:Mutex = New-Object System.Threading.Mutex($false, 'Local\NVVibranceMonitor_SingleInstance')
if (-not $script:Mutex.WaitOne(0)) {
    Add-Type -AssemblyName System.Windows.Forms
    [void][System.Windows.Forms.MessageBox]::Show('NV Vibrance Monitor is already running (check the system tray).', 'NV Vibrance Monitor')
    exit
}

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------- Native helpers (NvAPI + console hiding) ----------
Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class Win32Console
{
    [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")]   static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    public static void Hide() { IntPtr h = GetConsoleWindow(); if (h != IntPtr.Zero) ShowWindow(h, 0); }
}

public static class Win32Fg
{
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    public static int GetPid()
    {
        IntPtr h = GetForegroundWindow();
        if (h == IntPtr.Zero) return 0;
        uint pid;
        GetWindowThreadProcessId(h, out pid);
        return (int)pid;
    }
}

public static class NvVibrance
{
    [DllImport("nvapi64.dll", EntryPoint = "nvapi_QueryInterface", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr QueryInterface(uint id);

    [StructLayout(LayoutKind.Sequential)]
    public struct DvcInfoEx
    {
        public uint version;
        public int currentLevel;
        public int minLevel;
        public int maxLevel;
        public int defaultLevel;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct DvcInfo
    {
        public uint version;
        public int currentLevel;
        public int minLevel;
        public int maxLevel;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int InitializeD();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GetErrorMessageD(int nr, StringBuilder desc);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int EnumPhysicalGpusD([In, Out] IntPtr[] gpus, ref uint count);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GpuFullNameD(IntPtr gpu, StringBuilder name);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int EnumDisplayD(uint index, ref IntPtr handle);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GpusFromDisplayD(IntPtr display, [In, Out] IntPtr[] gpus, ref uint count);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GetOutputIdD(IntPtr handle, ref uint outputId);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GetDvcExD(IntPtr handle, uint outputId, ref DvcInfoEx info);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int SetDvcExD(IntPtr handle, uint outputId, ref DvcInfoEx info);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int GetDvcD(IntPtr handle, uint outputId, ref DvcInfo info);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] public delegate int SetDvcD(IntPtr handle, uint outputId, int level);

    static InitializeD _init;
    static GetErrorMessageD _errMsg;
    static EnumPhysicalGpusD _enumGpus;
    static GpuFullNameD _gpuName;
    static EnumDisplayD _enumDisp;
    static GpusFromDisplayD _gpusFromDisp;
    static GetOutputIdD _outId;
    static GetDvcExD _getEx;
    static SetDvcExD _setEx;
    static GetDvcD _getLegacy;
    static SetDvcD _setLegacy;
    static bool _ready;

    static T Load<T>(uint id) where T : class
    {
        IntPtr p = QueryInterface(id);
        if (p == IntPtr.Zero) return null;
        return Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T;
    }

    static string ErrStr(int code)
    {
        if (_errMsg != null)
        {
            StringBuilder sb = new StringBuilder(64);
            if (_errMsg(code, sb) == 0 && sb.Length > 0)
                return code + " - " + sb.ToString();
        }
        return code.ToString();
    }

    static string EnsureInit()
    {
        if (_ready) return null;
        try
        {
            _init         = Load<InitializeD>(0x0150E828);
            _errMsg       = Load<GetErrorMessageD>(0x6C2D048C);
            _enumGpus     = Load<EnumPhysicalGpusD>(0xE5AC921F);
            _gpuName      = Load<GpuFullNameD>(0xCEEE8E9F);
            _enumDisp     = Load<EnumDisplayD>(0x9ABDD40D);
            _gpusFromDisp = Load<GpusFromDisplayD>(0x34EF9506);
            _outId        = Load<GetOutputIdD>(0xD995937E);
            _getEx        = Load<GetDvcExD>(0x0E45002D);
            _setEx        = Load<SetDvcExD>(0x4A82C2B1);
            _getLegacy    = Load<GetDvcD>(0x4085DE45);
            _setLegacy    = Load<SetDvcD>(0x172409B4);

            if (_init == null || _enumGpus == null || _gpuName == null || _enumDisp == null ||
                _gpusFromDisp == null || _outId == null || (_getEx == null && _getLegacy == null))
                return "NvAPI functions not found";

            int r = _init();
            if (r != 0) return "NvAPI_Initialize failed (" + ErrStr(r) + ")";
            _ready = true;
            return null;
        }
        catch (Exception ex) { return "NvAPI unavailable: " + ex.Message; }
    }

    // Map a 0-100 percentage onto the driver's own min..max range (legacy API is 0-63, Ex API is 0-100)
    static int Scale(int percent, int min, int max)
    {
        int p = Math.Max(0, Math.Min(100, percent));
        return min + (int)Math.Round((max - min) * (p / 100.0));
    }

    static string GpuName(IntPtr gpu)
    {
        StringBuilder sb = new StringBuilder(64);
        if (_gpuName(gpu, sb) == 0) return sb.ToString();
        return "NVIDIA GPU";
    }

    // percent = target level (0-100). stock = restore the driver's default level instead.
    // Only displays attached to an NVIDIA GPU are touched; anything on another GPU (e.g. AMD iGPU) is skipped.
    public static string Apply(int percent, bool stock)
    {
        string err = EnsureInit();
        if (err != null) return err;

        // 1) Make sure an NVIDIA GPU is actually present and list it
        IntPtr[] gpus = new IntPtr[64];
        uint gpuCount = 0;
        int r = _enumGpus(gpus, ref gpuCount);
        if (r != 0 || gpuCount == 0) return "No NVIDIA GPU found (" + ErrStr(r) + ")";

        StringBuilder sb = new StringBuilder();
        sb.Append("GPU: ");
        for (uint g = 0; g < gpuCount; g++) { if (g > 0) sb.Append(", "); sb.Append(GpuName(gpus[g])); }
        sb.Append(" | ");

        // 2) Walk NVIDIA display handles, keeping only those driven by an NVIDIA GPU
        int applied = 0;
        for (uint i = 0; i < 16; i++)
        {
            IntPtr h = IntPtr.Zero;
            r = _enumDisp(i, ref h);
            if (r != 0) break; // end of enumeration (or error)

            IntPtr[] owners = new IntPtr[64];
            uint ownerCount = 0;
            r = _gpusFromDisp(h, owners, ref ownerCount);
            if (r != 0 || ownerCount == 0) { sb.Append("display " + i + ": not on NVIDIA GPU, skipped; "); continue; }

            uint outId = 0;
            r = _outId(h, ref outId);
            if (r != 0) { sb.Append("display " + i + ": outputId failed (" + ErrStr(r) + "); "); continue; }

            // Try Extended DVC API first
            if (_getEx != null && _setEx != null)
            {
                DvcInfoEx info = new DvcInfoEx();
                info.version = (uint)(Marshal.SizeOf(typeof(DvcInfoEx)) | (1 << 16));
                r = _getEx(h, outId, ref info);
                if (r == 0)
                {
                    int level = stock ? info.defaultLevel : Scale(percent, info.minLevel, info.maxLevel);
                    info.currentLevel = level;
                    r = _setEx(h, outId, ref info);
                    if (r == 0)
                    {
                        sb.Append("display " + i + " (" + GpuName(owners[0]) + ") -> " + level + "; ");
                        applied++;
                        continue;
                    }
                }
            }

            // Fallback to Legacy DVC API
            if (_getLegacy != null && _setLegacy != null)
            {
                DvcInfo info = new DvcInfo();
                info.version = (uint)(Marshal.SizeOf(typeof(DvcInfo)) | (1 << 16));
                int rLeg = _getLegacy(h, outId, ref info);
                if (rLeg == 0)
                {
                    int defaultLvl = (info.minLevel + info.maxLevel) / 2;
                    int level = stock ? defaultLvl : Scale(percent, info.minLevel, info.maxLevel);
                    rLeg = _setLegacy(h, outId, level);
                    if (rLeg == 0)
                    {
                        sb.Append("display " + i + " (" + GpuName(owners[0]) + ") -> " + level + " [legacy]; ");
                        applied++;
                        continue;
                    }
                    sb.Append("display " + i + ": set failed (" + ErrStr(rLeg) + "); ");
                    continue;
                }
                sb.Append("display " + i + ": get failed (" + ErrStr(rLeg) + "); ");
            }
            else
            {
                sb.Append("display " + i + ": get failed (" + ErrStr(r) + "); ");
            }
        }
        if (applied == 0) sb.Append("no NVIDIA-driven display was updated");
        return sb.ToString().Trim();
    }
}
'@

# Hide the console window this script runs in (so only the tray icon shows)
[Win32Console]::Hide()

# ---------- Paths / config ----------
$script:AppVersion = '2.0.0'   # bump this when you publish a new copy to GitHub
$script:RepoUrl    = 'https://raw.githubusercontent.com/ranalli/autoVibrance-Nvidia/main/NVVibranceMonitor.ps1'
$script:IconUrl    = 'https://raw.githubusercontent.com/ranalli/autoVibrance-Nvidia/refs/heads/main/vibrance.ico'
$script:AppDir     = Join-Path $env:LOCALAPPDATA 'NVVibrance'
$script:LocalPs1   = Join-Path $script:AppDir 'NVVibranceMonitor.ps1'
$script:ConfigPath = Join-Path $script:AppDir 'config.json'
$script:LogPath    = Join-Path $script:AppDir 'vibrance_log.txt'
$script:StartupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'NVVibranceMonitor.lnk'
$script:PollMs     = 2000

$baseDir = if ($PSCommandPath) { Split-Path $PSCommandPath } else { $script:AppDir }
$script:LocalIconPng   = Join-Path $baseDir 'vibrance.png'
$script:LocalIconIco   = Join-Path $baseDir 'vibrance.ico'
$script:AppDataIconPng = Join-Path $script:AppDir 'vibrance.png'
$script:AppDataIconIco = Join-Path $script:AppDir 'vibrance.ico'

# Built-in 32x32 PNG tray icon fallback (Base64 encoded)
$script:EmbeddedIconBase64 = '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'

if (-not (Test-Path $script:AppDir)) { New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null }

function Write-Log([string]$Message) {
    try {
        if ((Test-Path $script:LogPath) -and (Get-Item $script:LogPath).Length -gt 1MB) { Remove-Item $script:LogPath -Force }
        Add-Content -Path $script:LogPath -Value ("{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message)
    } catch { }
}

$script:PriorityValues = @('Default', 'Idle', 'BelowNormal', 'Normal', 'AboveNormal', 'High')

function Load-Config {
    $cfg = [pscustomobject]@{ TargetLevel = 100; LastPickDir = ''; AutoCheckUpdates = $false; Apps = @() }
    if (Test-Path $script:ConfigPath) {
        try {
            $raw = Get-Content $script:ConfigPath -Raw | ConvertFrom-Json
            if ($null -ne $raw.TargetLevel) { $cfg.TargetLevel = [int]$raw.TargetLevel }
            if ($raw.LastPickDir) { $cfg.LastPickDir = [string]$raw.LastPickDir }
            if ($null -ne $raw.AutoCheckUpdates) { $cfg.AutoCheckUpdates = [bool]$raw.AutoCheckUpdates }
            $loadedApps = @()
            foreach ($item in @($raw.Apps)) {
                if ($item -and $item.Name) {
                    # Cores to disable: the DisabledCores list, or migrate the older DisableCore0 flag
                    $cores = @()
                    if ($null -ne $item.DisabledCores) {
                        foreach ($c in @($item.DisabledCores)) { if ($null -ne $c) { $cores += [int]$c } }
                    } elseif ($null -ne $item.DisableCore0 -and [bool]$item.DisableCore0) {
                        $cores = @(0)
                    }
                    $cores = [int[]]@($cores | Where-Object { $_ -ge 0 } | Sort-Object -Unique)
                    # Priority: one of the known values, otherwise 'Default' (= leave the process alone)
                    $prio = $script:PriorityValues | Where-Object { $_ -ieq [string]$item.Priority } | Select-Object -First 1
                    if (-not $prio) { $prio = 'Default' }
                    # Older configs have no per-app vibrance settings: default to ON at the old global level
                    $vibOn  = if ($null -ne $item.Vibrance) { [bool]$item.Vibrance } else { $true }
                    $vibLvl = if ($null -ne $item.VibranceLevel) { [int]$item.VibranceLevel } else { [int]$cfg.TargetLevel }
                    $vibLvl = [Math]::Max(0, [Math]::Min(100, $vibLvl))
                    $loadedApps += [pscustomobject]@{
                        Name          = [string]$item.Name
                        Path          = [string]$item.Path
                        DisabledCores = $cores
                        Priority      = [string]$prio
                        Vibrance      = $vibOn
                        VibranceLevel = $vibLvl
                    }
                }
            }
            $cfg.Apps = $loadedApps
        } catch { Write-Log "Config load failed: $($_.Exception.Message)" }
    }
    return $cfg
}

function Save-Config {
    try { $script:Config | ConvertTo-Json -Depth 5 | Set-Content -Path $script:ConfigPath -Encoding UTF8 }
    catch { Write-Log "Config save failed: $($_.Exception.Message)" }
}

$script:Config = Load-Config
$script:Active = $false
$script:Exiting = $false
$script:SuppressSlider = $false
$script:AppliedLevel = $null
$script:AffinityAppliedPids = @{}
$script:PriorityOriginal = @{}

# ---------- Startup shortcut (Launch at Startup) ----------
function Test-Startup { Test-Path $script:StartupLnk }

function Set-Startup([bool]$Enable) {
    if ($Enable) {
        if (-not (Test-Path $script:AppDir)) {
            New-Item -ItemType Directory -Path $script:AppDir -Force | Out-Null
        }

        if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
            if ($PSCommandPath -ne $script:LocalPs1) {
                Copy-Item -Path $PSCommandPath -Destination $script:LocalPs1 -Force
            }
        } else {
            Invoke-WebRequest -Uri $script:RepoUrl -OutFile $script:LocalPs1 -UseBasicParsing
        }

        $ws = New-Object -ComObject WScript.Shell
        $lnk = $ws.CreateShortcut($script:StartupLnk)
        $lnk.TargetPath = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
        $lnk.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $script:LocalPs1
        $lnk.WorkingDirectory = $script:AppDir
        $lnk.WindowStyle = 7
        $lnk.Save()
    } elseif (Test-Path $script:StartupLnk) {
        Remove-Item $script:StartupLnk -Force
    }
}

# ---------- Update check (downloads the published script from GitHub) ----------
function Restart-App([string]$ScriptPath) {
    # Same clean-up as Exit, then start the new copy once the single-instance mutex is released
    $script:Exiting = $true
    $script:Timer.Stop()
    $script:SliderTimer.Stop()
    Save-Config
    if ($script:Active) { Set-Vibrance $false; $script:Active = $false; $script:AppliedLevel = $null }
    try { $script:Mutex.ReleaseMutex() } catch { }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $psExe -WindowStyle Hidden -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $ScriptPath)
    $script:Tray.Visible = $false
    $script:Tray.Dispose()
    $form.Close()
    [System.Windows.Forms.Application]::Exit()
}

function Check-ForUpdate([bool]$Silent = $false) {
    $tmp = Join-Path $script:AppDir 'NVVibranceMonitor.update.tmp'
    $prevCursor = $form.Cursor
    try {
        if (-not $Silent) { $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor }
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

        # Query string defeats GitHub's short-lived raw-file cache
        $url = '{0}?nocache={1}' -f $script:RepoUrl, [DateTime]::UtcNow.Ticks
        Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop

        $text = [System.IO.File]::ReadAllText($tmp)
        $m = [regex]::Match($text, '(?m)^\s*\$script:AppVersion\s*=\s*''(\d+(?:\.\d+){1,3})''')
        if (-not $m.Success) { throw 'The published script has no version number.' }
        $remoteVer = [version]$m.Groups[1].Value
        $localVer = [version]$script:AppVersion

        if ($remoteVer -le $localVer) {
            Write-Log "Update check: up to date (v$localVer)."
            if (-not $Silent) {
                [void][System.Windows.Forms.MessageBox]::Show("You're up to date (version $localVer).", 'NV Vibrance Monitor')
            }
            return
        }

        # Never replace the running script with something that does not parse
        $tokens = $null
        $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$tokens, [ref]$errs)
        if ($errs -and $errs.Count -gt 0) { throw 'The downloaded script failed a syntax check, so the update was skipped.' }

        $ans = [System.Windows.Forms.MessageBox]::Show(
            "A new version is available.`n`nInstalled: $localVer`nLatest: $remoteVer`n`nDownload it and restart now?",
            'NV Vibrance Monitor - Update',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question)
        if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { Write-Log "Update to v$remoteVer declined."; return }

        # Replace the script that is running (or the AppData copy when started via irm | iex)
        $primary = if ($PSCommandPath -and (Test-Path $PSCommandPath)) { $PSCommandPath } else { $script:LocalPs1 }
        Copy-Item -Path $tmp -Destination $primary -Force -ErrorAction Stop
        # Keep the autostart copy in step as well
        if (($primary -ine $script:LocalPs1) -and (Test-Path $script:LocalPs1)) {
            try { Copy-Item -Path $tmp -Destination $script:LocalPs1 -Force -ErrorAction Stop }
            catch { Write-Log "Could not update startup copy: $($_.Exception.Message)" }
        }
        Write-Log "Updated v$localVer -> v$remoteVer ($primary). Restarting."
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
        Restart-App $primary
    } catch {
        Write-Log "Update check failed: $($_.Exception.Message)"
        if (-not $Silent) {
            [void][System.Windows.Forms.MessageBox]::Show("Update check failed:`n$($_.Exception.Message)", 'NV Vibrance Monitor')
        }
    } finally {
        $form.Cursor = $prevCursor
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

# ---------- Vibrance & CPU Affinity control ----------
function Set-Vibrance([bool]$High, [int]$Level = 100) {
    $result = [NvVibrance]::Apply($Level, (-not $High))
    $label = if ($High) { "HIGH ($Level%)" } else { 'STOCK' }
    Write-Log "Vibrance $label : $result"
    if ($result -notmatch '->') {
        $script:Tray.ShowBalloonTip(4000, 'NV Vibrance Monitor', $result, [System.Windows.Forms.ToolTipIcon]::Warning)
    }
}

# "0, 2-3" style summary of a core list ('-' when empty)
function Format-CoreList([int[]]$Cores) {
    $c = @($Cores | Where-Object { $null -ne $_ } | Sort-Object -Unique)
    if ($c.Count -eq 0) { return '-' }
    $parts = @()
    $start = $c[0]
    $prev = $c[0]
    for ($i = 1; $i -le $c.Count; $i++) {
        if ($i -lt $c.Count -and $c[$i] -eq ($prev + 1)) { $prev = $c[$i]; continue }
        $parts += $(if ($start -eq $prev) { "$start" } else { "$start-$prev" })
        if ($i -lt $c.Count) { $start = $c[$i]; $prev = $c[$i] }
    }
    return ($parts -join ', ')
}

# True if disabling these cores would leave no usable logical core
function Test-AllCoresDisabled([int[]]$Cores) {
    $n = [Math]::Min([Environment]::ProcessorCount, 64)
    $used = @($Cores | Where-Object { $null -ne $_ -and $_ -ge 0 -and $_ -lt $n } | Sort-Object -Unique)
    return ($used.Count -ge $n)
}

function Set-ProcessAffinity([System.Diagnostics.Process]$Proc, [int[]]$DisabledCores) {
    $coreCount = [Environment]::ProcessorCount
    if ($coreCount -le 1) { return }

    # Full CPU bitmask (up to 64 logical processors)
    $allCoresMask = if ($coreCount -ge 64) { -1L } elseif ($coreCount -eq 63) { [long]::MaxValue } else { (1L -shl $coreCount) - 1L }

    $disabledMask = 0L
    foreach ($c in @($DisabledCores)) {
        if ($null -ne $c -and $c -ge 0 -and $c -lt [Math]::Min($coreCount, 64)) { $disabledMask = $disabledMask -bor (1L -shl $c) }
    }
    $targetMask = $allCoresMask -band (-bnot $disabledMask)
    if ($targetMask -eq 0L) { return }   # never leave a process without any core
    $isRestricted = ($targetMask -ne $allCoresMask)

    try {
        $currentMask = $Proc.ProcessorAffinity.ToInt64()
        if ($currentMask -ne $targetMask) {
            $Proc.ProcessorAffinity = [IntPtr]$targetMask
            if ($isRestricted) {
                Write-Log "Disabled core(s) $(Format-CoreList $DisabledCores) for $($Proc.ProcessName).exe (PID $($Proc.Id), Mask: 0x$($targetMask.ToString('X')))"
            } else {
                Write-Log "Restored all cores for $($Proc.ProcessName).exe (PID $($Proc.Id))"
            }
        }
        if ($isRestricted) { $script:AffinityAppliedPids[$Proc.Id] = $true } else { $script:AffinityAppliedPids.Remove($Proc.Id) }
    } catch {
        # Ignore access denied on protected/anti-cheat processes unless elevated
    }
}

# 'Default' = leave the process priority alone (and put it back if we changed it earlier)
function Set-ProcessPriority([System.Diagnostics.Process]$Proc, [string]$Priority) {
    $wantDefault = (-not $Priority) -or ($Priority -eq 'Default')
    $tracked = $script:PriorityOriginal.ContainsKey($Proc.Id)
    if ($wantDefault -and -not $tracked) { return }

    try {
        $current = $Proc.PriorityClass
        if (-not $wantDefault) {
            $target = [System.Diagnostics.ProcessPriorityClass]$Priority
            if ($current -ne $target) {
                $Proc.PriorityClass = $target
                if (-not $tracked) { $script:PriorityOriginal[$Proc.Id] = $current }
                Write-Log "Set priority $target for $($Proc.ProcessName).exe (PID $($Proc.Id), was $current)"
            }
        } else {
            $orig = $script:PriorityOriginal[$Proc.Id]
            if ($current -ne $orig) {
                $Proc.PriorityClass = $orig
                Write-Log "Restored priority $orig for $($Proc.ProcessName).exe (PID $($Proc.Id))"
            }
            $script:PriorityOriginal.Remove($Proc.Id)
        }
    } catch {
        # Ignore access denied on protected/anti-cheat processes unless elevated
    }
}

function Update-Tooltip {
    $state = if ($script:Active -and $null -ne $script:AppliedLevel) { "Active ($($script:AppliedLevel)%)" } else { 'Stock' }
    $text = "NV Vibrance - $state"
    if ($text.Length -gt 63) { $text = $text.Substring(0, 63) }
    $script:Tray.Text = $text
    if ($script:StatusLabel) { $script:StatusLabel.Text = "Status: $state   |   Watching $(@($script:Config.Apps).Count) app(s)" }
}

function Check-Apps {
    $apps = @($script:Config.Apps)
    $desired = $null   # vibrance % to apply, or $null = stock

    if ($apps.Count -gt 0) {
        # Lookup map of configured apps by lowercase process name
        $appMap = @{}
        foreach ($a in $apps) {
            $appMap[([string]$a.Name).ToLowerInvariant()] = $a
        }

        $activePids = @{}
        $vibRunning = @{}   # PID -> vibrance level, for running apps whose Vibrance toggle is on

        foreach ($p in [System.Diagnostics.Process]::GetProcesses()) {
            try {
                $pName = $p.ProcessName.ToLowerInvariant()
                if ($appMap.ContainsKey($pName)) {
                    $activePids[$p.Id] = $true
                    $cfgApp = $appMap[$pName]
                    $disabledCores = @($cfgApp.DisabledCores | Where-Object { $null -ne $_ })

                    if ([bool]$cfgApp.Vibrance) { $vibRunning[$p.Id] = [int]$cfgApp.VibranceLevel }

                    if ($disabledCores.Count -gt 0 -or $script:AffinityAppliedPids.ContainsKey($p.Id)) {
                        Set-ProcessAffinity -Proc $p -DisabledCores ([int[]]$disabledCores)
                    }
                    Set-ProcessPriority -Proc $p -Priority ([string]$cfgApp.Priority)
                }
            } catch { } finally { $p.Dispose() }
        }

        # Prune closed PIDs from tracking dictionary
        foreach ($trackedPid in @($script:AffinityAppliedPids.Keys)) {
            if (-not $activePids.ContainsKey($trackedPid)) {
                $script:AffinityAppliedPids.Remove($trackedPid)
            }
        }
        foreach ($trackedPid in @($script:PriorityOriginal.Keys)) {
            if (-not $activePids.ContainsKey($trackedPid)) {
                $script:PriorityOriginal.Remove($trackedPid)
            }
        }

        # Pick the vibrance level: foreground app wins, otherwise the highest level among running apps
        if ($vibRunning.Count -gt 0) {
            $fgPid = [Win32Fg]::GetPid()
            if ($vibRunning.ContainsKey($fgPid)) {
                $desired = [int]$vibRunning[$fgPid]
            } else {
                $desired = [int](($vibRunning.Values | Measure-Object -Maximum).Maximum)
            }
        }
    }

    if ($null -ne $desired) {
        if ($script:AppliedLevel -ne $desired) {
            $script:AppliedLevel = $desired
            $script:Active = $true
            Set-Vibrance $true $desired
            Update-Tooltip
        }
    } elseif ($script:Active) {
        $script:Active = $false
        $script:AppliedLevel = $null
        Set-Vibrance $false
        Update-Tooltip
    }
}

# ---------- Tray icon (created first so the window can reuse it) ----------
function Convert-BitmapToIcon([System.Drawing.Bitmap]$SourceBmp) {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = 'HighQualityBicubic'
    $g.SmoothingMode = 'HighQuality'
    $g.DrawImage($SourceBmp, 0, 0, 32, 32)
    $g.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$script:Tray = New-Object System.Windows.Forms.NotifyIcon
$script:Tray.Icon = [System.Drawing.SystemIcons]::Application

# If no local or AppData icon exists, download vibrance.png into %LOCALAPPDATA%\NVVibrance\
$hasAnyIcon = (Test-Path $script:LocalIconPng) -or (Test-Path $script:LocalIconIco) -or
              (Test-Path $script:AppDataIconPng) -or (Test-Path $script:AppDataIconIco)

if (-not $hasAnyIcon) {
    try {
        Invoke-WebRequest -Uri $script:IconUrl -OutFile $script:AppDataIconPng -UseBasicParsing -ErrorAction Stop
        Write-Log "Downloaded icon to $($script:AppDataIconPng)"
    } catch {
        Write-Log "Icon download failed (falling back to embedded icon): $($_.Exception.Message)"
    }
}

$iconLoaded = $false
foreach ($pngPath in @($script:LocalIconPng, $script:AppDataIconPng)) {
    if (-not $iconLoaded -and (Test-Path $pngPath)) {
        try {
            $src = New-Object System.Drawing.Bitmap($pngPath)
            $script:Tray.Icon = Convert-BitmapToIcon $src
            $src.Dispose()
            $iconLoaded = $true
        } catch { Write-Log "PNG icon load failed ($pngPath): $($_.Exception.Message)" }
    }
}

if (-not $iconLoaded) {
    foreach ($icoPath in @($script:LocalIconIco, $script:AppDataIconIco)) {
        if (-not $iconLoaded -and (Test-Path $icoPath)) {
            try {
                $script:Tray.Icon = New-Object System.Drawing.Icon($icoPath)
                $iconLoaded = $true
            } catch { Write-Log "ICO icon load failed ($icoPath): $($_.Exception.Message)" }
        }
    }
}

if (-not $iconLoaded -and $script:EmbeddedIconBase64) {
    try {
        $bytes = [Convert]::FromBase64String($script:EmbeddedIconBase64)
        $ms = New-Object System.IO.MemoryStream(, $bytes)
        $src = New-Object System.Drawing.Bitmap($ms)
        $script:Tray.Icon = Convert-BitmapToIcon $src
        $src.Dispose()
        $ms.Dispose()
    } catch { Write-Log "Embedded icon load failed: $($_.Exception.Message)" }
}
$script:Tray.Visible = $true

# ---------- Counter-Strike 2 folder lookup (used as the file picker's starting folder) ----------
function Find-CS2Folder {
    $rel = 'steamapps\common\Counter-Strike Global Offensive\game\bin\win64'

    # 1) CS2 currently running
    try {
        foreach ($p in [System.Diagnostics.Process]::GetProcessesByName('cs2')) {
            try {
                $f = $p.MainModule.FileName
                if ($f -and (Test-Path $f)) { return (Split-Path $f) }
            } catch { } finally { $p.Dispose() }
        }
    } catch { }

    # 2) Steam install + every Steam library folder
    $steamRoots = @()
    foreach ($k in @(
        @{ Key = 'HKCU:\Software\Valve\Steam';               Val = 'SteamPath' },
        @{ Key = 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam';   Val = 'InstallPath' },
        @{ Key = 'HKLM:\SOFTWARE\Valve\Steam';               Val = 'InstallPath' }
    )) {
        try {
            $v = (Get-ItemProperty -Path $k.Key -Name $k.Val -ErrorAction Stop).($k.Val)
            if ($v) { $steamRoots += ([string]$v -replace '/', '\') }
        } catch { }
    }
    $steamRoots += (Join-Path ${env:ProgramFiles(x86)} 'Steam')

    $libraries = New-Object System.Collections.ArrayList
    foreach ($root in ($steamRoots | Select-Object -Unique)) {
        if (-not $root -or -not (Test-Path $root)) { continue }
        [void]$libraries.Add($root)
        $vdf = Join-Path $root 'steamapps\libraryfolders.vdf'
        if (Test-Path $vdf) {
            try {
                foreach ($m in [regex]::Matches((Get-Content $vdf -Raw), '"path"\s+"([^"]+)"')) {
                    [void]$libraries.Add(($m.Groups[1].Value -replace '\\\\', '\'))
                }
            } catch { }
        }
    }

    foreach ($lib in ($libraries | Select-Object -Unique)) {
        $dir = Join-Path $lib $rel
        if (Test-Path (Join-Path $dir 'cs2.exe')) { return $dir }
    }
    return $null
}

# ---------- Manager window ----------
$form = New-Object System.Windows.Forms.Form
$form.Text = "NV Vibrance Monitor v$($script:AppVersion)"
$form.Size = New-Object System.Drawing.Size(880, 520)
$form.StartPosition = 'CenterScreen'
$form.MinimumSize = New-Object System.Drawing.Size(720, 400)
$form.ShowInTaskbar = $true
$form.Icon = $script:Tray.Icon

# Owner-drawn list so we can show two checkbox columns (Vibrance + Disable Core 0)
$list = New-Object System.Windows.Forms.ListView
$list.View = 'Details'
$list.FullRowSelect = $true
$list.MultiSelect = $true
$list.GridLines = $true
$list.HideSelection = $false
$list.OwnerDraw = $true
[void]$list.Columns.Add('Vibrance', 70)
[void]$list.Columns.Add('Level', 55)
[void]$list.Columns.Add('Disable Core 0', 100)
[void]$list.Columns.Add('Cores Off', 85)
[void]$list.Columns.Add('Priority', 90)
[void]$list.Columns.Add('Process', 130)
[void]$list.Columns.Add('Path', 270)
$list.Location = New-Object System.Drawing.Point(12, 12)
$list.Size = New-Object System.Drawing.Size(840, 300)
$list.Anchor = 'Top,Bottom,Left,Right'
try {
    $list.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic').SetValue($list, $true, $null)
} catch { }

# Per-app vibrance slider (edits every selected app)
$lblSlider = New-Object System.Windows.Forms.Label
$lblSlider.AutoSize = $false
$lblSlider.AutoEllipsis = $true
$lblSlider.TextAlign = 'MiddleLeft'
$lblSlider.Text = 'Vibrance level: select an app'
$lblSlider.Size = New-Object System.Drawing.Size(230, 30)
$lblSlider.Location = New-Object System.Drawing.Point(12, 322)
$lblSlider.Anchor = 'Bottom,Left'

$trk = New-Object System.Windows.Forms.TrackBar
$trk.Minimum = 0
$trk.Maximum = 100
$trk.TickFrequency = 10
$trk.SmallChange = 1
$trk.LargeChange = 10
$trk.Value = 100
$trk.Enabled = $false
$trk.Size = New-Object System.Drawing.Size(520, 40)
$trk.Location = New-Object System.Drawing.Point(245, 318)
$trk.Anchor = 'Bottom,Left,Right'

$lblValue = New-Object System.Windows.Forms.Label
$lblValue.AutoSize = $false
$lblValue.TextAlign = 'MiddleLeft'
$lblValue.Text = ''
$lblValue.Size = New-Object System.Drawing.Size(70, 30)
$lblValue.Location = New-Object System.Drawing.Point(775, 322)
$lblValue.Anchor = 'Bottom,Right'

$btnAdd = New-Object System.Windows.Forms.Button
$btnAdd.Text = 'Add...'
$btnAdd.Size = New-Object System.Drawing.Size(100, 30)
$btnAdd.Location = New-Object System.Drawing.Point(12, 366)
$btnAdd.Anchor = 'Bottom,Left'

$btnRemove = New-Object System.Windows.Forms.Button
$btnRemove.Text = 'Remove'
$btnRemove.Size = New-Object System.Drawing.Size(100, 30)
$btnRemove.Location = New-Object System.Drawing.Point(120, 366)
$btnRemove.Anchor = 'Bottom,Left'

$btnEdit = New-Object System.Windows.Forms.Button
$btnEdit.Text = 'Cores / Priority...'
$btnEdit.Size = New-Object System.Drawing.Size(150, 30)
$btnEdit.Location = New-Object System.Drawing.Point(228, 366)
$btnEdit.Anchor = 'Bottom,Left'

$lblHint = New-Object System.Windows.Forms.Label
$lblHint.Text = 'Click a checkbox to toggle it. Double-click a row (or use Cores / Priority...) to pick cores and priority. Use the slider for vibrance %.'
$lblHint.ForeColor = [System.Drawing.SystemColors]::GrayText
$lblHint.AutoSize = $false
$lblHint.TextAlign = 'MiddleRight'
$lblHint.Size = New-Object System.Drawing.Size(450, 30)
$lblHint.Location = New-Object System.Drawing.Point(402, 366)
$lblHint.Anchor = 'Bottom,Right'

$script:StatusLabel = New-Object System.Windows.Forms.Label
$script:StatusLabel.AutoSize = $false
$script:StatusLabel.Size = New-Object System.Drawing.Size(840, 20)
$script:StatusLabel.Location = New-Object System.Drawing.Point(12, 406)
$script:StatusLabel.Anchor = 'Bottom,Left,Right'

$form.Controls.AddRange(@($list, $lblSlider, $trk, $lblValue, $btnAdd, $btnRemove, $btnEdit, $lblHint, $script:StatusLabel))

# Debounce: apply + save a moment after the slider stops moving (live preview while the app runs)
$script:SliderTimer = New-Object System.Windows.Forms.Timer
$script:SliderTimer.Interval = 300
$script:SliderTimer.Add_Tick({
    $script:SliderTimer.Stop()
    Save-Config
    try { Check-Apps } catch { Write-Log "Slider apply error: $($_.Exception.Message)" }
})

function Update-SliderState {
    $sel = @($list.SelectedItems)
    $script:SuppressSlider = $true
    try {
        if ($sel.Count -eq 0) {
            $trk.Enabled = $false
            $lblSlider.Text = 'Vibrance level: select an app'
            $lblValue.Text = ''
        } else {
            $first = $sel[0]
            $lvl = 100
            $vOn = $true
            foreach ($a in @($script:Config.Apps)) {
                if (([string]$a.Name) -ieq ([string]$first.Tag)) {
                    $lvl = [int]$a.VibranceLevel
                    $vOn = [bool]$a.Vibrance
                    break
                }
            }
            $trk.Enabled = $true
            $trk.Value = [Math]::Max(0, [Math]::Min(100, $lvl))
            $lblValue.Text = "$($trk.Value)%"
            $who = ([string]$first.Tag) + '.exe'
            if ($sel.Count -gt 1) { $who += " +$($sel.Count - 1) more" }
            if (-not $vOn -and $sel.Count -eq 1) { $who += ' (vibrance off)' }
            $lblSlider.Text = "Vibrance level: $who"
        }
    } finally { $script:SuppressSlider = $false }
}

# Column order: 0 Vibrance (Yes/No), 1 Level, 2 Disable Core 0 (Yes/No), 3 Cores Off, 4 Priority, 5 Process, 6 Path
function Set-ItemTexts($item, $a) {
    $cores = @($a.DisabledCores | Where-Object { $null -ne $_ })
    $item.SubItems[0].Text = $(if ([bool]$a.Vibrance) { 'Yes' } else { 'No' })
    $item.SubItems[1].Text = ('{0}%' -f [int]$a.VibranceLevel)
    $item.SubItems[2].Text = $(if ($cores -contains 0) { 'Yes' } else { 'No' })
    $item.SubItems[3].Text = (Format-CoreList ([int[]]$cores))
    $item.SubItems[4].Text = ([string]$a.Priority -creplace '([a-z])([A-Z])', '$1 $2')
    $item.SubItems[5].Text = ([string]$a.Name + '.exe')
    $item.SubItems[6].Text = [string]$a.Path
    $item.Tag = [string]$a.Name
}

function Refresh-List {
    $list.BeginUpdate()
    $list.Items.Clear()
    foreach ($a in @($script:Config.Apps)) {
        $item = New-Object System.Windows.Forms.ListViewItem
        for ($i = 0; $i -lt 6; $i++) { [void]$item.SubItems.Add('') }
        Set-ItemTexts $item $a
        [void]$list.Items.Add($item)
    }
    $list.EndUpdate()
    Update-SliderState
    Update-Tooltip
}

# Dialog: tick = the app may use that core, untick = core disabled. Returns $null if cancelled.
function Show-CoresPriorityDialog([string]$Title, [int[]]$DisabledCores, [string]$Priority) {
    $coreCount = [Math]::Min([Environment]::ProcessorCount, 64)
    $perRow = if ($coreCount -gt 16) { 8 } else { 4 }
    $cellW = if ($perRow -eq 8) { 70 } else { 84 }
    $rows = [int][Math]::Ceiling($coreCount / $perRow)
    $formW = [Math]::Max(380, (32 + $perRow * $cellW))
    $y0 = 52 + $rows * 26 + 10
    $y1 = $y0 + 40

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Cores & Priority - $Title"
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.ShowInTaskbar = $false
    $dlg.StartPosition = 'CenterParent'
    $dlg.ClientSize = New-Object System.Drawing.Size($formW, ($y1 + 44))
    $dlg.Icon = $script:Tray.Icon

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.AutoSize = $false
    $lbl.Text = 'Ticked cores are used by the app. Untick a core to disable it (CPU affinity) while the app runs.'
    $lbl.Location = New-Object System.Drawing.Point(16, 10)
    $lbl.Size = New-Object System.Drawing.Size(($formW - 32), 36)
    $dlg.Controls.Add($lbl)

    $boxes = @()
    for ($i = 0; $i -lt $coreCount; $i++) {
        $cb = New-Object System.Windows.Forms.CheckBox
        $cb.Text = "Core $i"
        $cb.AutoSize = $false
        $cb.Size = New-Object System.Drawing.Size(($cellW - 4), 22)
        $cb.Location = New-Object System.Drawing.Point((16 + ($i % $perRow) * $cellW), (52 + [int][Math]::Floor($i / $perRow) * 26))
        $cb.Checked = (@($DisabledCores) -notcontains $i)
        $dlg.Controls.Add($cb)
        $boxes += $cb
    }

    $lblPrio = New-Object System.Windows.Forms.Label
    $lblPrio.Text = 'Process priority:'
    $lblPrio.AutoSize = $false
    $lblPrio.TextAlign = 'MiddleLeft'
    $lblPrio.Location = New-Object System.Drawing.Point(16, $y0)
    $lblPrio.Size = New-Object System.Drawing.Size(110, 24)
    $dlg.Controls.Add($lblPrio)

    $priorityNames = @("Default (don't change)", 'Idle', 'Below Normal', 'Normal', 'Above Normal', 'High')
    $combo = New-Object System.Windows.Forms.ComboBox
    $combo.DropDownStyle = 'DropDownList'
    foreach ($n in $priorityNames) { [void]$combo.Items.Add($n) }
    $idx = [Array]::IndexOf($script:PriorityValues, $Priority)
    $combo.SelectedIndex = $(if ($idx -ge 0) { $idx } else { 0 })
    $combo.Location = New-Object System.Drawing.Point(130, $y0)
    $combo.Size = New-Object System.Drawing.Size(200, 24)
    $dlg.Controls.Add($combo)

    $btnAll = New-Object System.Windows.Forms.Button
    $btnAll.Text = 'Enable all cores'
    $btnAll.Location = New-Object System.Drawing.Point(16, $y1)
    $btnAll.Size = New-Object System.Drawing.Size(120, 30)
    $btnAll.Add_Click({ foreach ($b in $boxes) { $b.Checked = $true } }.GetNewClosure())
    $dlg.Controls.Add($btnAll)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = 'OK'
    $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $btnOk.Location = New-Object System.Drawing.Point(($formW - 190), $y1)
    $btnOk.Size = New-Object System.Drawing.Size(80, 30)
    $dlg.Controls.Add($btnOk)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $btnCancel.Location = New-Object System.Drawing.Point(($formW - 100), $y1)
    $btnCancel.Size = New-Object System.Drawing.Size(80, 30)
    $dlg.Controls.Add($btnCancel)

    $dlg.AcceptButton = $btnOk
    $dlg.CancelButton = $btnCancel

    # At least one core must stay enabled
    $dlg.Add_FormClosing({
        param($sender, $e)
        if ($dlg.DialogResult -eq [System.Windows.Forms.DialogResult]::OK) {
            $any = $false
            foreach ($b in $boxes) { if ($b.Checked) { $any = $true; break } }
            if (-not $any) {
                [void][System.Windows.Forms.MessageBox]::Show($dlg, 'At least one core must stay enabled.', 'NV Vibrance Monitor')
                $e.Cancel = $true
                $dlg.DialogResult = [System.Windows.Forms.DialogResult]::None
            }
        }
    }.GetNewClosure())

    $result = $null
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $off = @()
        for ($i = 0; $i -lt $boxes.Count; $i++) { if (-not $boxes[$i].Checked) { $off += $i } }
        $result = [pscustomobject]@{
            DisabledCores = [int[]]$off
            Priority      = [string]$script:PriorityValues[$combo.SelectedIndex]
        }
    }
    $dlg.Dispose()
    return $result
}

function Edit-SelectedCoresPriority {
    $sel = @($list.SelectedItems)
    if ($sel.Count -eq 0) { return }
    $first = $null
    foreach ($a in @($script:Config.Apps)) {
        if (([string]$a.Name) -ieq ([string]$sel[0].Tag)) { $first = $a; break }
    }
    if (-not $first) { return }

    $title = ([string]$sel[0].Tag) + '.exe'
    if ($sel.Count -gt 1) { $title += " +$($sel.Count - 1) more" }
    $res = Show-CoresPriorityDialog $title ([int[]]@($first.DisabledCores)) ([string]$first.Priority)
    if (-not $res) { return }

    $names = @($sel | ForEach-Object { [string]$_.Tag })
    foreach ($a in @($script:Config.Apps)) {
        if ($names -contains ([string]$a.Name)) {
            $a.DisabledCores = [int[]]$res.DisabledCores
            $a.Priority = [string]$res.Priority
        }
    }
    foreach ($it in $sel) {
        foreach ($a in @($script:Config.Apps)) {
            if (([string]$a.Name) -ieq ([string]$it.Tag)) { Set-ItemTexts $it $a; break }
        }
    }
    $list.Invalidate()
    Save-Config
    Check-Apps
}

# ----- Owner drawing: checkboxes in columns 0 and 2, dimmed level when vibrance is off -----
$list.Add_DrawColumnHeader({ param($sender, $e) $e.DrawDefault = $true })
$list.Add_DrawSubItem({
    param($sender, $e)
    try {
        $g = $e.Graphics
        $b = $e.Bounds
        $sel = $e.Item.Selected
        $focused = $list.Focused

        $backColor = $list.BackColor
        $foreColor = [System.Drawing.SystemColors]::WindowText
        if ($sel) {
            if ($focused) {
                $backColor = [System.Drawing.SystemColors]::Highlight
                $foreColor = [System.Drawing.SystemColors]::HighlightText
            } else {
                $backColor = [System.Drawing.SystemColors]::ControlLight
            }
        }
        $brush = New-Object System.Drawing.SolidBrush($backColor)
        $g.FillRectangle($brush, $b)
        $brush.Dispose()

        $col = $e.ColumnIndex
        if ($col -eq 0 -or $col -eq 2) {
            $on = ($e.SubItem.Text -eq 'Yes')
            $state = if ($on) { [System.Windows.Forms.VisualStyles.CheckBoxState]::CheckedNormal } else { [System.Windows.Forms.VisualStyles.CheckBoxState]::UncheckedNormal }
            $sz = [System.Windows.Forms.CheckBoxRenderer]::GetGlyphSize($g, $state)
            $px = $b.X + [int](($b.Width - $sz.Width) / 2)
            $py = $b.Y + [int](($b.Height - $sz.Height) / 2)
            [System.Windows.Forms.CheckBoxRenderer]::DrawCheckBox($g, (New-Object System.Drawing.Point($px, $py)), $state)
        } else {
            if ($col -eq 1 -and $e.Item.Text -ne 'Yes') { $foreColor = [System.Drawing.SystemColors]::GrayText }
            $rect = New-Object System.Drawing.Rectangle(($b.X + 4), $b.Y, ($b.Width - 6), $b.Height)
            $flags = [System.Windows.Forms.TextFormatFlags]'VerticalCenter, Left, EndEllipsis, NoPrefix'
            [System.Windows.Forms.TextRenderer]::DrawText($g, $e.SubItem.Text, $list.Font, $rect, $foreColor, $flags)
        }
    } catch { }
})

# ----- Click a checkbox cell to toggle it (column 0 = Vibrance, column 2 = Core 0) -----
$list.Add_MouseDown({
    param($sender, $e)
    if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
    $item = $list.GetItemAt($e.X, $e.Y)
    if (-not $item) { return }
    $sub = $item.GetSubItemAt($e.X, $e.Y)
    if (-not $sub) { return }
    $col = $item.SubItems.IndexOf($sub)
    if ($col -ne 0 -and $col -ne 2) { return }

    $name = [string]$item.Tag
    foreach ($a in @($script:Config.Apps)) {
        if (([string]$a.Name) -ieq $name) {
            if ($col -eq 0) {
                $a.Vibrance = (-not [bool]$a.Vibrance)
            } else {
                $cores = @($a.DisabledCores | Where-Object { $null -ne $_ })
                if ($cores -contains 0) {
                    $new = [int[]]@($cores | Where-Object { $_ -ne 0 })
                } else {
                    $new = [int[]]@(@($cores) + 0 | Sort-Object -Unique)
                    if (Test-AllCoresDisabled $new) {
                        [void][System.Windows.Forms.MessageBox]::Show($form, 'At least one core must stay enabled.', 'NV Vibrance Monitor')
                        return
                    }
                }
                $a.DisabledCores = $new
            }
            Set-ItemTexts $item $a
            break
        }
    }
    $list.Invalidate()
    Update-SliderState
    Save-Config
    Check-Apps
})

# ----- Double-click a row (outside the checkbox columns) to edit cores + priority -----
$list.Add_MouseDoubleClick({
    param($sender, $e)
    if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
    $item = $list.GetItemAt($e.X, $e.Y)
    if (-not $item) { return }
    $sub = $item.GetSubItemAt($e.X, $e.Y)
    $col = if ($sub) { $item.SubItems.IndexOf($sub) } else { -1 }
    if ($col -eq 0 -or $col -eq 2) { return }
    Edit-SelectedCoresPriority
})

$btnEdit.Add_Click({ Edit-SelectedCoresPriority })

$list.Add_SelectedIndexChanged({ Update-SliderState })

# ----- Slider: updates every selected app -----
$trk.Add_ValueChanged({
    if ($script:SuppressSlider) { return }
    $v = [int]$trk.Value
    $lblValue.Text = "$v%"
    $names = @($list.SelectedItems | ForEach-Object { [string]$_.Tag })
    if ($names.Count -eq 0) { return }
    foreach ($a in @($script:Config.Apps)) {
        if ($names -contains ([string]$a.Name)) { $a.VibranceLevel = $v }
    }
    foreach ($it in @($list.SelectedItems)) { $it.SubItems[1].Text = "$v%" }
    $list.Invalidate()
    $script:SliderTimer.Stop()
    $script:SliderTimer.Start()
})

$btnAdd.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = 'Select application(s) to monitor'
    $dlg.Filter = 'Applications (*.exe)|*.exe'
    $dlg.Multiselect = $true
    # Start folder: the CS2 folder only while cs2.exe is NOT in the list yet;
    # otherwise (or if CS2 isn't found) the last folder an .exe was picked from.
    $hasCs2 = $false
    foreach ($a in @($script:Config.Apps)) { if (([string]$a.Name) -ieq 'cs2') { $hasCs2 = $true; break } }
    $startDir = $null
    if (-not $hasCs2) {
        try { $startDir = Find-CS2Folder } catch { Write-Log "CS2 folder lookup failed: $($_.Exception.Message)" }
    }
    if (-not $startDir -and $script:Config.LastPickDir -and (Test-Path ([string]$script:Config.LastPickDir))) {
        $startDir = [string]$script:Config.LastPickDir
    }
    if ($startDir) { $dlg.InitialDirectory = $startDir }
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        try { $script:Config.LastPickDir = [System.IO.Path]::GetDirectoryName($dlg.FileNames[0]) } catch { }
        $apps = New-Object System.Collections.ArrayList
        foreach ($a in @($script:Config.Apps)) { [void]$apps.Add($a) }
        foreach ($file in $dlg.FileNames) {
            $name = [System.IO.Path]::GetFileNameWithoutExtension($file)
            $exists = $false
            foreach ($a in $apps) { if (([string]$a.Name) -ieq $name) { $exists = $true; break } }
            if (-not $exists) {
                [void]$apps.Add([pscustomobject]@{
                    Name          = $name
                    Path          = $file
                    DisabledCores = [int[]]@()
                    Priority      = 'Default'
                    Vibrance      = $true
                    VibranceLevel = [int]$script:Config.TargetLevel
                })
            }
        }
        $script:Config.Apps = @($apps)
        Save-Config
        Refresh-List
        Check-Apps
    }
    $dlg.Dispose()
})

$removeAction = {
    if ($list.SelectedItems.Count -gt 0) {
        $names = @($list.SelectedItems | ForEach-Object { [string]$_.Tag })
        $script:Config.Apps = @(@($script:Config.Apps) | Where-Object { $names -notcontains ([string]$_.Name) })
        Save-Config
        Refresh-List
        Check-Apps
    }
}
$btnRemove.Add_Click($removeAction)
$list.Add_KeyDown({ if ($_.KeyCode -eq 'Delete') { & $removeAction } })

# Closing the window just hides it; the app lives in the tray
$form.Add_FormClosing({
    if (-not $script:Exiting) { $_.Cancel = $true; $form.Hide() }
})

# ---------- Tray menu ----------
$showManager = {
    Refresh-List
    $form.Show()
    $form.WindowState = 'Normal'
    $form.Activate()
}

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpen = $menu.Items.Add('Open / Manage list')
$miOpen.Font = New-Object System.Drawing.Font($miOpen.Font, [System.Drawing.FontStyle]::Bold)
$miStartup = New-Object System.Windows.Forms.ToolStripMenuItem('Launch at Startup')
$miStartup.CheckOnClick = $true
$miStartup.Checked = Test-Startup
[void]$menu.Items.Add($miStartup)
$miUpdate = $menu.Items.Add('Check for Updates...')
$miAutoUpdate = New-Object System.Windows.Forms.ToolStripMenuItem('Check for updates at startup')
$miAutoUpdate.CheckOnClick = $true
$miAutoUpdate.Checked = [bool]$script:Config.AutoCheckUpdates
[void]$menu.Items.Add($miAutoUpdate)
[void]$menu.Items.Add('-')
$miExit = $menu.Items.Add('Exit')
$script:Tray.ContextMenuStrip = $menu

$miOpen.Add_Click($showManager)
$miUpdate.Add_Click({ Check-ForUpdate $false })
$miAutoUpdate.Add_Click({
    $script:Config.AutoCheckUpdates = $miAutoUpdate.Checked
    Save-Config
})
$script:Tray.Add_DoubleClick($showManager)
$miStartup.Add_Click({
    try { Set-Startup $miStartup.Checked }
    catch {
        $miStartup.Checked = Test-Startup
        Write-Log "Startup toggle failed: $($_.Exception.Message)"
        [void][System.Windows.Forms.MessageBox]::Show("Failed to update startup setting: $($_.Exception.Message)", 'NV Vibrance Monitor')
    }
})
$miExit.Add_Click({
    $script:Exiting = $true
    $script:Timer.Stop()
    $script:SliderTimer.Stop()
    Save-Config
    if ($script:Active) { Set-Vibrance $false; $script:Active = $false }
    $script:Tray.Visible = $false
    $script:Tray.Dispose()
    $form.Close()
    [System.Windows.Forms.Application]::Exit()
})

# ---------- Monitor loop ----------
$script:Timer = New-Object System.Windows.Forms.Timer
$script:Timer.Interval = $script:PollMs
$script:Timer.Add_Tick({ try { Check-Apps } catch { Write-Log "Tick error: $($_.Exception.Message)" } })

Refresh-List
Write-Log "Started. Watching $(@($script:Config.Apps).Count) app(s)."
Check-Apps
$script:Timer.Start()

# Optional silent update check shortly after startup (tray menu > Check for updates at startup)
if ([bool]$script:Config.AutoCheckUpdates) {
    $script:UpdateTimer = New-Object System.Windows.Forms.Timer
    $script:UpdateTimer.Interval = 15000
    $script:UpdateTimer.Add_Tick({
        $script:UpdateTimer.Stop()
        Check-ForUpdate $true
    })
    $script:UpdateTimer.Start()
}

try {
    [System.Windows.Forms.Application]::Run()
} finally {
    if ($script:Active) { Set-Vibrance $false }   # safety net (e.g. logoff)
    try { $script:Mutex.ReleaseMutex() } catch { }
    Write-Log 'Exited.'
}

