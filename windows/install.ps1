[CmdletBinding()]
param(
    [ValidateRange(50, 100)]
    [int]$MinPercent = 80,

    [ValidateSet('Auto', 'Policy', 'Service', 'Both')]
    [string]$Mode = 'Auto',

    [switch]$Uninstall,
    [switch]$Status
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$InstallDir = 'C:\LegionStability'
$RepoRawBase = 'https://raw.githubusercontent.com/bekxkan/legion-6800h-stability/main/windows'
$ServiceName = 'LegionPowerGuard'
$LegacyTaskName = 'LegionPowerStability'
$ConfigRegPath = 'HKLM:\SOFTWARE\LegionStability'
$PolicyRegPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Power\PowerSettings\893dee8e-2bef-41e0-89c6-b55d0929964c'
$CscPath = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'

$SubProcessor = 'SUB_PROCESSOR'
$ProcMinAlias = 'PROCTHROTTLEMIN'

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-WindowsEditionInfo {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    $editionId = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name EditionID -ErrorAction SilentlyContinue).EditionID
    $sku = [int]$os.OperatingSystemSKU
    # Pro / Enterprise / Education / Workstation SKUs
    $proSkus = @(4, 27, 48, 49, 70, 121, 122, 125, 126, 161, 162)
    $supportsPolicy = ($proSkus -contains $sku) -or ($editionId -match 'Pro|Enterprise|Education|Workstation')
    return [pscustomobject]@{
        Caption        = $os.Caption
        BuildNumber    = $os.BuildNumber
        EditionID      = $editionId
        SKU            = $sku
        SupportsPolicy = $supportsPolicy
    }
}

function Get-AllSchemeGuids {
    $raw = (powercfg /list | Out-String)
    $matches = [regex]::Matches($raw, '[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}')
    return ($matches | ForEach-Object { $_.Value.ToLowerInvariant() } | Select-Object -Unique)
}

function Get-ActivePowerValues {
    $out = (powercfg /q SCHEME_CURRENT $SubProcessor $ProcMinAlias | Out-String)
    $hexMatches = [regex]::Matches($out, '0x[0-9a-fA-F]{8}')
    if ($hexMatches.Count -lt 2) {
        return $null
    }
    $acHex = $hexMatches[$hexMatches.Count - 2].Value
    $dcHex = $hexMatches[$hexMatches.Count - 1].Value
    return [pscustomobject]@{
        ACPercent = [Convert]::ToInt32($acHex, 16)
        DCPercent = [Convert]::ToInt32($dcHex, 16)
        RawOutput = $out
    }
}

function Set-AllSchemesFloor {
    param([int]$Percent)
    foreach ($g in (Get-AllSchemeGuids)) {
        powercfg /setacvalueindex $g $SubProcessor $ProcMinAlias $Percent | Out-Null
        powercfg /setdcvalueindex $g $SubProcessor $ProcMinAlias $Percent | Out-Null
    }
    powercfg /setacvalueindex SCHEME_CURRENT $SubProcessor $ProcMinAlias $Percent | Out-Null
    powercfg /setdcvalueindex SCHEME_CURRENT $SubProcessor $ProcMinAlias $Percent | Out-Null
    powercfg /setactive SCHEME_CURRENT | Out-Null
}

function Get-CStateSummary {
    try {
        $samples = (Get-Counter `
            '\Processor Information(_Total)\% C1 Time', `
            '\Processor Information(_Total)\% C2 Time', `
            '\Processor Information(_Total)\% C3 Time' `
            -SampleInterval 1 -MaxSamples 1 -ErrorAction Stop).CounterSamples
        $c1 = [math]::Round(($samples | Where-Object { $_.Path -like '*% c1 time' }).CookedValue, 2)
        $c2 = [math]::Round(($samples | Where-Object { $_.Path -like '*% c2 time' }).CookedValue, 2)
        $c3 = [math]::Round(($samples | Where-Object { $_.Path -like '*% c3 time' }).CookedValue, 2)
        return [pscustomobject]@{
            Available = $true
            C1        = $c1
            C2        = $c2
            C3        = $c3
            DeepIdle  = (($c2 -ge 1.0) -or ($c3 -ge 1.0))
        }
    } catch {
        return [pscustomobject]@{ Available = $false; C1 = -1; C2 = -1; C3 = -1; DeepIdle = $false }
    }
}

function Remove-GuardService {
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($svc) {
        if ($svc.Status -ne 'Stopped') {
            Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 1
        }
        sc.exe delete $ServiceName | Out-Null
        Start-Sleep -Seconds 1
    }
}

function Remove-LegacyTaskAndFiles {
    $task = Get-ScheduledTask -TaskName $LegacyTaskName -ErrorAction SilentlyContinue
    if ($task) {
        Unregister-ScheduledTask -TaskName $LegacyTaskName -Confirm:$false -ErrorAction SilentlyContinue
        Write-Host "[CLEANUP] Removed legacy scheduled task '$LegacyTaskName'."
    }
    foreach ($old in @('apply-power-floor.ps1', 'Apply_Stability_80pct.bat', 'README_STABILITY.txt')) {
        $p = Join-Path $InstallDir $old
        if (Test-Path -LiteralPath $p) {
            Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
        }
    }
}

function Test-PolicyEnforcement {
    param([int]$Percent)
    $probeVal = [Math]::Max(50, $Percent - 5)
    powercfg /setacvalueindex SCHEME_CURRENT $SubProcessor $ProcMinAlias $probeVal | Out-Null
    powercfg /setactive SCHEME_CURRENT | Out-Null
    Start-Sleep -Milliseconds 300
    $after = Get-ActivePowerValues
    $enforced = ($null -ne $after -and $after.ACPercent -ge $Percent)
    Set-AllSchemesFloor -Percent $Percent
    return $enforced
}

function Show-Status {
    $ed = Get-WindowsEditionInfo
    Write-Host "=== Legion 6800H Stability Status ==="
    Write-Host ("OS       : {0} (Build {1}, Edition={2}, SKU={3})" -f $ed.Caption, $ed.BuildNumber, $ed.EditionID, $ed.SKU)

    $cfgVal = (Get-ItemProperty -Path $ConfigRegPath -Name MinPercent -ErrorAction SilentlyContinue).MinPercent
    Write-Host ("Config   : MinPercent={0}" -f ($(if ($cfgVal) { "$cfgVal%" } else { "not set" })))

    $pol = Get-ItemProperty -Path $PolicyRegPath -ErrorAction SilentlyContinue
    if ($pol) {
        Write-Host ("Policy   : Present (AC={0}%, DC={1}%)" -f $pol.ACSettingIndex, $pol.DCSettingIndex)
    } else {
        Write-Host "Policy   : Not configured"
    }

    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($svc) {
        Write-Host ("Service  : {0} ({1})" -f $ServiceName, $svc.Status)
    } else {
        Write-Host ("Service  : Not installed")
    }

    $legacy = Get-ScheduledTask -TaskName $LegacyTaskName -ErrorAction SilentlyContinue
    if ($legacy) {
        Write-Host ("Legacy   : Scheduled task '{0}' ({1})" -f $LegacyTaskName, $legacy.State)
    }

    $vals = Get-ActivePowerValues
    if ($vals) {
        Write-Host ("Active   : PROCTHROTTLEMIN AC={0}% DC={1}%" -f $vals.ACPercent, $vals.DCPercent)
    } else {
        Write-Host "Active   : Unable to parse PROCTHROTTLEMIN"
    }

    $cs = Get-CStateSummary
    if ($cs.Available) {
        Write-Host ("C-States : C1={0}% | C2={1}% | C3={2}%" -f $cs.C1, $cs.C2, $cs.C3)
        if ($cs.DeepIdle) {
            Write-Warning "Deep C-states (C2/C3 >= 1%) are ACTIVE! Check BIOS: Global C-state Control should be Disabled."
        } else {
            Write-Host "[OK] BIOS Global C-state Control = Disabled appears active (C2/C3 near 0%)."
        }
    }
}

if ($Status) {
    Show-Status
    return
}

if (-not (Test-IsAdmin)) {
    Write-Error "Please run PowerShell as Administrator."
    return
}

if ($Uninstall) {
    Write-Host "=== Uninstalling Legion 6800H Stability Guard ==="
    Remove-GuardService
    Remove-LegacyTaskAndFiles
    if (Test-Path -LiteralPath $PolicyRegPath) {
        Remove-Item -LiteralPath $PolicyRegPath -Force -ErrorAction SilentlyContinue
        Write-Host "[CLEANUP] Removed PowerSettings policy key."
    }
    if (Test-Path -LiteralPath $ConfigRegPath) {
        Remove-Item -LiteralPath $ConfigRegPath -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "[CLEANUP] Removed HKLM:\SOFTWARE\LegionStability."
    }
    Write-Host "[DONE] Guard removed. Files in $InstallDir (if any remain) can be deleted manually."
    return
}

Write-Host "=== Installing Legion 6800H Stability Guard (Mode=$Mode, MinPercent=$MinPercent%) ==="
$ed = Get-WindowsEditionInfo
Write-Host ("OS: {0} (Edition={1}, SupportsPolicy={2})" -f $ed.Caption, $ed.EditionID, $ed.SupportsPolicy)

New-Item -Path $InstallDir -ItemType Directory -Force | Out-Null
New-Item -Path $ConfigRegPath -Force | Out-Null
New-ItemProperty -Path $ConfigRegPath -Name 'MinPercent' -Value $MinPercent -PropertyType DWord -Force | Out-Null

$scriptPath = $MyInvocation.MyCommand.Path
$scriptRoot = if ([string]::IsNullOrWhiteSpace($scriptPath)) { '' } else { Split-Path -Parent $scriptPath }
if ([string]::IsNullOrWhiteSpace($scriptRoot)) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Write-Host "[NET] Downloading latest scripts from GitHub..."
}
foreach ($fileName in @('LegionPowerGuard.cs', 'install.ps1', 'Check_Status.bat', 'Uninstall_Windows.bat')) {
    $dst = Join-Path $InstallDir $fileName
    $copied = $false
    if (-not [string]::IsNullOrWhiteSpace($scriptRoot)) {
        $src = Join-Path $scriptRoot $fileName
        if ($src -eq $dst) {
            $copied = $true
        } elseif (Test-Path -LiteralPath $src) {
            Copy-Item -LiteralPath $src -Destination $dst -Force
            $copied = $true
        }
    }
    if (-not $copied) {
        Invoke-WebRequest -UseBasicParsing -Uri "$RepoRawBase/$fileName" -OutFile $dst
    }
}

Remove-LegacyTaskAndFiles
Set-AllSchemesFloor -Percent $MinPercent

$usePolicy = $false
$useService = $false
$policyEnforced = $false

if ($Mode -eq 'Policy') {
    $usePolicy = $true
} elseif ($Mode -eq 'Service') {
    $useService = $true
} elseif ($Mode -eq 'Both') {
    $usePolicy = $true
    $useService = $true
} else {
    if ($ed.SupportsPolicy) {
        $usePolicy = $true
    } else {
        $useService = $true
    }
}

if ($usePolicy) {
    # Temporarily stop guard service if running while probing pure Policy behavior
    if ($Mode -eq 'Auto') {
        $existingSvc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if ($existingSvc -and $existingSvc.Status -eq 'Running') {
            Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 1
        }
    }

    New-Item -Path $PolicyRegPath -Force | Out-Null
    New-ItemProperty -Path $PolicyRegPath -Name 'ACSettingIndex' -Value $MinPercent -PropertyType DWord -Force | Out-Null
    New-ItemProperty -Path $PolicyRegPath -Name 'DCSettingIndex' -Value $MinPercent -PropertyType DWord -Force | Out-Null
    powercfg /setactive SCHEME_CURRENT | Out-Null

    $policyEnforced = Test-PolicyEnforcement -Percent $MinPercent
    if ($policyEnforced) {
        Write-Host "[OK] Windows Power Policy strictly enforced MinPercent=$MinPercent%."
    } else {
        Write-Host "[INFO] Windows Power Policy did not block powercfg lowering to $($MinPercent - 5)%."
        if ($Mode -eq 'Auto') {
            Remove-Item -LiteralPath $PolicyRegPath -Force -ErrorAction SilentlyContinue
            $useService = $true
        }
    }
} else {
    if (Test-Path -LiteralPath $PolicyRegPath) {
        Remove-Item -LiteralPath $PolicyRegPath -Force -ErrorAction SilentlyContinue
    }
}

if ($useService) {
    if (-not (Test-Path -LiteralPath $CscPath)) {
        throw "Built-in .NET compiler not found at $CscPath"
    }
    $csPath = Join-Path $InstallDir 'LegionPowerGuard.cs'
    $exePath = Join-Path $InstallDir 'LegionPowerGuard.exe'
    if (-not (Test-Path -LiteralPath $csPath)) {
        throw "Source file missing: $csPath"
    }

    Remove-GuardService
    Write-Host "[BUILD] Compiling LegionPowerGuard.exe locally via csc.exe..."
    $cscOut = & $CscPath /nologo /target:exe /optimize+ /out:$exePath /reference:System.ServiceProcess.dll $csPath 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $exePath)) {
        throw ("csc.exe compilation failed:`n" + ($cscOut -join "`n"))
    }
    Write-Host "[OK] Compiled $exePath ($((Get-Item $exePath).Length) bytes)."

    $binQuoted = "`"$exePath`""
    sc.exe create $ServiceName binPath= $binQuoted start= auto DisplayName= "Legion 6800H Power Floor Guard" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "sc.exe create failed with exit code $LASTEXITCODE"
    }
    sc.exe description $ServiceName "Keeps PROCTHROTTLEMIN >= $MinPercent% on all power schemes for Ryzen 7 6800H stability." | Out-Null
    sc.exe failure $ServiceName reset= 86400 actions= restart/5000/restart/10000/restart/30000 | Out-Null

    Start-Service -Name $ServiceName
    Start-Sleep -Seconds 1
    $svc = Get-Service -Name $ServiceName
    if ($svc.Status -ne 'Running') {
        throw "Service $ServiceName failed to stay Running (status=$($svc.Status))."
    }
    Write-Host "[OK] Service '$ServiceName' is Running."

    # Live self-test: safely lower AC to ($MinPercent - 5)% and verify auto-restoration
    $probeVal = [Math]::Max(50, $MinPercent - 5)
    Write-Host "[TEST] Probing live service restoration ($probeVal% -> $MinPercent%)..."
    powercfg /setacvalueindex SCHEME_CURRENT $SubProcessor $ProcMinAlias $probeVal | Out-Null
    powercfg /setactive SCHEME_CURRENT | Out-Null

    $restored = $false
    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Milliseconds 250
        $cur = Get-ActivePowerValues
        if ($null -ne $cur -and $cur.ACPercent -ge $MinPercent -and $cur.DCPercent -ge $MinPercent) {
            $restored = $true
            break
        }
    }
    if (-not $restored) {
        Set-AllSchemesFloor -Percent $MinPercent
        throw "Live service self-test did not restore PROCTHROTTLEMIN to $MinPercent% within 3.75s."
    }
    Write-Host "[OK] Live self-test passed: service instantaneously restored PROCTHROTTLEMIN to >= $MinPercent%."
} elseif ($Mode -eq 'Auto') {
    Remove-GuardService
}

Write-Host ""
Show-Status
