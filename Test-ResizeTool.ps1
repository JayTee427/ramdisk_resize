<#
.SYNOPSIS
  Test suite for Resize-RamDiskImage.ps1. Works ONLY on copies in .\testrun and a scratch
  registry key under HKCU. Never touches the live image, the live registry key, or R:.
  Run from an elevated Windows PowerShell:
    powershell -NoProfile -ExecutionPolicy Bypass -File D:\Claude\ramdisk\Test-ResizeTool.ps1
.PARAMETER Source
  Image to copy as the test base (default: RAMDisk-Backup.img next to this script, else G:\RAMDisk-Backup.img). Only read.
  Without -Part, all parts run side by side (each with its own folder and registry key) and the results are merged.
.PARAMETER Part
  Run one part only.
.PARAMETER Throttle
  How many parts run at the same time (each needs about 25 GB of temporary disk space).
.PARAMETER Keep
  Don't delete the test files/key at the end.
#>
param(
    [string]$Source = (Join-Path $PSScriptRoot 'RAMDisk-Backup.img'),
    [ValidateSet('All', 'Refuse', 'Gui', 'Happy', 'FailA', 'FailB', 'FailC', 'FailD', 'FailE', 'Migrate', 'MigrateUndo', 'CrashA', 'CrashB', 'CrashC', 'CrashD')]
    [string]$Part = 'All',
    [int]$Throttle = 6,
    [switch]$Keep
)
$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $Source) -and -not $PSBoundParameters.ContainsKey('Source')) { $Source = 'G:\RAMDisk-Backup.img' }
if (-not (Test-Path -LiteralPath $Source)) { throw "Source image not found: $Source" }
$tool    = Join-Path $PSScriptRoot 'Resize-RamDiskImage.ps1'
$root    = Join-Path $PSScriptRoot 'testrun'
$dir     = Join-Path $root $Part
$case    = Join-Path $dir 'case.img'
$logDir  = Join-Path $dir 'out'
$testRoot = "HKCU:\Software\RamDiskResizeTest\$Part"
$testKey = "$testRoot\Parameters"
$failPhases  = @{ FailA = 'Copy', 'Prepare', 'Mount', 'CheckBefore'; FailB = 'Grow', 'CheckAfter'; FailC = 'Dismount', 'Finalize'; FailD = 'Verify', 'SwapLink'; FailE = 'Swap', 'Registry' }
$crashPhases = @{ CrashA = 'Copy', 'Mount', 'Grow'; CrashB = 'Dismount', 'Finalize'; CrashC = 'SwapLink', 'Swap'; CrashD = , 'Registry' }
$liveKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\RAMDiskVE\Parameters'
$OldPages = 1572864; $NewPages = 2097152; $NewLen = 8590196784
$results = New-Object System.Collections.Generic.List[object]

# Load the tool's C# helpers (RdResize) for hashing, manifests and VHD footers.
$src = Get-Content $tool -Raw
Add-Type -Language CSharp -TypeDefinition ([regex]::Match($src, "(?s)TypeDefinition @'\r?\n(.*?)\r?\n'@").Groups[1].Value)

function Say($m) { Write-Host $m -ForegroundColor Cyan }
function Record($name, $pass, $detail) {
    $results.Add([pscustomobject]@{ Test = $name; Result = $(if ($pass) { 'PASS' } else { 'FAIL' }); Detail = $detail })
    Write-Host ("[{0}] {1}  {2}" -f $(if ($pass) { 'PASS' } else { 'FAIL' }), $name, $detail) -ForegroundColor $(if ($pass) { 'Green' } else { 'Red' })
}
function Run-Tool($name, [string[]]$a) {
    $ErrorActionPreference = 'Continue'
    # Every run gets a TEMP on a drive that doesn't exist, as when R: is stopped and TEMP is R:\Temp.
    $t1 = $env:TEMP; $t2 = $env:TMP; $env:TEMP = "$($fakeDrive)Temp"; $env:TMP = $env:TEMP
    try { $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $tool @a 2>&1 | Out-String; $code = $LASTEXITCODE }
    finally { $env:TEMP = $t1; $env:TMP = $t2 }
    Set-Content -LiteralPath (Join-Path $logDir "$name.txt") -Value $out -Encoding UTF8
    [pscustomobject]@{ Code = $code; Out = $out }
}
function Set-TestReg($pages, $drive) {
    New-Item -Path "$testKey\Active" -Force | Out-Null
    $nt = "\??\$case"
    foreach ($k in $testKey) {
        Set-ItemProperty $k -Name LoadImageFile -Value $nt -Type String
        Set-ItemProperty $k -Name SaveImageFile -Value $nt -Type String
        Set-ItemProperty $k -Name DiskDrive -Value $drive -Type String
        Set-ItemProperty $k -Name SizeIn4kPages -Value $pages -Type DWord
    }
    Set-ItemProperty "$testKey\Active" -Name SizeIn4KPages -Value $pages -Type DWord
}
function Get-TestReg { "{0}/{1}" -f (Get-ItemProperty $testKey).SizeIn4kPages, (Get-ItemProperty "$testKey\Active" -ErrorAction SilentlyContinue).SizeIn4KPages }
function Leftovers { @("$case.resize-work.vhd", "$case.pre-resize.bak", "$case.resize-manifest.tsv", "$case.resize-state.json", "$case.resize-state.json.new", "$case.resized-rejected" | Where-Object { Test-Path -LiteralPath $_ }) }
function Tool-State { (Get-Content "$case.resize-state.json" -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json).phase }
function Attached { @(Get-Disk | Where-Object { $_.Location -like "*$dir*" }).Count }
# After a refused or failed run: original byte-identical, nothing left behind, registry at old size.
function Pristine($name, $extra) {
    $h = [RdResize]::HashFile($case); $left = Leftovers; $reg = Get-TestReg; $att = Attached
    $ok = ($h -eq $script:H) -and ($left.Count -eq 0) -and ($reg -eq "$OldPages/$OldPages") -and ($att -eq 0)
    Record $name ($ok -and $extra) ("hash {0}; leftovers [{1}]; registry {2}; attached {3}" -f $(if ($h -eq $script:H) { 'same' } else { 'CHANGED' }), ($left -join ', '), $reg, $att)
}

# ---------------------------------------------------------------- safety
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw "Run elevated." }
if (-not $testKey.StartsWith('HKCU:\Software\RamDiskResizeTest')) { throw "bad test key" }
$liveBefore = Get-ItemProperty $liveKey
$free = @([char[]](81..90) | Where-Object { -not (Test-Path "$($_):\") })
if ($free.Count -lt 3) { throw "Three free drive letters in Q..Z are needed." }
$freeLetter = switch ($Part) { 'Migrate' { $free[-1] } 'MigrateUndo' { $free[-2] } default { $free[0] } }   # those two make their drive appear
if (-not $freeLetter) { throw "No free drive letter Q..Z for the test DiskDrive." }
$fakeDrive = "$($freeLetter):\"

# ---------------------------------------------------------------- all parts, side by side
if ($Part -eq 'All') {
    if (Test-Path $root) { throw "$root exists from an earlier run; look at it and remove it first." }
    New-Item -ItemType Directory -Path $root | Out-Null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $srcHash = [RdResize]::HashFile($Source)
    function Start-Part($n) {
        $p = Start-Process powershell.exe -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $root "$n.log") -RedirectStandardError (Join-Path $root "$n.err") `
            -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Part $n -Source `"$Source`"$(if ($Keep) { ' -Keep' })"
        $null = $p.Handle; try { $p.PriorityClass = 'BelowNormal' } catch {}
        Say ("{0,5:N0}s  start {1}" -f $sw.Elapsed.TotalSeconds, $n); $p
    }
    function Wait-Parts($running, $max) {
        while ($running.Count -gt $max) {
            foreach ($n in @($running.Keys)) {
                if ($running[$n].HasExited) { Say ("{0,5:N0}s  done  {1} (exit {2})" -f $sw.Elapsed.TotalSeconds, $n, $running[$n].ExitCode); $running.Remove($n) }
            }
            if ($sw.Elapsed.TotalMinutes -gt 30) { foreach ($q in $running.Values) { $q.Kill() }; throw "Timeout; still running: $($running.Keys -join ', ')" }
            Start-Sleep -Milliseconds 500
        }
    }
    $parts = 'Migrate', 'Happy', 'MigrateUndo', 'CrashA', 'CrashC', 'CrashB', 'FailE', 'FailA', 'FailD', 'FailC', 'FailB', 'CrashD', 'Refuse'
    $running = @{}
    foreach ($n in $parts) { Wait-Parts $running ($Throttle - 1); $running[$n] = Start-Part $n }
    Wait-Parts $running 0
    $running['Gui'] = Start-Part 'Gui'; Wait-Parts $running 0      # alone: its fake GUI process would make the other parts refuse
    foreach ($n in $parts + 'Gui') {
        $f = Join-Path $root "$n.json"
        if (Test-Path -LiteralPath $f) { foreach ($x in (Get-Content -LiteralPath $f -Raw | ConvertFrom-Json)) { $results.Add($x) } }
        else { Record "part $n finished" $false "no results; see $n.log and $n.err" }
    }
    $liveAfter = Get-ItemProperty $liveKey
    $liveSame = $liveAfter.SizeIn4kPages -eq $liveBefore.SizeIn4kPages -and $liveAfter.LoadImageFile -eq $liveBefore.LoadImageFile -and (Test-Path 'R:\') -and ([RdResize]::HashFile($Source) -eq $srcHash)
    Record 'Live config untouched, R: still present, source backup unchanged' $liveSame ("live SizeIn4kPages {0}; R: {1}" -f $liveAfter.SizeIn4kPages, (Test-Path 'R:\'))
    $results | Format-Table -AutoSize -Wrap | Out-String -Width 220 | Write-Host
    $results | ConvertTo-Json | Set-Content (Join-Path $PSScriptRoot 'test-results.json') -Encoding UTF8
    $fail = @($results | Where-Object Result -ne 'PASS').Count
    Write-Host ("{0} passed, {1} failed in {2:N0}s. Per-run output in {3}" -f ($results.Count - $fail), $fail, $sw.Elapsed.TotalSeconds, $root) -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
    exit $fail
}

# ---------------------------------------------------------------- setup
Say "Setup in $dir (fake DiskDrive $fakeDrive)"
if (Test-Path $dir) { throw "$dir exists from an earlier run; remove it first." }
New-Item -ItemType Directory -Path $dir, $logDir | Out-Null
Copy-Item -LiteralPath $Source -Destination $case
$fs = [IO.File]::Open($case, 'Open', 'ReadWrite', 'None')
[RdResize]::WriteAt($fs, 0x1B8, [byte[]](0x11, 0x22, $(switch ($Part) { 'Migrate' { 0x34 } 'MigrateUndo' { 0x35 } default { 0x33 } }), 0x44)); $fs.Dispose()   # never collide with the live disk signature
$script:H = [RdResize]::HashFile($case)
Set-TestReg $OldPages $fakeDrive
$cfgArgs = @('-ImagePath', $case, '-ConfigKey', $testKey)

if ($Part -eq 'Refuse') {
# ---------------------------------------------------------------- T1
Say "T1 VerifyOnly"
$r = Run-Tool 'T1-verify' (@('-VerifyOnly') + $cfgArgs)
Record 'T1 VerifyOnly on copy' ($r.Code -eq 0 -and $r.Out -match '0 non-zero pages NOT marked \(OK\)' -and $r.Out -match 'Parameters=1572864 Active=1572864 -> match') "exit $($r.Code)"

# ---------------------------------------------------------------- T6 refusals
Say "T6 refusals"
$r = Run-Tool 'T6a-live-guard' @('-NewSizeGB', '8')   # real config: must refuse because R: exists, before opening anything
Record 'T6a live image refused while RAMDisk runs' ($r.Code -eq 1 -and $r.Out -match 'exists: the RAMDisk is running') "exit $($r.Code)"

Set-Content -LiteralPath "$case.resize-state.json" -Value '{}'
$r = Run-Tool 'T6b-leftover' (@('-NewSizeGB', '8') + $cfgArgs)
$leftStill = Test-Path -LiteralPath "$case.resize-state.json"
Remove-Item -LiteralPath "$case.resize-state.json"
Pristine 'T6b leftover state file refused (and not deleted)' ($r.Code -eq 1 -and $r.Out -match 'Leftover' -and $leftStill)

Set-TestReg $OldPages 'C:\'
$r = Run-Tool 'T6c-drive-present' (@('-NewSizeGB', '8') + $cfgArgs)
Set-TestReg $OldPages $fakeDrive
Pristine 'T6c configured drive present refused' ($r.Code -eq 1 -and $r.Out -match 'exists: the RAMDisk is running')

Set-TestReg ($OldPages + 1) $fakeDrive; Set-ItemProperty "$testKey\Active" -Name SizeIn4KPages -Value $OldPages -Type DWord
$r = Run-Tool 'T6e-registry-mismatch' (@('-NewSizeGB', '8') + $cfgArgs)
Set-TestReg $OldPages $fakeDrive
Pristine 'T6e registry/image size mismatch refused' ($r.Code -eq 1 -and $r.Out -match 'CHECK FAILED: registry')

$fs = [IO.File]::Open($case, 'Open', 'ReadWrite', 'None'); $flagOff = 6GB + 0x1C
$flag = [RdResize]::ReadAt($fs, $flagOff, 1); [RdResize]::WriteAt($fs, $flagOff, [byte[]]($flag[0] -bor 1)); $fs.Dispose()
$r = Run-Tool 'T6f-dirty' (@('-NewSizeGB', '8', '-Force') + $cfgArgs)
$fs = [IO.File]::Open($case, 'Open', 'ReadWrite', 'None'); [RdResize]::WriteAt($fs, $flagOff, $flag); $fs.Dispose()
Pristine 'T6f dirty configured image refused even with -Force' ($r.Code -eq 1 -and $r.Out -match 'marked dirty')

$r = Run-Tool 'T6g-not-larger' (@('-NewSizeGB', '6') + $cfgArgs)
Pristine 'T6g new size not larger refused' ($r.Code -eq 1 -and $r.Out -match 'is larger than current')

} # Refuse
if ($Part -eq 'Gui') {
$fakeGui = Join-Path $dir 'rdcq.exe'; Copy-Item "$env:SystemRoot\System32\PING.EXE" $fakeGui
$p = Start-Process $fakeGui -ArgumentList '-n', '300', '127.0.0.1' -WindowStyle Hidden -PassThru
$r = Run-Tool 'T6d-gui-running' (@('-NewSizeGB', '8') + $cfgArgs)
Stop-Process -Id $p.Id -Force; $p.WaitForExit(); Remove-Item $fakeGui
Pristine 'T6d GUI/console process running refused' ($r.Code -eq 1 -and $r.Out -match 'GUI/console is running')
} # Gui

# ---------------------------------------------------------------- T4 failure injection
foreach ($phase in $failPhases[$Part]) {
    $r = Run-Tool "T4-$phase" (@('-NewSizeGB', '8', '-FailAt', $phase) + $cfgArgs)
    $injected = $r.Code -eq 1 -and $r.Out -match "INJECTED FAILURE after phase '$phase'"
    if ($phase -in 'Swap', 'Registry') {
        # The resized image was in place; it must have been swapped back and kept as .resized-rejected.
        $rej = "$case.resized-rejected"
        $kept = (Test-Path -LiteralPath $rej) -and (Get-Item -LiteralPath $rej).Length -eq $NewLen -and (Test-Path -LiteralPath "$case.resize-state.json")
        Remove-Item -LiteralPath $rej, "$case.resize-state.json" -ErrorAction SilentlyContinue
        Pristine "T4 fail after $phase -> undone (resized kept as .resized-rejected)" ($injected -and $kept)
    } else {
        Pristine "T4 fail after $phase -> undone" $injected
    }
}

# ---------------------------------------------------------------- T7 power cut, then -Rollback
foreach ($phase in $crashPhases[$Part]) {
    $r = Run-Tool "T7-$phase-crash" (@('-NewSizeGB', '8', '-FailAt', $phase, '-Crash') + $cfgArgs)
    $crashed = $r.Code -ne 0 -and $r.Out -match "INJECTED CRASH after phase '$phase'" -and $r.Out -notmatch 'Undoing'
    # What a boot at this moment would find: an image at the path, old and complete, or new and complete.
    $there = Test-Path -LiteralPath $case; $len = if ($there) { (Get-Item -LiteralPath $case).Length }
    $sane = $there -and $(if ($phase -in 'Swap', 'Registry') { $len -eq $NewLen } else { [RdResize]::HashFile($case) -eq $script:H })
    $r2 = Run-Tool "T7-$phase-rollback" (@('-Rollback') + $cfgArgs)
    $st = Get-Content "$case.resize-state.json" -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
    $kept = $phase -notin 'Swap', 'Registry' -or (Test-Path -LiteralPath "$case.resized-rejected")
    Remove-Item -LiteralPath "$case.resized-rejected", "$case.resize-state.json" -ErrorAction SilentlyContinue
    Pristine "T7 crash after $phase -> image usable, -Rollback restores" ($crashed -and $sane -and $r2.Code -eq 0 -and $st.phase -eq 'rolled-back' -and $kept)
}

if ($Part -eq 'Happy') {
# ---------------------------------------------------------------- T2 happy path
Say "T2 full run (pretend-live via test key)"
$sddl = (Get-Acl -LiteralPath $case).Sddl
# Watches the image path without pause during the whole run and counts the moments when it doesn't exist.
$watch = [hashtable]::Synchronized(@{ Stop = $false; Polls = 0L; Missing = 0L; Path = $case })
$ps = [powershell]::Create().AddScript({ param($w) while (-not $w.Stop) { $w.Polls++; if (-not [IO.File]::Exists($w.Path)) { $w.Missing++ } } }).AddArgument($watch)
$async = $ps.BeginInvoke()
$r = Run-Tool 'T2-resize' (@('-NewSizeGB', '8') + $cfgArgs)
$watch.Stop = $true; $ps.EndInvoke($async) | Out-Null; $ps.Dispose()
Record 'T2 image path never missing during the run' ($watch.Missing -eq 0 -and $watch.Polls -gt 100000) ("{0} polls, {1} missing" -f $watch.Polls, $watch.Missing)
Record 'T2 permissions of the image unchanged' (((Get-Acl -LiteralPath $case).Sddl -replace 'D:AI\(', 'D:(') -eq ($sddl -replace 'D:AI\(', 'D:(')) (Get-Acl -LiteralPath $case).Sddl
$st = Get-Content "$case.resize-state.json" -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
$ok = $r.Code -eq 0 -and (Get-Item $case).Length -eq $NewLen -and (Get-TestReg) -eq "$NewPages/$NewPages" -and $st.phase -eq 'done' -and
      (Test-Path "$case.resize-manifest.tsv") -and -not (Test-Path "$case.resize-work.vhd") -and (Test-Path "$case.pre-resize.bak") -and ([RdResize]::HashFile("$case.pre-resize.bak") -eq $script:H) -and (Attached) -eq 0
Record 'T2 resize 6->8 GiB: image, registry, backup, state, manifest' $ok ("exit {0}; length {1}; registry {2}; phase {3}" -f $r.Code, (Get-Item $case).Length, (Get-TestReg), $st.phase)
$r2 = Run-Tool 'T2-verify-after' (@('-VerifyOnly') + $cfgArgs)
Record 'T2 VerifyOnly after resize' ($r2.Code -eq 0 -and $r2.Out -match '8\.00 GiB \(2097152 pages\)' -and $r2.Out -match 'Parameters=2097152 Active=2097152 -> match' -and $r2.Out -match 'MBR signature  : 0x44332211' -and $r2.Out -match 'seq=2266617 dirty=False instance=cf53531c') "exit $($r2.Code)"
$r3 = Run-Tool 'T2-rerun-refused' (@('-NewSizeGB', '9') + $cfgArgs)
Record 'T2 second run refused while results are pending' ($r3.Code -eq 1 -and $r3.Out -match 'Leftover') "exit $($r3.Code)"

# ---------------------------------------------------------------- T3 independent check
Say "T3 independent mount of the result"
$t3 = Join-Path $dir 't3.vhd'
Copy-Item -LiteralPath $case -Destination $t3
$fs = [IO.File]::Open($t3, 'Open', 'ReadWrite', 'None'); $fs.SetLength(8GB); [RdResize]::WriteAt($fs, 8GB, [RdResize]::VhdFooter(8GB)); $fs.Dispose()
try {
    Mount-DiskImage -ImagePath $t3 -Access ReadOnly -NoDriveLetter | Out-Null
    $d = $null; for ($i = 0; $i -lt 60 -and -not $d; $i++) { $d = Get-DiskImage -ImagePath $t3 | Get-Disk -ErrorAction SilentlyContinue; if (-not $d) { Start-Sleep -Milliseconds 500 } }
    $v = $null; for ($i = 0; $i -lt 60 -and -not $v; $i++) { $v = Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Get-Volume -ErrorAction SilentlyContinue | Where-Object FileSystem -eq 'NTFS'; if (-not $v) { Start-Sleep -Milliseconds 500 } }
    $chk = & chkdsk.exe $v.Path.TrimEnd('\') 2>&1 | Out-String; $chkCode = $LASTEXITCODE
    Set-Content (Join-Path $logDir 'T3-chkdsk.txt') $chk
    $m = [RdResize]::Manifest($v.Path, [string[]]@('System Volume Information'))
    $saved = [IO.File]::ReadAllLines("$case.resize-manifest.tsv")
    $same = $m.Count -eq $saved.Count; if ($same) { for ($i = 0; $i -lt $m.Count; $i++) { if ($m[$i] -cne $saved[$i]) { $same = $false; break } } }
    $orig = @($saved | Where-Object { $_[0] -eq 'F' }).Count
    Record 'T3 result mounts read-only, chkdsk clean, contents = manifest' ($chkCode -eq 0 -and $same -and $v.Size -gt 8GB - 64MB) ("chkdsk exit {0}; volume {1:N2} GiB; {2} files; manifest match {3}" -f $chkCode, ($v.Size / 1GB), $orig, $same)
} catch {
    Record 'T3 result mounts read-only, chkdsk clean, contents = manifest' $false $_.Exception.Message
} finally {
    Dismount-DiskImage -ImagePath $t3 -ErrorAction SilentlyContinue | Out-Null
    Remove-Item -LiteralPath $t3 -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------- T8 impostor of the original's length
Say "T8 blank image of the original's length at the image path (what the driver creates when the image is missing)"
Move-Item -LiteralPath $case -Destination "$case.good"
$fs = [IO.File]::Open($case, 'CreateNew', 'Write', 'None'); $fs.SetLength((Get-Item "$case.pre-resize.bak").Length); $fs.Dispose()
Copy-Item -LiteralPath "$case.resize-state.json", "$case.resize-manifest.tsv" -Destination $logDir
$r = Run-Tool 'T8-rollback' (@('-Rollback') + $cfgArgs)
Record 'T8 same-length impostor not mistaken for the original' ($r.Code -eq 0 -and [RdResize]::HashFile($case) -eq $script:H -and (Get-TestReg) -eq "$OldPages/$OldPages") "exit $($r.Code)"
# put the T2 end state back
Remove-Item -LiteralPath "$case.resized-rejected"
Move-Item -LiteralPath $case -Destination "$case.pre-resize.bak"; Move-Item -LiteralPath "$case.good" -Destination $case
Copy-Item -LiteralPath (Join-Path $logDir 'case.img.resize-state.json'), (Join-Path $logDir 'case.img.resize-manifest.tsv') -Destination $dir
Set-TestReg $NewPages $fakeDrive

# ---------------------------------------------------------------- T9 damaged backup
Say "T9 damaged backup"
$fs = [IO.File]::Open("$case.pre-resize.bak", 'Open', 'ReadWrite', 'None'); $byte = [RdResize]::ReadAt($fs, 3GB, 1); [RdResize]::WriteAt($fs, 3GB, [byte[]]($byte[0] -bxor 1)); $fs.Dispose()
$r = Run-Tool 'T9-rollback' (@('-Rollback') + $cfgArgs)
Record 'T9 damaged backup refused, nothing changed' ($r.Code -eq 1 -and $r.Out -match 'CHECK FAILED: backup' -and (Get-Item $case).Length -eq $NewLen -and (Test-Path "$case.pre-resize.bak") -and (Get-TestReg) -eq "$NewPages/$NewPages") "exit $($r.Code)"
$fs = [IO.File]::Open("$case.pre-resize.bak", 'Open', 'ReadWrite', 'None'); [RdResize]::WriteAt($fs, 3GB, $byte); $fs.Dispose()

# ---------------------------------------------------------------- T5 rollback
Say "T5 rollback"
$r = Run-Tool 'T5-rollback' (@('-Rollback') + $cfgArgs)
$rej = "$case.resized-rejected"
$kept = (Test-Path $rej) -and (Get-Item $rej).Length -eq $NewLen
$st = Get-Content "$case.resize-state.json" -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
$phaseOk = $st.phase -eq 'rolled-back'
Remove-Item -LiteralPath $rej, "$case.resize-state.json" -ErrorAction SilentlyContinue
Pristine 'T5 rollback restores original bytes and registry' ($r.Code -eq 0 -and $kept -and $phaseOk -and $r.Out -match 'byte-identical to the original')

# ---------------------------------------------------------------- T10 ready check on the live configuration (read-only)
Say "T10 -ReadyCheck (live configuration, read-only)"
$r = Run-Tool 'T10-readycheck' @('-ReadyCheck', '-NewSizeGB', '12')
Record 'T10 ReadyCheck on the live configuration' ($r.Code -eq 0 -and $r.Out -match 'READY') (($r.Out -split "`r?`n" | Where-Object { $_ -match 'FAIL|WARN|Policy' }) -join ' | ')

} # Happy

# ---------------------------------------------------------------- guided migration
if ($Part -like 'Migrate*') {
    $mig = Join-Path $PSScriptRoot 'Migrate-RamDisk.ps1'; $svc = "$testRoot\Service"; $envk = "$testRoot\Env"; $sf = Join-Path $dir 'migration-state.json'
    $L = "$($freeLetter):"; $Len12 = 12885295152; $P12 = 3145728; $safe = '%USERPROFILE%\AppData\Local\Temp'
    New-Item $svc, $envk -Force | Out-Null
    Set-ItemProperty $svc -Name Start -Value 3 -Type DWord
    Set-ItemProperty $envk -Name TEMP -Value "$L\Temp" -Type String; Set-ItemProperty $envk -Name TMP -Value "$L\Temp" -Type String
    $sub = Join-Path $dir 'subst'; New-Item -ItemType Directory "$sub\Temp" | Out-Null
    $script:n = 0
    function Mig([string[]]$a) {
        $ErrorActionPreference = 'Continue'; $script:n++
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $mig -Yes -ConfigKey $testKey -ServiceKey $svc -EnvKey $envk -StateFile $sf -BackupDir (Join-Path $dir 'backup') @a 2>&1 | Out-String
        $code = $LASTEXITCODE; Set-Content (Join-Path $logDir ("M{0:00}.txt" -f $script:n)) $out -Encoding UTF8
        $k = Get-Item $envk
        [pscustomobject]@{ Code = $code; Out = $out; Phase = $(if (Test-Path $sf) { (Get-Content $sf -Raw | ConvertFrom-Json).phase }); Start = (Get-ItemProperty $svc).Start; Reg = Get-TestReg
            Temp = "$($k.GetValue('TEMP', $null, 'DoNotExpandEnvironmentNames')) $($k.GetValueKind('TEMP'))|$($k.GetValue('TMP', $null, 'DoNotExpandEnvironmentNames')) $($k.GetValueKind('TMP'))" }
    }
    $away = "$safe ExpandString|$safe ExpandString"; $back = "$L\Temp String|$L\Temp String"
    function MCheck($name, $r, $code, $phase, $start, $temp, $reg, $extra = $true) {
        $ok = $r.Code -eq $code -and $r.Phase -eq $phase -and $r.Start -eq $start -and $r.Temp -eq $temp -and $r.Reg -eq $(if ("$reg" -match '/') { $reg } else { "$reg/$reg" }) -and $extra
        Record $name $ok ("exit {0}; step {1}; start {2}; temp {3}; registry {4}; extra {5}" -f $r.Code, $r.Phase, $r.Start, $r.Temp, $r.Reg, [bool]$extra)
    }
    # Stands in for the driver: a copy of the image as a VHD at the RAMDisk's drive letter.
    function Appear([long]$size) {
        $v = Join-Path $dir 'drv.vhd'; Copy-Item -LiteralPath $case -Destination $v
        $fs = [IO.File]::Open($v, 'Open', 'ReadWrite', 'None'); $fs.SetLength($size); [RdResize]::WriteAt($fs, $size, [RdResize]::VhdFooter($size)); $fs.Dispose()
        Mount-DiskImage -ImagePath $v -NoDriveLetter | Out-Null
        $p = $null; for ($i = 0; $i -lt 60 -and -not $p; $i++) { $k = Get-DiskImage -ImagePath $v | Get-Disk -ErrorAction SilentlyContinue; if ($k) { if ($k.IsOffline) { Set-Disk -Number $k.Number -IsOffline $false }; $p = Get-Partition -DiskNumber $k.Number -ErrorAction SilentlyContinue }; if (-not $p) { Start-Sleep -Milliseconds 500 } }
        Set-Partition -InputObject $p -NewDriveLetter $freeLetter
        for ($i = 0; $i -lt 60 -and -not (Test-Path "$L\"); $i++) { Start-Sleep -Milliseconds 500 }
    }
    function Vanish { $v = Join-Path $dir 'drv.vhd'; Dismount-DiskImage -ImagePath $v | Out-Null; Remove-Item -LiteralPath $v; for ($i = 0; $i -lt 60 -and (Test-Path "$L\"); $i++) { Start-Sleep -Milliseconds 500 } }
    try {
        & subst.exe $L $sub
        MCheck 'M1 step 1: TEMP moved, driver off' (Mig @()) 0 'off' 4 $away $OldPages
        if ($Part -eq 'Migrate') {
            MCheck 'M2 started again before the restart: nothing resized' (Mig @()) 0 'off' 4 $away $OldPages ((Leftovers).Count -eq 0 -and -not (Test-Path (Join-Path $dir 'backup')))
            & subst.exe $L /d
            $r = Mig @(); $b = @(Get-ChildItem (Join-Path $dir 'backup') -Filter *.img)
            MCheck 'M3 step 2: backup copy, 6->12 GiB, driver on' $r 0 'check' 3 $away $P12 ($b.Count -eq 1 -and [RdResize]::HashFile($b[0].FullName) -eq $script:H -and (Get-Item $case).Length -eq $Len12)
            $r = Mig @()
            MCheck 'M4 disk does not come back: stops, TEMP stays safe' $r 1 'check' 3 $away $P12 ($r.Out -match 'did not come back')
            Appear 12GB
            $f = @(Get-ChildItem "$L\" -Recurse -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 1000 -and $_.FullName.Length -lt 200 -and $_.FullName -notmatch 'System Volume Information|RECYCLE' } | Select-Object -First 3 -ExpandProperty FullName)
            $t = [IO.File]::GetLastWriteTimeUtc($f[0]); $x = [IO.File]::ReadAllBytes($f[0]); $y = $x.Clone(); $y[500] = $y[500] -bxor 1
            [IO.File]::SetAttributes($f[0], 'Normal'); [IO.File]::WriteAllBytes($f[0], $y); [IO.File]::SetLastWriteTimeUtc($f[0], $t)
            $r = Mig @()
            MCheck 'M5 one damaged byte in a file is found, TEMP stays safe' $r 1 'check' 3 $away $P12 ($r.Out -match 'CHANGED: ' -and $r.Out -match '0 missing, 1 changed')
            [IO.File]::WriteAllBytes($f[0], $x); [IO.File]::SetLastWriteTimeUtc($f[0], $t)
            Add-Content -LiteralPath $f[1] -Value 'written by a program'; Remove-Item -LiteralPath $f[2] -Force; Set-Content "$L\new file.txt" 'new'
            $r = Mig @()
            MCheck 'M6 step 3: normal use since the boot is accepted, TEMP back' $r 0 'final' 3 $back $P12 ($r.Out -match '0 missing, 0 changed' -and $r.Out -match '\(normal\)')
            MCheck 'M7 step 4: finished' (Mig @()) 0 'done' 3 $back $P12
            MCheck 'M8 undo while the larger disk is in use' (Mig @('-Undo')) 0 'undo-off' 4 $away $P12
            Vanish
            MCheck 'M9 original image back' (Mig @()) 0 'check' 3 $away $OldPages ([RdResize]::HashFile($case) -eq $script:H)
            Appear 6GB
            MCheck 'M10 original disk checked, TEMP back' (Mig @()) 0 'final' 3 $back $OldPages
            MCheck 'M11 finished at the old size' (Mig @()) 0 'done' 3 $back $OldPages
            MCheck 'M12 clean-up leaves only the image' (Mig @('-CleanUp')) 0 $null 3 $back $OldPages ((Leftovers).Count -eq 0 -and @(Get-ChildItem (Join-Path $dir 'backup')).Count -eq 0 -and [RdResize]::HashFile($case) -eq $script:H)
            Vanish
        } else {
            MCheck 'M20 undo before the restart' (Mig @('-Undo')) 0 $null 3 $back $OldPages ([RdResize]::HashFile($case) -eq $script:H)
            Mig @() | Out-Null; & subst.exe $L /d
            Set-Content "$case.resized-rejected" 'in the way'
            MCheck 'M21 resize refused: original kept, driver on again' (Mig @()) 0 'check' 3 $away $OldPages ([RdResize]::HashFile($case) -eq $script:H)
            Remove-Item "$case.resized-rejected"; Remove-Item $sf
            Set-ItemProperty $envk -Name TEMP -Value "$L\Temp" -Type String; Set-ItemProperty $envk -Name TMP -Value "$L\Temp" -Type String
            & subst.exe $L $sub; Mig @() | Out-Null; & subst.exe $L /d
            $r = Run-Tool 'M22-crash' (@('-NewSizeGB', '12', '-FailAt', 'Swap', '-Crash') + $cfgArgs)
            $half = (Tool-State) -eq 'swapped' -and (Get-Item $case).Length -eq $Len12 -and (Get-TestReg) -eq "$OldPages/$OldPages"
            # The same power cut also damaged the backup copy (recorded as good, but not all of it reached the disk).
            $cut = Join-Path $dir 'backup\RAMDisk-cut.img'; [IO.File]::WriteAllBytes($cut, (New-Object byte[] 1MB))
            $j = Get-Content $sf -Raw | ConvertFrom-Json; $j.backupFile = $cut; $j.backupSha256 = $script:H; Set-Content $sf ($j | ConvertTo-Json -Depth 5) -Encoding UTF8
            $r = Mig @(); $j = Get-Content $sf -Raw | ConvertFrom-Json
            MCheck 'M22a a damaged backup copy is noticed and made again' $r 0 'check' 3 $away $P12 ($r.Out -match 'incomplete or damaged' -and -not (Test-Path $cut) -and $j.backupSha256 -eq $script:H -and [RdResize]::HashFile($j.backupFile) -eq $script:H)
            MCheck 'M22 power cut between image and registry: next start repairs and finishes' $r 0 'check' 3 $away $P12 ($half -and (Get-Item $case).Length -eq $Len12 -and [RdResize]::HashFile("$case.pre-resize.bak") -eq $script:H)
            # What the real driver leaves behind when it refuses an image: no Active key. And a size from somewhere else.
            Remove-Item "$testKey\Active" -Recurse; Set-ItemProperty $testKey -Name SizeIn4kPages -Value 2097152 -Type DWord
            MCheck 'M23 undo after the driver refused the disk (no Active key, odd size)' (Mig @('-Undo')) 0 'check' 3 $away "$OldPages/" ([RdResize]::HashFile($case) -eq $script:H)
        }
    } catch { Record "$Part ran to the end" $false "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))" }
    finally { & subst.exe $L /d 2>&1 | Out-Null; Dismount-DiskImage -ImagePath (Join-Path $dir 'drv.vhd') -ErrorAction SilentlyContinue | Out-Null }
}

# ---------------------------------------------------------------- summary of this part
ConvertTo-Json $results.ToArray() | Set-Content (Join-Path $root "$Part.json") -Encoding UTF8
$fail = @($results | Where-Object Result -ne 'PASS').Count
if (-not $Keep) {
    Remove-Item -Path (Join-Path $dir '*.img'), (Join-Path $dir '*.vhd'), (Join-Path $dir '*.bak'), (Join-Path $dir '*.json'), (Join-Path $dir '*.tsv'), (Join-Path $dir '*rejected'), (Join-Path $dir '*.good'), (Join-Path $dir 'backup'), (Join-Path $dir 'subst') -Recurse -ErrorAction SilentlyContinue
    Remove-Item -Path $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ("{0} passed, {1} failed. Per-run output in {2}" -f ($results.Count - $fail), $fail, $logDir) -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
exit $fail
