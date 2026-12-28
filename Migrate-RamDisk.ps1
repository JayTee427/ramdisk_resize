<#
.SYNOPSIS
  Guided migration of the RAMDisk to a larger size (up to 12 GB) with contents, TEMP and restarts handled.
.DESCRIPTION
  Start it with Migrate-RamDisk.cmd. It takes three restarts; after each one, sign in and start it again.
  It remembers where it was and does the next step:
    1. Checks everything, moves TEMP to the system drive, turns the RAMDisk driver off.      -> restart
    2. (R: is absent.) Copies the image to another drive, resizes the image, loads the larger disk once as a
       trial and checks every file. Only then is the driver turned on for the next start.     -> restart
    3. (R: is back, larger.) Checks the contents, points TEMP back at R:.                    -> restart
    4. Confirms that R: and TEMP survived a normal restart.
  The RAMDisk program's own Stop and Start buttons are not used: Stop removes the device, and Start depends on
  the program's licence check and can offer to overwrite the image. Here the driver simply isn't loaded for one
  boot (service start type 4), and later loads the way it does at every boot.
  During the trial the driver stays off for the next boot. If it crashes Windows, the PC starts normally without R:,
  and the next run puts the original image back. RAMDisk-Off.cmd turns the driver off from Safe Mode or recovery.
  R: also holds the Chrome profile on this PC (a junction), so Chrome can't open between steps 1 and 3.
.PARAMETER NewSizeGB
  New size in GB (GiB). Default and maximum 12, the licence limit.
.PARAMETER Undo
  Go back to the original size and image. Works at every step, also when R: doesn't come back.
.PARAMETER Status
  Only show where the migration is and what comes next.
.PARAMETER CleanUp
  After step 4: delete the backups. After that, -Undo is no longer possible.
.PARAMETER AcceptDifferences
  In step 3: continue although the content check listed files, because they don't matter.
.PARAMETER BackupDir
  Folder for the image copy. Default: RAMDisk-migration-backup on another drive than the image.
.PARAMETER ConfigKey
  Testing only, like -ServiceKey, -EnvKey and -StateFile: registry keys and file to use instead of the real ones.
.PARAMETER Yes
  Testing only: answer every question with yes and never restart Windows. Refused for the real configuration.
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 12)][int]$NewSizeGB = 12,
    [switch]$Undo,
    [switch]$Status,
    [switch]$CleanUp,
    [switch]$AcceptDifferences,
    [string]$BackupDir,
    [string]$ConfigKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\RAMDiskVE\Parameters',
    [string]$ServiceKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\RAMDiskVE',
    [string]$EnvKey = 'HKCU:\Environment',
    [string]$StateFile,
    [switch]$Yes
)
$ErrorActionPreference = 'Stop'
$safeTemp = @("$env:LOCALAPPDATA\Temp", "$env:SystemRoot\Temp") | Where-Object { Test-Path -LiteralPath $_ -PathType Container } | Select-Object -First 1
$sessionTemp = $env:TEMP                       # what Windows gave this sign-in
$env:TEMP = $safeTemp; $env:TMP = $safeTemp    # what this process uses
$real = $ConfigKey -eq 'HKLM:\SYSTEM\CurrentControlSet\Services\RAMDiskVE\Parameters'
$tool = Join-Path $PSScriptRoot 'Resize-RamDiskImage.ps1'
if (-not $StateFile) { $StateFile = Join-Path $PSScriptRoot 'migration-state.json' }
$offCopy = "$env:SystemDrive\RAMDisk-Off.cmd"          # reachable from the recovery command prompt
$SafeValue = '%USERPROFILE%\AppData\Local\Temp'      # the Windows default

# Same C# helpers as the resize tool (durable writes, registry flush, hashing).
Add-Type -Language CSharp -TypeDefinition ([regex]::Match((Get-Content -LiteralPath $tool -Raw), "(?s)TypeDefinition @'\r?\n(.*?)\r?\n'@").Groups[1].Value)

function Step($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Info($m) { Write-Host "    $m" }
function Ok($m)   { Write-Host "    OK   $m" -ForegroundColor Green }
function Warn($m) { Write-Host "    NOTE $m" -ForegroundColor Yellow }
function Confirm-Step($question) {
    if ($Yes) { return }
    Write-Host ""
    if ("$(Read-Host "$question Type YES to continue")".Trim() -ne 'YES') { throw "Stopped by you. Nothing was changed by this question; start the tool again to continue." }
}
function Save($phase) {
    $script:st.phase = $phase; $script:st.savedUtc = (Get-Date).ToUniversalTime().ToString('o')
    [RdResize]::WriteDurable($StateFile, ($script:st | ConvertTo-Json -Depth 5))
}
function Restarted {      # has Windows booted since the last saved step?
    if (-not $real) { return $true }
    (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime() -gt [datetime]::Parse($st.savedUtc).ToUniversalTime()
}
function Restart-Now($next) {
    Write-Host "`nRESTART NEEDED. After signing in, start Migrate-RamDisk.cmd again. Next: $next" -ForegroundColor Green
    Write-Host "Use Restart, not Shut down (with Fast Startup, Shut down doesn't reload drivers)."
    if ($Yes) { return }
    if ("$(Read-Host "Save your work. Type RESTART to restart now, or press Enter to restart yourself later")".Trim() -eq 'RESTART') { & "$env:SystemRoot\System32\shutdown.exe" /r /t 5 }
}
function Drive-Present { Test-Path -LiteralPath "$($st.drive)\" }
function Driver-Running {
    if (-not $real) { return Drive-Present }
    $s = Get-Service RAMDiskVE -ErrorAction SilentlyContinue; [bool]($s -and $s.Status -ne 'Stopped')
}
function Set-DriverStart([int]$value) {
    Set-ItemProperty -LiteralPath $ServiceKey -Name Start -Value $value -Type DWord
    [RdResize]::FlushKey((Get-Item -LiteralPath $ServiceKey).Handle)
    if ((Get-ItemProperty -LiteralPath $ServiceKey).Start -ne $value) { throw "Could not set the driver start type to $value." }
    Ok "RAMDisk driver $(if ($value -eq 4) { 'off from the next restart' } else { 'on from the next restart' })"
}
function Read-Env($name) {
    $k = Get-Item -LiteralPath $EnvKey
    if ($k.GetValueNames() -notcontains $name) { return [pscustomobject]@{ name = $name; exists = $false; value = $null; kind = $null } }
    [pscustomobject]@{ name = $name; exists = $true; value = $k.GetValue($name, $null, 'DoNotExpandEnvironmentNames'); kind = "$($k.GetValueKind($name))" }
}
function Write-Env($name, $value, $kind) {
    New-ItemProperty -LiteralPath $EnvKey -Name $name -Value $value -PropertyType $kind -Force | Out-Null
    [RdResize]::FlushKey((Get-Item -LiteralPath $EnvKey).Handle)
}
function Move-TempAway {
    foreach ($e in $st.env) { Write-Env $e.name $SafeValue 'ExpandString'; Ok "$($e.name) moved from $($e.value) to $SafeValue" }
}
function Move-TempBack {
    foreach ($e in $st.env) {
        $p = [Environment]::ExpandEnvironmentVariables($e.value)
        if (-not (Test-Path -LiteralPath $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
        $probe = Join-Path $p "migrate-test-$PID.tmp"; Set-Content -LiteralPath $probe -Value 'x'; Remove-Item -LiteralPath $probe
        Write-Env $e.name $e.value $e.kind; Ok "$($e.name) points at $($e.value) again"
    }
}
function Run-Tool([string[]]$a) {
    $a += '-Guided'
    if (-not $real) { $a += '-ConfigKey', $ConfigKey }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $tool @a | Out-Host
    $script:toolExit = $LASTEXITCODE
}
function Tool-Phase { if (Test-Path -LiteralPath $toolState) { (Get-Content -LiteralPath $toolState -Raw | ConvertFrom-Json).phase } }

# ---------------------------------------------------------------- step 1
function Step-Prepare {
    Step "Step 1 of 4: check, move TEMP, turn the driver off (nothing on R: is changed)"
    if ($drive -notmatch '^[A-Z]:$') { throw "Unexpected RAMDisk drive '$drive'." }
    if (-not (Test-Path -LiteralPath "$drive\")) { throw "$drive is not there. The migration must start with the RAMDisk working." }
    if ($real) {
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $sh = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" | ForEach-Object { (Invoke-CimMethod -InputObject $_ -MethodName GetOwnerSid).Sid } | Select-Object -Unique)
        if ($sh -notcontains $me) { throw "This window runs as another user than the one signed in, so TEMP can't be handled. Sign in with an administrator account and start again." }
        Run-Tool @('-ReadyCheck', '-NewSizeGB', "$NewSizeGB")
        if ($toolExit -ne 0) { throw "The ready check failed (see above). Nothing was changed." }
    }
    $start = (Get-ItemProperty -LiteralPath $ServiceKey).Start
    if ($start -eq 4) { throw "The driver is already turned off (start type 4), but not by this tool. Fix that first." }
    if (-not $BackupDir) {
        $img = [IO.Path]::GetPathRoot($image).Substring(0, 1)
        $o = Get-Volume | Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' -and $_.FileSystem -eq 'NTFS' -and "$($_.DriveLetter)" -notin $img, $drive.Substring(0, 1), $env:SystemDrive.Substring(0, 1) } | Sort-Object SizeRemaining -Descending | Select-Object -First 1
        if (-not $o) { throw "No other drive for the backup copy. Give one with -BackupDir." }
        $BackupDir = "$($o.DriveLetter):\RAMDisk-migration-backup"
    }
    $bd = [IO.Path]::GetPathRoot($BackupDir)
    if ([IO.DriveInfo]::new($bd).AvailableFreeSpace -lt (Get-Item -LiteralPath $image).Length + 2GB) { throw "Not enough space on $bd for the backup copy." }
    Ok "backup copy will go to $BackupDir"
    $junction = "$env:LOCALAPPDATA\Google\Chrome\User Data"
    $j = Get-Item -LiteralPath $junction -Force -ErrorAction SilentlyContinue
    if ($real -and $j.LinkType -and "$($j.Target)" -like "$drive*") {
        Warn "Your Chrome profile is on $drive. Until step 3 Chrome can't open it and shows an error; close it and use another browser. The profile comes back with $drive."
    }
    $oldPages = [long]$cfg.SizeIn4kPages
    $script:st = [pscustomobject]@{
        phase = $null; savedUtc = $null; image = $image; drive = $drive; oldPages = $oldPages; newPages = [long]$NewSizeGB * 262144
        expectPages = $oldPages; driverStart = $start; backupDir = $BackupDir; backupFile = $null; backupSha256 = $null
        env = @('TEMP', 'TMP' | ForEach-Object { Read-Env $_ } | Where-Object { $_.exists -and [Environment]::ExpandEnvironmentVariables($_.value) -like "$drive*" })
    }
    if ($st.newPages -le $oldPages) { throw "The RAMDisk is already $($oldPages / 262144) GB; $NewSizeGB GB is not larger." }
    Write-Host "`nPlan: $drive from $($oldPages / 262144) GB to $NewSizeGB GB, contents kept. Three restarts. Undo at any time: Migrate-RamDisk.cmd -Undo"
    Confirm-Step "Begin?"
    if ($real) { Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'RAMDisk-Off.cmd') -Destination $offCopy -Force; Ok "emergency switch: $offCopy" }
    Save 'off'                 # first the record of the old settings, then the changes
    Move-TempAway
    Set-DriverStart 4
    Restart-Now "step 2, the resize. $drive will be absent; that is expected."
}

# ---------------------------------------------------------------- step 2
# The image may only be touched while the driver isn't loaded. If it is (with or without a readable drive), turn it
# off for the next start and ask for a restart.
function Assert-Off {
    if (Driver-Running) {
        Move-TempAway; Set-DriverStart 4
        Save $st.phase
        Restart-Now "$drive must be off for the next step."; return $false
    }
    if (Drive-Present) { throw "The RAMDisk is off, but another disk took the letter $drive. Unplug it (or change its letter) and start again." }
    $true
}
# Loads the resized disk while Windows runs. Returns 'ok', 'failed' or 'restart' (Windows wants a restart to load it).
# The driver is allowed (3) only for the moment of loading. The value is not flushed to disk, and 'off' (4) follows at once.
function Start-Trial {
    Step "Trial: load the larger disk now, before any restart depends on it"
    $id = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like 'ROOT\DATARAM_RAMDISK_DEVICES\*' } | ForEach-Object InstanceId)
    if ($id.Count -ne 1) { throw "Expected one RAMDisk device, found $($id.Count)." }
    Save 'trial'
    Set-ItemProperty -LiteralPath $ServiceKey -Name Start -Value $st.driverStart -Type DWord
    try { $out = & "$env:SystemRoot\System32\pnputil.exe" /restart-device $id[0]; $rc = $LASTEXITCODE } finally { Set-DriverStart 4 }
    $out | Where-Object { $_ } | ForEach-Object { Info $_ }
    for ($i = 0; $i -lt 60 -and -not (Drive-Present); $i++) { if ($i -ge 10 -and -not (Driver-Running)) { break }; Start-Sleep 1 }
    if (Drive-Present) {
        $st.expectPages = $st.newPages; Test-Disk
        Run-Tool @('-PostCheck')
        if ($toolExit -eq 0) { Ok "the real driver loaded the larger disk and every file is right"; return 'ok' }
        return 'failed'
    }
    if ($rc -eq 3010) { return 'restart' }
    'failed'
}
function Finish-Resize {
    if ($real) {
        $t = @(Start-Trial)[-1]
        if ($t -eq 'failed') {
            # As long as the driver is loaded it can write to the image path (at the latest at shutdown), so nothing is
            # put back before a restart; also when the driver runs but the drive has no letter.
            if ((Drive-Present) -or (Driver-Running)) {
                Warn "The larger disk loaded, but not correctly (see above). Going back to the original after a restart."
                Save 'undo-off'; Restart-Now "putting the original image back."; return
            }
            Warn "The driver did not load the larger disk. Putting the original back."
            Undo-Resize; Turn-On $st.oldPages; return
        }
        if ($t -eq 'restart') { Warn "Windows can only load the disk after a restart, so there was no trial. If Windows doesn't start: $offCopy from recovery, or Safe Mode and -Undo." }
    }
    Turn-On $st.newPages
}
function Turn-On([long]$pages) {
    Set-DriverStart $st.driverStart
    $st.expectPages = $pages
    Save 'check'
    Restart-Now "step 3, checking $drive at $($pages / 262144) GB."
}
function Undo-Resize {         # back to the original image and registry, whatever state the resize was left in
    $p = Tool-Phase
    if ($p -and $p -ne 'rolled-back') {
        Run-Tool @('-Rollback')
        if ($toolExit -ne 0) { throw "The rollback did not finish (see above). The original is safe as $image.pre-resize.bak or $image$(if ($st.backupFile) { "; a copy is $($st.backupFile)" })." }
    }
    $rp = (Get-ItemProperty -LiteralPath $ConfigKey).SizeIn4kPages
    if ($rp -ne $st.oldPages) { throw "The registry still says $rp pages instead of $($st.oldPages)." }
}
function Step-Resize {
    if ((Tool-Phase) -eq 'done') { if (-not (Assert-Off)) { return }; Ok "the resize was already finished"; Finish-Resize; return }
    if (-not (Assert-Off)) { return }
    Step "Step 2 of 4: back up and resize the image"
    if (Tool-Phase) {
        Warn "An earlier resize attempt was cut off; undoing it first."
        Undo-Resize
        foreach ($f in $toolState, "$image.resized-rejected") { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f } }
    }
    $len = (Get-Item -LiteralPath $image).Length
    $sha = [RdResize]::HashFile($image)
    $have = $false
    if ($st.backupFile -and (Test-Path -LiteralPath $st.backupFile)) {
        $bh = if ($st.backupSha256) { [RdResize]::HashFile($st.backupFile) }
        $have = $bh -and $bh -eq $sha
        if (-not $have -and (-not $bh -or $bh -ne $st.backupSha256)) {
            Warn "The earlier backup copy is incomplete or damaged (cut off by a crash or power cut?). Making a new one."
            Remove-Item -LiteralPath $st.backupFile -Force
        }
    }
    if (-not $have) {
        New-Item -ItemType Directory -Force -Path $st.backupDir | Out-Null
        $b = Join-Path $st.backupDir ("RAMDisk-{0:yyyyMMdd-HHmmss}.img" -f (Get-Date))
        Info "copying the image ($([math]::Round($len / 1GB, 1)) GB) to $b"
        $st.backupFile = $b; $st.backupSha256 = $null; Save 'off'      # no hash yet: a copy that is cut off is recognised
        $fs = [IO.File]::Open($image, 'Open', 'Read', 'Read')
        try { $h = [RdResize]::CopyHash($fs, $b) } finally { $fs.Dispose() }      # flushed to the disk, unlike Copy-Item
        if ($h -ne $sha -or [RdResize]::HashFile($b) -ne $sha) { throw "The backup copy differs from the image. Nothing was resized. Start again to make a new copy." }
        $st.backupSha256 = $sha; Save 'off'
    }
    Ok "backup copy verified (SHA-256): $($st.backupFile)"
    Run-Tool @('-NewSizeGB', "$($st.newPages / 262144)")
    if ($toolExit -ne 0) {
        Undo-Resize
        Warn "The resize failed and was undone (see above). The original image is in place."
        Turn-On $st.oldPages; return
    }
    Finish-Resize
}

# ---------------------------------------------------------------- step 3
function Test-Disk {
    for ($i = 0; $i -lt 60 -and $real -and -not (Drive-Present); $i++) { if ($i -eq 0) { Info "waiting for $drive (up to 2 minutes)" }; if ($i -ge 10 -and -not (Driver-Running)) { break }; Start-Sleep 2 }
    if (-not (Drive-Present)) {
        throw "$drive did not come back. Your data is safe in the image, its backup and the copy in $($st.backupDir). TEMP is on the system drive, so Windows works normally. Go back to the old size with: Migrate-RamDisk.cmd -Undo"
    }
    $size = [IO.DriveInfo]::new("$drive\").TotalSize; $want = [long]$st.expectPages * 4096
    if ($size -gt $want -or $size -lt $want - 64MB) { throw "$drive is $size bytes, expected about $want. Go back with: Migrate-RamDisk.cmd -Undo" }
    if ((Get-ItemProperty -LiteralPath $ConfigKey).SizeIn4kPages -ne $st.expectPages) { throw "The registry size is not $($st.expectPages) pages." }
    Ok ("{0} is back with {1:N2} GB" -f $drive, ($size / 1GB))
}
function Step-Check {
    if (-not (Restarted)) { Restart-Now "step 3, checking $drive."; return }
    Step "Step 3 of 4: check $drive, point TEMP back at it"
    Test-Disk
    if ($st.expectPages -eq $st.newPages) {
        Run-Tool @('-PostCheck')
        if ($toolExit -ne 0 -and -not $AcceptDifferences) { throw "The content check failed (see above). TEMP stays on the system drive. To go back: Migrate-RamDisk.cmd -Undo. If the listed files don't matter: Migrate-RamDisk.cmd -AcceptDifferences" }
    }
    Move-TempBack
    Save 'final'
    Restart-Now "step 4, the last check."
}

# ---------------------------------------------------------------- step 4
function Step-Final {
    if (-not (Restarted)) { Restart-Now "step 4, the last check."; return }
    Step "Step 4 of 4: did everything survive a normal restart?"
    Test-Disk
    foreach ($e in $st.env) {
        $now = Read-Env $e.name
        if ($now.value -ne $e.value) { throw "$($e.name) is $($now.value), expected $($e.value)." }
    }
    if ($st.env -and $real -and $sessionTemp -notlike "$drive*") { throw "TEMP is set to $drive, but this sign-in still uses $sessionTemp. Restart and start this again." }
    if ($st.env) { Ok "TEMP is on $drive again" }
    if ($real) {
        $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
        $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'RAMDiskVE'; StartTime = $boot } -ErrorAction SilentlyContinue)
        $odd = @($ev | Where-Object { $_.Message -notmatch 'Version 2 image file found|driver started' })
        foreach ($e in $odd) { Warn ($e.Message -replace '\s+', ' ') }
        if (-not $ev -or $odd) { throw "The driver's log for this start isn't clean (see above)." }
        Ok "the driver loaded the image without errors"
    }
    Save 'done'
    Write-Host "`nFINISHED: $drive has $($st.expectPages / 262144) GB and survives restarts." -ForegroundColor Green
    if ($st.expectPages -eq $st.newPages) { Write-Host "Use it for a week or so, then free the space with: Migrate-RamDisk.cmd -CleanUp   (until then, -Undo still works)" }
    else { Write-Host "It is back at its original size. To try again, first run: Migrate-RamDisk.cmd -CleanUp" }
}

# ---------------------------------------------------------------- undo and clean up
function Step-Undo {
    if (-not $st) { throw "There is nothing to undo: no migration was started." }
    Step "Undo: back to $($st.oldPages / 262144) GB"
    $p = Tool-Phase; $swapped = $p -and $p -ne 'rolled-back'
    if ($p -eq 'rolled-back' -or $st.phase -eq 'undo-off') { throw "The undo is already under way. Start Migrate-RamDisk.cmd without -Undo to continue it." }
    if (Drive-Present) {
        if (-not $swapped) {
            Set-DriverStart $st.driverStart; Move-TempBack
            Remove-Item -LiteralPath $StateFile
            Write-Host "`nUNDONE. $drive was never changed; no restart is needed." -ForegroundColor Green; return
        }
        Warn "Everything saved on $drive since the resize (including Chrome bookmarks, history and logins) will be lost; $drive returns to its state from before the resize."
        Confirm-Step "Go back anyway?"
        Save 'undo-off'; Move-TempAway; Set-DriverStart 4
        Restart-Now "putting the original image back."; return
    }
    if ($swapped) { Confirm-Step "Put the original $($st.oldPages / 262144) GB image back?" }
    Save 'undo-off'      # so that the next start goes on with the undo, whatever happens here
    if (-not (Assert-Off)) { return }
    Undo-Resize
    Turn-On $st.oldPages
}
function Step-CleanUp {
    if (-not $st -or $st.phase -ne 'done') { throw "Clean-up is only possible when the migration is finished." }
    Step "Clean up"
    Test-Disk
    $files = @("$image.pre-resize.bak", "$image.resized-rejected", "$image.resize-manifest.tsv", $toolState, $st.backupFile | Where-Object { $_ -and (Test-Path -LiteralPath $_) })
    foreach ($f in $files) { Info ("{0,8:N2} GB  {1}" -f ((Get-Item -LiteralPath $f).Length / 1GB), $f) }
    Confirm-Step "Delete these files for good? Undo is impossible afterwards."
    foreach ($f in $files) { Remove-Item -LiteralPath $f }
    Remove-Item -LiteralPath $StateFile
    if ($real -and (Test-Path -LiteralPath $offCopy)) { Remove-Item -LiteralPath $offCopy }
    Ok "deleted $($files.Count) files"
}

# ---------------------------------------------------------------- main
$logs = Join-Path $PSScriptRoot 'logs'; New-Item -ItemType Directory -Force -Path $logs | Out-Null
try { Start-Transcript -LiteralPath (Join-Path $logs ("{0:yyyyMMdd-HHmmss}-Migrate-{1}.log" -f (Get-Date), $PID)) | Out-Null; $transcript = $true } catch { $transcript = $false }
$code = 0; $toolExit = $null; $st = $null
try {
    if ($Yes -and $real) { throw "-Yes is for tests only." }
    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin -and -not $Status) { throw "Start it with Migrate-RamDisk.cmd, which asks for administrator rights." }
    $cfg = Get-ItemProperty -LiteralPath $ConfigKey
    if (Test-Path -LiteralPath $StateFile) { $st = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json; $st.env = @($st.env) }
    $image = if ($st) { $st.image } else { $cfg.LoadImageFile -replace '^\\\?\?\\', '' }
    $drive = if ($st) { $st.drive } else { "$($cfg.DiskDrive)".TrimEnd('\') }
    $toolState = "$image.resize-state.json"
    if ($Status) {
        Write-Host ("Step: {0}   {1} present: {2}   driver start type: {3}   size in registry: {4} GB   resize: {5}" -f $(if ($st) { $st.phase } else { 'not started' }), $drive, (Test-Path -LiteralPath "$drive\"), (Get-ItemProperty -LiteralPath $ServiceKey).Start, ($cfg.SizeIn4kPages / 262144), $(if (Tool-Phase) { Tool-Phase } else { 'none' }))
        foreach ($n in 'TEMP', 'TMP') { Write-Host "$n = $((Read-Env $n).value)" }
    }
    elseif ($CleanUp) { Step-CleanUp }
    elseif ($Undo) { Step-Undo }
    elseif (-not $st) { Step-Prepare }
    else {
        switch ($st.phase) {
            'off'      { Step-Resize }
            'trial'    {
                if (Assert-Off) {
                    Step "The trial was cut off by a crash or restart. Putting the original image back"
                    Undo-Resize; Turn-On $st.oldPages
                }
            }
            'undo-off' { if (Assert-Off) { Step "Putting the original image back"; Undo-Resize; Turn-On $st.oldPages } }
            'check'    { Step-Check }
            'final'    { Step-Final }
            'done'     { Write-Host "The migration is finished ($($st.expectPages / 262144) GB). -CleanUp deletes the backups, -Undo goes back." }
            default    { throw "Unknown step '$($st.phase)' in $StateFile." }
        }
    }
}
catch { Write-Host "`nSTOPPED: $($_.Exception.Message)" -ForegroundColor Red; $code = 1 }
finally { if ($transcript) { Stop-Transcript | Out-Null } }
exit $code
