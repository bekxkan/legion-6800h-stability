[CmdletBinding()]
param(
    [ValidateRange(50, 100)]
    [int]$MinPercent = 80,

    [ValidateSet('Auto', 'Policy', 'Service', 'Both')]
    [string]$Mode = 'Auto',

    [switch]$NoSleepGuard,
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
$FlyoutRegPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\FlyoutMenuSettings'
$CscPath = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'

$SubProcessor = 'SUB_PROCESSOR'
$ProcMinAlias = 'PROCTHROTTLEMIN'
$ProcMin1Guid = '893dee8e-2bef-41e0-89c6-b55d0929964d'
$ProcMin2Guid = '893dee8e-2bef-41e0-89c6-b55d0929964e'
$CpMinCoresGuid = '0cc5b647-c1df-4637-891a-dec35c318583'
$SubEnergySaver = 'SUB_ENERGYSAVER'
$EsBattThresholdGuid = 'e69653ca-cf7f-4f05-aa73-cb833fa90ad4'
$EsPolicyGuid = '5c5bb349-ad29-4ee2-9d0b-2b25270f7a81'
$OverlayBetterBatteryGuid = '961cc777-2547-4f9d-8174-7d86181b8a7a'
$OverlayMaxPerfGuid = 'ded574b5-45a0-4f42-8737-46345c09c238'
$OverlayHighPerfGuid = '3af9b8d9-7c97-431d-ad78-34a8bfea439f'
$SubSleep = 'SUB_SLEEP'
$StandbyIdleGuid = '29f6c1db-86da-48c5-9fdb-f2b67b1f44da'
$UnattendSleepGuid = '7bc4a2f9-d8fc-4469-b07b-33eb785aaca0'
$AllowStandbyGuid = 'abfc2519-3608-4c2a-94ea-171b0ed546ab'
$SubVideo = 'SUB_VIDEO'
$VideoIdleGuid = '3c0bc021-c8a8-4e07-a973-6b14cbcb2b7e'
$VideoConLockGuid = '8ec4b3a5-6868-48c2-be75-4f3044be88a7'
$SubButtons = 'SUB_BUTTONS'
$LidActionGuid = '5ca83367-6e45-459f-a27b-476b1d01c936'
$PButtonActionGuid = '7648efa3-dd9c-4e3e-b566-50f929386280'
$SButtonActionGuid = '96996bc0-ad50-47ec-923b-6f41874dd9eb'
$UiButtonActionGuid = 'a7066653-8d6c-40a8-910e-a1f54b84c7e5'
$SubBattery = 'SUB_BATTERY'
$BatLevelLowGuid = '8183ba9a-e910-48da-8769-14ae6dc1170a'
$BatLevelReserveGuid = 'f3c5027d-cd16-4930-aa6b-90db844a8f00'
$BatLevelCritGuid = '9a66d8d7-4ff7-4ef9-b5a2-5a326ca2a469'
$BatActionLowGuid = 'd8742dcb-3e6a-4b3c-b3fe-374623cdcf06'
$BatActionCritGuid = '637ea02f-bbcb-4015-8e2c-a1c7b9c0b546'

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

function Get-PowerSettingValues {
    param(
        [string]$Scheme = 'SCHEME_CURRENT',
        [string]$SubGroup,
        [string]$Setting
    )
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = (& powercfg /qh $Scheme $SubGroup $Setting 2>$null | Out-String)
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if ($exitCode -ne 0 -or [string]::IsNullOrWhiteSpace($out)) {
        return $null
    }
    $hexMatches = [regex]::Matches($out, '0x[0-9a-fA-F]{8}')
    if ($hexMatches.Count -lt 2) {
        return $null
    }
    $acVal = [Convert]::ToUInt32($hexMatches[$hexMatches.Count - 2].Value, 16)
    $dcVal = [Convert]::ToUInt32($hexMatches[$hexMatches.Count - 1].Value, 16)
    return [pscustomobject]@{
        AC = $acVal
        DC = $dcVal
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

function Apply-SchemeGuards {
    param(
        [int]$Percent,
        [bool]$GuardSleep
    )
    Set-AllSchemesFloor -Percent $Percent

    $schemes = @(Get-AllSchemeGuids)
    if ($schemes -notcontains 'SCHEME_CURRENT') {
        $schemes += 'SCHEME_CURRENT'
    }

    # Patch Windows 11 Power Mode overlay schemes (not listed by powercfg /list)
    foreach ($ov in @($OverlayBetterBatteryGuid, $OverlayMaxPerfGuid, $OverlayHighPerfGuid)) {
        $ovMin = Get-PowerSettingValues -Scheme $ov -SubGroup $SubProcessor -Setting $ProcMinAlias
        if ($null -ne $ovMin) {
            $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            & powercfg /setacvalueindex $ov $SubProcessor $ProcMinAlias $Percent 2>$null | Out-Null
            & powercfg /setdcvalueindex $ov $SubProcessor $ProcMinAlias $Percent 2>$null | Out-Null
            $ErrorActionPreference = $prevEap
        }
        $ovCp = Get-PowerSettingValues -Scheme $ov -SubGroup $SubProcessor -Setting $CpMinCoresGuid
        if ($null -ne $ovCp) {
            $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            & powercfg /setacvalueindex $ov $SubProcessor $CpMinCoresGuid 100 2>$null | Out-Null
            & powercfg /setdcvalueindex $ov $SubProcessor $CpMinCoresGuid 100 2>$null | Out-Null
            $ErrorActionPreference = $prevEap
        }
    }

    if ($GuardSleep) {
        powercfg /hibernate on | Out-Null
    }

    foreach ($g in $schemes) {
        # Disable Core Parking on both AC and DC so Core 3 stays pinned cleanly
        powercfg /setacvalueindex $g $SubProcessor $CpMinCoresGuid 100 | Out-Null
        powercfg /setdcvalueindex $g $SubProcessor $CpMinCoresGuid 100 | Out-Null

        # Raise extra processor class minimums if present
        foreach ($pmGuid in @($ProcMin1Guid, $ProcMin2Guid)) {
            $pmCur = Get-PowerSettingValues -Scheme $g -SubGroup $SubProcessor -Setting $pmGuid
            if ($null -ne $pmCur) {
                $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
                & powercfg /setacvalueindex $g $SubProcessor $pmGuid $Percent 2>$null | Out-Null
                & powercfg /setdcvalueindex $g $SubProcessor $pmGuid $Percent 2>$null | Out-Null
                $ErrorActionPreference = $prevEap
            }
        }

        # Disable automatic Windows Energy Saver (which activates Better Battery overlay at 30%)
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        & powercfg /setacvalueindex $g $SubEnergySaver $EsBattThresholdGuid 0 2>$null | Out-Null
        & powercfg /setdcvalueindex $g $SubEnergySaver $EsBattThresholdGuid 0 2>$null | Out-Null
        & powercfg /setacvalueindex $g $SubEnergySaver $EsPolicyGuid 0 2>$null | Out-Null
        & powercfg /setdcvalueindex $g $SubEnergySaver $EsPolicyGuid 0 2>$null | Out-Null
        $ErrorActionPreference = $prevEap

        # Patch Windows 11 Power Mode overlay schemes (not listed by powercfg /list)
    foreach ($ov in @($OverlayBetterBatteryGuid, $OverlayMaxPerfGuid, $OverlayHighPerfGuid)) {
        $ovMin = Get-PowerSettingValues -Scheme $ov -SubGroup $SubProcessor -Setting $ProcMinAlias
        if ($null -ne $ovMin) {
            $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            & powercfg /setacvalueindex $ov $SubProcessor $ProcMinAlias $Percent 2>$null | Out-Null
            & powercfg /setdcvalueindex $ov $SubProcessor $ProcMinAlias $Percent 2>$null | Out-Null
            $ErrorActionPreference = $prevEap
        }
        $ovCp = Get-PowerSettingValues -Scheme $ov -SubGroup $SubProcessor -Setting $CpMinCoresGuid
        if ($null -ne $ovCp) {
            $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            & powercfg /setacvalueindex $ov $SubProcessor $CpMinCoresGuid 100 2>$null | Out-Null
            & powercfg /setdcvalueindex $ov $SubProcessor $CpMinCoresGuid 100 2>$null | Out-Null
            $ErrorActionPreference = $prevEap
        }
    }

    if ($GuardSleep) {
            # Block all automatic S0 Modern Standby entry timers and standby permission
            foreach ($pair in @(
                @($SubSleep, $StandbyIdleGuid),
                @($SubSleep, $UnattendSleepGuid),
                @($SubSleep, $AllowStandbyGuid),
                @($SubVideo, $VideoIdleGuid),
                @($SubVideo, $VideoConLockGuid)
            )) {
                powercfg /setacvalueindex $g $pair[0] $pair[1] 0 | Out-Null
                powercfg /setdcvalueindex $g $pair[0] $pair[1] 0 | Out-Null
            }

            # Remap Sleep actions to Hibernate ONLY (never overwrite Do Nothing=0 or Shut Down=3)
            foreach ($btnGuid in @($LidActionGuid, $PButtonActionGuid, $SButtonActionGuid)) {
                $cur = Get-PowerSettingValues -Scheme $g -SubGroup $SubButtons -Setting $btnGuid
                if ($null -ne $cur) {
                    if ($cur.AC -eq 1) { powercfg /setacvalueindex $g $SubButtons $btnGuid 2 | Out-Null }
                    if ($cur.DC -eq 1) { powercfg /setdcvalueindex $g $SubButtons $btnGuid 2 | Out-Null }
                }
            }
            $ui = Get-PowerSettingValues -Scheme $g -SubGroup $SubButtons -Setting $UiButtonActionGuid
            if ($null -ne $ui) {
                if ($ui.AC -eq 0) { powercfg /setacvalueindex $g $SubButtons $UiButtonActionGuid 1 | Out-Null }
                if ($ui.DC -eq 0) { powercfg /setdcvalueindex $g $SubButtons $UiButtonActionGuid 1 | Out-Null }
            }
            $batLow = Get-PowerSettingValues -Scheme $g -SubGroup $SubBattery -Setting $BatActionLowGuid
            if ($null -ne $batLow) {
                if ($batLow.AC -eq 1) { powercfg /setacvalueindex $g $SubBattery $BatActionLowGuid 2 | Out-Null }
                if ($batLow.DC -eq 1) { powercfg /setdcvalueindex $g $SubBattery $BatActionLowGuid 2 | Out-Null }
            }
            $batCrit = Get-PowerSettingValues -Scheme $g -SubGroup $SubBattery -Setting $BatActionCritGuid
            if ($null -ne $batCrit) {
                if ($batCrit.AC -eq 0 -or $batCrit.AC -eq 1) { powercfg /setacvalueindex $g $SubBattery $BatActionCritGuid 2 | Out-Null }
                if ($batCrit.DC -eq 0 -or $batCrit.DC -eq 1) { powercfg /setdcvalueindex $g $SubBattery $BatActionCritGuid 2 | Out-Null }
            }

            # Ensure safe critical battery hibernate threshold on DC (Low >= Reserve >= Crit)
            $lvlLow = Get-PowerSettingValues -Scheme $g -SubGroup $SubBattery -Setting $BatLevelLowGuid
            $lvlRes = Get-PowerSettingValues -Scheme $g -SubGroup $SubBattery -Setting $BatLevelReserveGuid
            $lvlCrit = Get-PowerSettingValues -Scheme $g -SubGroup $SubBattery -Setting $BatLevelCritGuid
            if ($null -ne $lvlCrit -and $lvlCrit.DC -lt 7) {
                $newLow = if ($null -ne $lvlLow -and $lvlLow.DC -gt 12) { [int]$lvlLow.DC } else { 12 }
                $newRes = if ($null -ne $lvlRes -and $lvlRes.DC -gt 10) { [int]$lvlRes.DC } else { 10 }
                powercfg /setdcvalueindex $g $SubBattery $BatLevelLowGuid $newLow | Out-Null
                powercfg /setdcvalueindex $g $SubBattery $BatLevelReserveGuid $newRes | Out-Null
                powercfg /setdcvalueindex $g $SubBattery $BatLevelCritGuid 7 | Out-Null
            }
        }
    }

    # Patch Windows 11 Power Mode overlay schemes (not listed by powercfg /list)
    foreach ($ov in @($OverlayBetterBatteryGuid, $OverlayMaxPerfGuid, $OverlayHighPerfGuid)) {
        $ovMin = Get-PowerSettingValues -Scheme $ov -SubGroup $SubProcessor -Setting $ProcMinAlias
        if ($null -ne $ovMin) {
            $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            & powercfg /setacvalueindex $ov $SubProcessor $ProcMinAlias $Percent 2>$null | Out-Null
            & powercfg /setdcvalueindex $ov $SubProcessor $ProcMinAlias $Percent 2>$null | Out-Null
            $ErrorActionPreference = $prevEap
        }
        $ovCp = Get-PowerSettingValues -Scheme $ov -SubGroup $SubProcessor -Setting $CpMinCoresGuid
        if ($null -ne $ovCp) {
            $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            & powercfg /setacvalueindex $ov $SubProcessor $CpMinCoresGuid 100 2>$null | Out-Null
            & powercfg /setdcvalueindex $ov $SubProcessor $CpMinCoresGuid 100 2>$null | Out-Null
            $ErrorActionPreference = $prevEap
        }
    }

    if ($GuardSleep) {
        New-Item -Path $FlyoutRegPath -Force | Out-Null
        New-ItemProperty -Path $FlyoutRegPath -Name 'ShowSleepOption' -Value 0 -PropertyType DWord -Force | Out-Null
        New-ItemProperty -Path $FlyoutRegPath -Name 'ShowHibernateOption' -Value 1 -PropertyType DWord -Force | Out-Null
    }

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

    $cfg = Get-ItemProperty -Path $ConfigRegPath -ErrorAction SilentlyContinue
    $cfgVal = if ($cfg) { $cfg.MinPercent } else { $null }
    $guardSleep = if ($cfg -and $null -ne $cfg.GuardModernStandby) { ([int]$cfg.GuardModernStandby -ne 0) } else { $true }
    $guardParking = if ($cfg -and $null -ne $cfg.GuardCoreParking) { ([int]$cfg.GuardCoreParking -ne 0) } else { $true }
    $guardEs = if ($cfg -and $null -ne $cfg.GuardEnergySaver) { ([int]$cfg.GuardEnergySaver -ne 0) } else { $true }
    Write-Host ("Config   : MinPercent={0}, GuardModernStandby={1}, GuardCoreParking={2}, GuardEnergySaver={3}" -f ($(if ($cfgVal) { "$cfgVal%" } else { "not set" })), $guardSleep, $guardParking, $guardEs)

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

    $cp = Get-PowerSettingValues -SubGroup $SubProcessor -Setting $CpMinCoresGuid
    if ($cp) {
        Write-Host ("Parking  : CPMINCORES AC={0}% DC={1}%" -f $cp.AC, $cp.DC)
        if ($guardParking -and ($cp.AC -lt 100 -or $cp.DC -lt 100)) {
            Write-Warning "Core parking is enabled (CPMINCORES < 100%)."
        }
    }

    $esThr = Get-PowerSettingValues -SubGroup $SubEnergySaver -Setting $EsBattThresholdGuid
    $esPol = Get-PowerSettingValues -SubGroup $SubEnergySaver -Setting $EsPolicyGuid
    $esState = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' -Name EnergySaverState -ErrorAction SilentlyContinue).EnergySaverState
    $ovMin = Get-PowerSettingValues -Scheme $OverlayBetterBatteryGuid -SubGroup $SubProcessor -Setting $ProcMinAlias
    $ovCp  = Get-PowerSettingValues -Scheme $OverlayBetterBatteryGuid -SubGroup $SubProcessor -Setting $CpMinCoresGuid
    $minTarget = if ($cfgVal) { [int]$cfgVal } else { 80 }
    if ($esThr -and $esPol) {
        Write-Host ("EnergySvr: ESBATTTHRESHOLD={0}/{1} ESPOLICY={2}/{3} EnergySaverState={4}" -f $esThr.AC, $esThr.DC, $esPol.AC, $esPol.DC, $esState)
    }
    if ($ovMin -or $ovCp) {
        Write-Host ("Overlay  : 961cc777 PROCTHROTTLEMIN={0}/{1}% CPMINCORES={2}/{3}% (AC/DC)" -f ($(if ($ovMin) { $ovMin.AC } else { '?' })), ($(if ($ovMin) { $ovMin.DC } else { '?' })), ($(if ($ovCp) { $ovCp.AC } else { '?' })), ($(if ($ovCp) { $ovCp.DC } else { '?' })))
    }
    $esWarnings = @()
    if ($esThr -and ($esThr.AC -ne 0 -or $esThr.DC -ne 0)) { $esWarnings += 'ESBATTTHRESHOLD!=0' }
    if ($esPol -and ($esPol.AC -ne 0 -or $esPol.DC -ne 0)) { $esWarnings += 'ESPOLICY!=0' }
    if ($ovMin -and ($ovMin.AC -lt $minTarget -or $ovMin.DC -lt $minTarget)) { $esWarnings += "Overlay961cc777.PROCTHROTTLEMIN<$minTarget" }
    if ($ovCp  -and ($ovCp.AC  -lt 100 -or $ovCp.DC  -lt 100)) { $esWarnings += 'Overlay961cc777.CPMINCORES<100' }
    if ($esWarnings.Count -gt 0) {
        Write-Warning ("Energy Saver / Power Mode overlay exposure: " + ($esWarnings -join ', '))
    } else {
        Write-Host "[OK] Energy Saver & Power Mode overlays are protected."
    }

    try {
        $pSamples = (Get-Counter '\Processor Information(_Total)\% Processor Performance', '\Processor Information(0,6)\% Processor Performance' -SampleInterval 1 -MaxSamples 1 -ErrorAction Stop).CounterSamples
        $pTot = [math]::Round(($pSamples | Where-Object { $_.Path -like '*(_total)*' }).CookedValue, 1)
        $pC3  = [math]::Round(($pSamples | Where-Object { $_.Path -like '*(0,6)*' }).CookedValue, 1)
        Write-Host ("Perf     : Total={0}% | Core3(0,6)={1}%" -f $pTot, $pC3)
    } catch {}

    $stby = Get-PowerSettingValues -SubGroup $SubSleep -Setting $StandbyIdleGuid
    $unat = Get-PowerSettingValues -SubGroup $SubSleep -Setting $UnattendSleepGuid
    $alw  = Get-PowerSettingValues -SubGroup $SubSleep -Setting $AllowStandbyGuid
    $vid  = Get-PowerSettingValues -SubGroup $SubVideo -Setting $VideoIdleGuid
    $vlck = Get-PowerSettingValues -SubGroup $SubVideo -Setting $VideoConLockGuid
    $lid  = Get-PowerSettingValues -SubGroup $SubButtons -Setting $LidActionGuid
    $pbtn = Get-PowerSettingValues -SubGroup $SubButtons -Setting $PButtonActionGuid
    $sbtn = Get-PowerSettingValues -SubGroup $SubButtons -Setting $SButtonActionGuid
    $ubtn = Get-PowerSettingValues -SubGroup $SubButtons -Setting $UiButtonActionGuid
    $bcritL = Get-PowerSettingValues -SubGroup $SubBattery -Setting $BatLevelCritGuid
    $bcritA = Get-PowerSettingValues -SubGroup $SubBattery -Setting $BatActionCritGuid
    $fly = Get-ItemProperty -Path $FlyoutRegPath -ErrorAction SilentlyContinue
    $showSleep = if ($fly -and $null -ne $fly.ShowSleepOption) { $fly.ShowSleepOption } else { 'unset' }
    $showHib   = if ($fly -and $null -ne $fly.ShowHibernateOption) { $fly.ShowHibernateOption } else { 'unset' }

    if ($stby -and $unat -and $alw -and $vid -and $vlck) {
        Write-Host ("Standby  : STANDBYIDLE={0}/{1} UNATTENDSLEEP={2}/{3} ALLOWSTANDBY={4}/{5} VIDEOIDLE={6}/{7} VIDEOCONLOCK={8}/{9} (AC/DC)" -f $stby.AC, $stby.DC, $unat.AC, $unat.DC, $alw.AC, $alw.DC, $vid.AC, $vid.DC, $vlck.AC, $vlck.DC)
    }
    if ($lid -and $pbtn -and $sbtn -and $ubtn) {
        Write-Host ("Buttons  : LID={0}/{1} PBTN={2}/{3} SBTN={4}/{5} UIBTN={6}/{7} (AC/DC)" -f $lid.AC, $lid.DC, $pbtn.AC, $pbtn.DC, $sbtn.AC, $sbtn.DC, $ubtn.AC, $ubtn.DC)
    }
    if ($bcritL -and $bcritA) {
        Write-Host ("Battery  : BATLEVELCRIT DC={0}% BATACTIONCRIT DC={1}" -f $bcritL.DC, $bcritA.DC)
    }
    Write-Host ("StartMenu: ShowSleepOption={0}, ShowHibernateOption={1}" -f $showSleep, $showHib)

    $s0Warnings = @()
    if ($stby -and ($stby.AC -ne 0 -or $stby.DC -ne 0)) { $s0Warnings += 'STANDBYIDLE!=0' }
    if ($unat -and ($unat.AC -ne 0 -or $unat.DC -ne 0)) { $s0Warnings += 'UNATTENDSLEEP!=0' }
    if ($alw  -and ($alw.AC  -ne 0 -or $alw.DC  -ne 0)) { $s0Warnings += 'ALLOWSTANDBY!=0' }
    if ($vid  -and ($vid.AC  -ne 0 -or $vid.DC  -ne 0)) { $s0Warnings += 'VIDEOIDLE!=0' }
    if ($vlck -and ($vlck.AC -ne 0 -or $vlck.DC -ne 0)) { $s0Warnings += 'VIDEOCONLOCK!=0' }
    if ($lid  -and ($lid.AC  -eq 1 -or $lid.DC  -eq 1)) { $s0Warnings += 'LIDACTION=Sleep' }
    if ($pbtn -and ($pbtn.AC -eq 1 -or $pbtn.DC -eq 1)) { $s0Warnings += 'PBUTTONACTION=Sleep' }
    if ($sbtn -and ($sbtn.AC -eq 1 -or $sbtn.DC -eq 1)) { $s0Warnings += 'SBUTTONACTION=Sleep' }
    if ($ubtn -and ($ubtn.AC -eq 0 -or $ubtn.DC -eq 0)) { $s0Warnings += 'UIBUTTON_ACTION=Sleep' }
    $hibFile = Test-Path -LiteralPath 'C:\hiberfil.sys'
    $hibEnabled = ((Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' -Name HibernateEnabled -ErrorAction SilentlyContinue).HibernateEnabled -eq 1) -or $hibFile
    if (-not $hibEnabled) { $s0Warnings += 'HibernateDisabled' }
    if ($s0Warnings.Count -gt 0) {
        Write-Warning ("S0 Modern Standby entry path(s) open: " + ($s0Warnings -join ', '))
    } else {
        Write-Host "[OK] S0 Modern Standby entry paths are blocked (Hibernate enabled)."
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
    if (Test-Path -LiteralPath $FlyoutRegPath) {
        New-ItemProperty -Path $FlyoutRegPath -Name 'ShowSleepOption' -Value 1 -PropertyType DWord -Force | Out-Null
        Write-Host "[CLEANUP] Restored Start Menu ShowSleepOption=1."
    }
    powercfg /setacvalueindex SCHEME_CURRENT $SubSleep $AllowStandbyGuid 1 | Out-Null
    powercfg /setdcvalueindex SCHEME_CURRENT $SubSleep $AllowStandbyGuid 1 | Out-Null
    powercfg /setactive SCHEME_CURRENT | Out-Null
    Write-Host "[INFO] Restored ALLOWSTANDBY=1 on active scheme. Power scheme timeouts, Energy Saver, and overlay values can be reset via 'powercfg -restoredefaultschemes'."
    Write-Host "[DONE] Guard removed. Files in $InstallDir (if any remain) can be deleted manually."
    return
}

$GuardModernStandby = (-not $NoSleepGuard)
Write-Host "=== Installing Legion 6800H Stability Guard (Mode=$Mode, MinPercent=$MinPercent%, GuardModernStandby=$GuardModernStandby) ==="
$ed = Get-WindowsEditionInfo
Write-Host ("OS: {0} (Edition={1}, SupportsPolicy={2})" -f $ed.Caption, $ed.EditionID, $ed.SupportsPolicy)

New-Item -Path $InstallDir -ItemType Directory -Force | Out-Null
New-Item -Path $ConfigRegPath -Force | Out-Null
New-ItemProperty -Path $ConfigRegPath -Name 'MinPercent' -Value $MinPercent -PropertyType DWord -Force | Out-Null
New-ItemProperty -Path $ConfigRegPath -Name 'GuardModernStandby' -Value ([int]$GuardModernStandby) -PropertyType DWord -Force | Out-Null
New-ItemProperty -Path $ConfigRegPath -Name 'GuardCoreParking' -Value 1 -PropertyType DWord -Force | Out-Null
New-ItemProperty -Path $ConfigRegPath -Name 'GuardEnergySaver' -Value 1 -PropertyType DWord -Force | Out-Null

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
Apply-SchemeGuards -Percent $MinPercent -GuardSleep $GuardModernStandby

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
    # Policy only covers PROCTHROTTLEMIN, not overlays, Energy Saver, Core Parking, or Modern Standby.
    $useService = $true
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
        Apply-SchemeGuards -Percent $MinPercent -GuardSleep $GuardModernStandby
        throw "Live service self-test did not restore PROCTHROTTLEMIN to $MinPercent% within 3.75s."
    }
    Write-Host "[OK] Live self-test passed: service instantaneously restored PROCTHROTTLEMIN to >= $MinPercent%."

    if ($GuardModernStandby) {
        Write-Host "[TEST] Probing live service restoration (STANDBYIDLE DC 600 -> 0)..."
        powercfg /setdcvalueindex SCHEME_CURRENT $SubSleep $StandbyIdleGuid 600 | Out-Null
        powercfg /setactive SCHEME_CURRENT | Out-Null

        $restoredSleep = $false
        for ($i = 0; $i -lt 15; $i++) {
            Start-Sleep -Milliseconds 250
            $curSleep = Get-PowerSettingValues -SubGroup $SubSleep -Setting $StandbyIdleGuid
            if ($null -ne $curSleep -and $curSleep.AC -eq 0 -and $curSleep.DC -eq 0) {
                $restoredSleep = $true
                break
            }
        }
        if (-not $restoredSleep) {
            Apply-SchemeGuards -Percent $MinPercent -GuardSleep $GuardModernStandby
            throw "Live service self-test did not restore STANDBYIDLE DC to 0 within 3.75s."
        }
        Write-Host "[OK] Live self-test passed: service restored STANDBYIDLE DC back to 0."
    }

    Write-Host "[TEST] Probing live service restoration (CPMINCORES DC 50 -> 100)..."
    powercfg /setdcvalueindex SCHEME_CURRENT $SubProcessor $CpMinCoresGuid 50 | Out-Null
    powercfg /setactive SCHEME_CURRENT | Out-Null

    $restoredParking = $false
    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Milliseconds 250
        $curCp = Get-PowerSettingValues -SubGroup $SubProcessor -Setting $CpMinCoresGuid
        if ($null -ne $curCp -and $curCp.AC -ge 100 -and $curCp.DC -ge 100) {
            $restoredParking = $true
            break
        }
    }
    if (-not $restoredParking) {
        Apply-SchemeGuards -Percent $MinPercent -GuardSleep $GuardModernStandby
        throw "Live service self-test did not restore CPMINCORES DC to 100 within 3.75s."
    }
    Write-Host "[OK] Live self-test passed: service restored CPMINCORES DC back to 100%."

    Write-Host "[TEST] Probing live service restoration (ESBATTTHRESHOLD DC 20 -> 0)..."
    $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    & powercfg /setdcvalueindex SCHEME_CURRENT $SubEnergySaver $EsBattThresholdGuid 20 2>$null | Out-Null
    & powercfg /setactive SCHEME_CURRENT | Out-Null
    $ErrorActionPreference = $prevEap

    $restoredEs = $false
    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Milliseconds 250
        $curEs = Get-PowerSettingValues -SubGroup $SubEnergySaver -Setting $EsBattThresholdGuid
        if ($null -ne $curEs -and $curEs.AC -eq 0 -and $curEs.DC -eq 0) {
            $restoredEs = $true
            break
        }
    }
    if (-not $restoredEs) {
        Apply-SchemeGuards -Percent $MinPercent -GuardSleep $GuardModernStandby
        throw "Live service self-test did not restore ESBATTTHRESHOLD DC to 0 within 3.75s."
    }
    Write-Host "[OK] Live self-test passed: service restored ESBATTTHRESHOLD DC back to 0."

    $ovProbe = Get-PowerSettingValues -Scheme $OverlayBetterBatteryGuid -SubGroup $SubProcessor -Setting $ProcMinAlias
    if ($null -ne $ovProbe) {
        Write-Host "[TEST] Probing live service restoration (Overlay 961cc777 PROCTHROTTLEMIN DC $probeVal% -> $MinPercent%)..."
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        & powercfg /setdcvalueindex $OverlayBetterBatteryGuid $SubProcessor $ProcMinAlias $probeVal 2>$null | Out-Null
        & powercfg /setactive SCHEME_CURRENT | Out-Null
        $ErrorActionPreference = $prevEap

        $restoredOv = $false
        for ($i = 0; $i -lt 15; $i++) {
            Start-Sleep -Milliseconds 250
            $curOv = Get-PowerSettingValues -Scheme $OverlayBetterBatteryGuid -SubGroup $SubProcessor -Setting $ProcMinAlias
            if ($null -ne $curOv -and $curOv.AC -ge $MinPercent -and $curOv.DC -ge $MinPercent) {
                $restoredOv = $true
                break
            }
        }
        if (-not $restoredOv) {
            Apply-SchemeGuards -Percent $MinPercent -GuardSleep $GuardModernStandby
            throw "Live service self-test did not restore Overlay 961cc777 PROCTHROTTLEMIN DC to $MinPercent% within 3.75s."
        }
        Write-Host "[OK] Live self-test passed: service restored Overlay 961cc777 PROCTHROTTLEMIN DC back to >= $MinPercent%."
    }
} elseif ($Mode -eq 'Auto') {
    Remove-GuardService
}

Write-Host ""
Show-Status
