<#
.SYNOPSIS
  Grows a Dataram / AMD Radeon RAMDisk (RAMDiskVE 4.x) "version 2" image file and the NTFS
  volume inside it, then updates the RAMDisk size in the registry. Fail-safe: the original image
  is never modified.

.DESCRIPTION
  Image layout (as read by RAMDiskVE.sys 4.4.0.36):
    [0 .. D)        raw disk, D = SizeIn4kPages * 4096 (MBR + one NTFS partition)
    [D .. D+0x30)   header: +00 magic GUID 8746ddf4-b44d-4af9-942c-752f92fb3da9
                            +10 u64 footer length (0x30 + bitmap bytes)
                            +18 u32 write sequence   +1C u32 flags (bit0 = dirty)
                            +20 instance GUID
    [D+0x30 .. end) UsedMap: 1 bit per 4 KiB page, ceil(pages/64)*8 bytes.
                    Pages with a 0 bit are NOT loaded (assumed zero).
  The driver rejects the file unless its length == D + footer length, with D taken from the
  registry, so the image and SizeIn4kPages must change together. A rejected image is left
  untouched by the driver; a MISSING image is re-created empty, so the image path must never
  be missing.

  How the resize stays safe:
    * The original stays locked (read-only share) for the whole run and is never written.
    * All work happens on <image>.resize-work.vhd, a hash-verified copy.
    * The copy is mounted with a random temporary disk signature, so Windows can never map it
      to the RAMDisk's drive letter. The live run and the tests take the same steps.
    * The file system is scanned before and after growing, and every file's SHA-256 must be
      unchanged.
    * The original is replaced only after all checks pass: it first gets a second name (hard link)
      <image>.pre-resize.bak, then one atomic rename puts the new file at the image path. The path is
      never missing, even if power fails. The registry is changed last, read back, and restored on failure.
    * Any failure undoes everything. -Rollback undoes a completed run.
    * Progress is journaled to <image>.resize-state.json, and the console is logged to .\logs\.

.PARAMETER ImagePath
  Image to resize. Defaults to the configured LoadImageFile.
.PARAMETER NewSizeGB
  New disk size in GiB (must be larger than the current size).
.PARAMETER ReadyCheck
  Run this BEFORE stopping the RAMDisk. Read-only: checks everything that could keep the disk from coming
  back (driver-signing policy, memory, space, registry, TEMP on the RAMDisk). Never opens the image.
.PARAMETER VerifyOnly
  Read-only check of an image: footer, UsedMap coverage, partition/NTFS sizes. Don't run it on the live
  image while the RAMDisk is starting: a held-open image makes the driver give up background updates.
.PARAMETER Rollback
  Undo a resize: put <image>.pre-resize.bak back and restore SizeIn4kPages. The RAMDisk must be stopped.
.PARAMETER PostCheck
  After starting the RAMDisk on the resized image: check the registry, the driver's event log, the
  drive size, and that the drive's contents match the manifest saved by the resize.
.PARAMETER Force
  Proceed even if a NON-configured image (e.g. a test or VSS copy) is marked dirty. The configured
  (live) image is always refused when dirty.
.PARAMETER ConfigKey
  Registry key holding the RAMDisk parameters. Defaults to the real driver key. Tests point it at a
  scratch key under HKCU, which exercises the full live path (registry included) on a copy.
.PARAMETER Guided
  Set by Migrate-RamDisk.ps1: leave out advice that only fits a run by hand.
.PARAMETER FailAt
  Testing only: throw an injected failure right after the named phase completes.
.PARAMETER Crash
  Testing only: with -FailAt, kill the process instead (no cleanup), like a power cut at that point.

.EXAMPLE
  .\Resize-RamDiskImage.ps1 -ReadyCheck -NewSizeGB 8   # while the RAMDisk is still running
.EXAMPLE
  .\Resize-RamDiskImage.ps1 -VerifyOnly -ImagePath G:\RAMDisk.img
.EXAMPLE
  .\Resize-RamDiskImage.ps1 -NewSizeGB 8          # after stopping the RAMDisk
.EXAMPLE
  .\Resize-RamDiskImage.ps1 -PostCheck             # right after starting it again
.EXAMPLE
  .\Resize-RamDiskImage.ps1 -Rollback              # if anything is wrong (RAMDisk stopped)
#>
[CmdletBinding(DefaultParameterSetName = 'Resize')]
param(
    [string]$ImagePath,
    [Parameter(ParameterSetName = 'Resize')][Parameter(ParameterSetName = 'ReadyCheck')][int]$NewSizeGB,
    [Parameter(ParameterSetName = 'ReadyCheck', Mandatory)][switch]$ReadyCheck,
    [Parameter(ParameterSetName = 'Verify', Mandatory)][switch]$VerifyOnly,
    [Parameter(ParameterSetName = 'Rollback', Mandatory)][switch]$Rollback,
    [Parameter(ParameterSetName = 'PostCheck', Mandatory)][switch]$PostCheck,
    [Parameter(ParameterSetName = 'Resize')][switch]$Force,
    [switch]$Guided,
    [string]$ConfigKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\RAMDiskVE\Parameters',
    [Parameter(ParameterSetName = 'Resize')]
    [ValidateSet('Copy', 'Prepare', 'Mount', 'CheckBefore', 'Grow', 'CheckAfter', 'Dismount', 'Finalize', 'Verify', 'SwapLink', 'Swap', 'Registry')]
    [string]$FailAt,
    [Parameter(ParameterSetName = 'Resize')][switch]$Crash
)

$ErrorActionPreference = 'Stop'
# TEMP may be on the RAMDisk itself. When that disk is gone, Add-Type below (and so -Rollback) would fail,
# so this process always uses a folder on the system drive.
$safeTemp = @("$env:LOCALAPPDATA\Temp", "$env:SystemRoot\Temp") | Where-Object { Test-Path -LiteralPath $_ -PathType Container } | Select-Object -First 1
if ($safeTemp) { $env:TEMP = $safeTemp; $env:TMP = $safeTemp }
$Mode = $PSCmdlet.ParameterSetName
$ActiveKey = "$ConfigKey\Active"
$GuiProcesses = 'AMD_RAMDisk', 'RAMDisk', 'rdc', 'rdcq'
$DriverErrors = 'Incorrect image|cannot load|Unable to open file for disk image load|Demand load from disk failed|data may be lost|marked dirty|Failed to read|Background update failed|for background update|Failed to allocate'

Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.IO;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Microsoft.Win32.SafeHandles;
public static class RdResize {
    public static readonly byte[] Magic = new Guid("8746ddf4-b44d-4af9-942c-752f92fb3da9").ToByteArray();
    public const int HeaderLen = 0x30;

    public static long BitmapBytes(long pages) { return ((pages + 63) >> 6) << 3; }

    public static byte[] ReadAt(FileStream fs, long off, int len) {
        byte[] b = new byte[len]; fs.Seek(off, SeekOrigin.Begin);
        int got = 0;
        while (got < len) { int n = fs.Read(b, got, len - got); if (n <= 0) throw new IOException("short read"); got += n; }
        return b;
    }
    public static void WriteAt(FileStream fs, long off, byte[] b) {
        fs.Seek(off, SeekOrigin.Begin); fs.Write(b, 0, b.Length);
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateHardLinkW(string link, string existing, IntPtr sa);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool MoveFileExW(string from, string to, uint flags);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetFileInformationByHandle(SafeFileHandle h, [Out] uint[] info);
    [DllImport("advapi32.dll")]
    static extern int RegFlushKey(SafeRegistryHandle h);

    public static void HardLink(string link, string existing) {
        if (!CreateHardLinkW(link, existing, IntPtr.Zero)) throw new Win32Exception(Marshal.GetLastWin32Error(), "hard link " + link + " failed: " + new Win32Exception(Marshal.GetLastWin32Error()).Message);
    }
    // Atomic rename over an existing file (REPLACE_EXISTING | WRITE_THROUGH): the target path always exists.
    public static void MoveReplace(string from, string to) {
        if (!MoveFileExW(from, to, 0x1 | 0x8)) throw new Win32Exception(Marshal.GetLastWin32Error(), "rename to " + to + " failed: " + new Win32Exception(Marshal.GetLastWin32Error()).Message);
    }
    static string FileId(string path) {
        using (FileStream f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
            uint[] i = new uint[13];   // BY_HANDLE_FILE_INFORMATION: [7] volume serial, [11],[12] file index
            if (!GetFileInformationByHandle(f.SafeFileHandle, i)) throw new Win32Exception(Marshal.GetLastWin32Error());
            return i[7] + ":" + i[11] + ":" + i[12];
        }
    }
    // True if both names refer to the same file (hard links).
    public static bool SameFile(string a, string b) { return FileId(a) == FileId(b); }
    // Writes text so that a power cut leaves either the old or the new content, never a partial file.
    public static void WriteDurable(string path, string text) {
        string tmp = path + ".new"; byte[] b = new System.Text.UTF8Encoding(false).GetBytes(text);
        using (FileStream o = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None)) { o.Write(b, 0, b.Length); o.Flush(true); }
        MoveReplace(tmp, path);
    }
    public static void FlushKey(SafeRegistryHandle h) { int e = RegFlushKey(h); if (e != 0) throw new Win32Exception(e); }

    static string Hex(byte[] h) { return BitConverter.ToString(h).Replace("-", ""); }

    // Copies src (from offset 0) to a new file dst, flushes it to disk, returns SHA-256 of what was read.
    public static string CopyHash(FileStream src, string dst) {
        byte[] buf = new byte[16 << 20];
        using (SHA256 sha = SHA256.Create())
        using (FileStream o = new FileStream(dst, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 20)) {
            src.Seek(0, SeekOrigin.Begin);
            int n;
            while ((n = src.Read(buf, 0, buf.Length)) > 0) { sha.TransformBlock(buf, 0, n, null, 0); o.Write(buf, 0, n); }
            sha.TransformFinalBlock(buf, 0, 0);
            o.Flush(true);
            return Hex(sha.Hash);
        }
    }
    public static string HashFile(string path) {
        using (FileStream f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20, FileOptions.SequentialScan))
        using (SHA256 sha = SHA256.Create()) return Hex(sha.ComputeHash(f));
    }

    // Walks every 4 KiB page of the raw disk. For each non-zero page whose bit is clear:
    // counts it, and sets the bit if setBits. Returns the number of such pages.
    public static long ScanPages(FileStream fs, long diskBytes, byte[] bitmap, bool setBits) {
        const int Chunk = 4 << 20;
        byte[] buf = new byte[Chunk]; ulong[] w = new ulong[Chunk / 8];
        long missing = 0;
        fs.Seek(0, SeekOrigin.Begin);
        for (long pos = 0; pos < diskBytes; pos += Chunk) {
            int len = (int)Math.Min(Chunk, diskBytes - pos), got = 0;
            while (got < len) { int n = fs.Read(buf, got, len - got); if (n <= 0) throw new IOException("short read"); got += n; }
            Buffer.BlockCopy(buf, 0, w, 0, len);
            for (int p = 0; p < len / 4096; p++) {
                bool nz = false;
                for (int i = p * 512, e = i + 512; i < e; i++) if (w[i] != 0) { nz = true; break; }
                if (!nz) continue;
                long page = (pos >> 12) + p;
                int idx = (int)(page >> 3), bit = 1 << (int)(page & 7);
                if ((bitmap[idx] & bit) == 0) { missing++; if (setBits) bitmap[idx] |= (byte)bit; }
            }
        }
        return missing;
    }

    // 512-byte fixed-VHD footer (all fields big-endian).
    public static byte[] VhdFooter(long size) {
        byte[] f = new byte[512];
        Action<int, ulong, int> be = (o, v, n) => { for (int i = 0; i < n; i++) f[o + i] = (byte)(v >> (8 * (n - 1 - i))); };
        System.Text.Encoding.ASCII.GetBytes("conectix").CopyTo(f, 0);
        be(8, 2, 4); be(12, 0x00010000, 4); be(16, ulong.MaxValue, 8);
        be(24, (ulong)(DateTime.UtcNow - new DateTime(2000, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds, 4);
        System.Text.Encoding.ASCII.GetBytes("rdrs").CopyTo(f, 28); be(32, 0x00010000, 4);
        System.Text.Encoding.ASCII.GetBytes("Wi2k").CopyTo(f, 36);
        be(40, (ulong)size, 8); be(48, (ulong)size, 8);
        long ts = Math.Min(size / 512, 65535L * 16 * 255); long spt, heads, cth;
        if (ts >= 65535L * 16 * 63) { spt = 255; heads = 16; cth = ts / spt; }
        else {
            spt = 17; cth = ts / spt; heads = Math.Max(4, (cth + 1023) / 1024);
            if (cth >= heads * 1024 || heads > 16) { spt = 31; heads = 16; cth = ts / spt; }
            if (cth >= heads * 1024) { spt = 63; heads = 16; cth = ts / spt; }
        }
        be(56, (ulong)(cth / heads), 2); f[58] = (byte)heads; f[59] = (byte)spt;
        be(60, 2, 4);
        Guid.NewGuid().ToByteArray().CopyTo(f, 68);
        uint sum = 0; foreach (byte b in f) sum += b;
        be(64, ~sum, 4);
        return f;
    }

    // Content manifest of a volume: one sorted line per entry, "type<TAB>size<TAB>sha256<TAB>relative path".
    // type D = directory, F = file, R = reparse point (not followed), E = unreadable directory.
    // Top-level names in skipTop (e.g. "System Volume Information") are left out.
    public static List<string> Manifest(string root, string[] skipTop) {
        List<string> outp = new List<string>();
        using (SHA256 sha = SHA256.Create()) Walk(root, root, skipTop, outp, sha);
        outp.Sort(StringComparer.Ordinal);
        return outp;
    }
    static void Walk(string root, string dir, string[] skipTop, List<string> outp, SHA256 sha) {
        List<string> entries;
        try { entries = new List<string>(Directory.EnumerateFileSystemEntries(dir)); }
        catch (Exception e) { outp.Add("E\t\t" + e.GetType().Name + "\t" + dir.Substring(root.Length)); return; }
        foreach (string p in entries) {
            string rel = p.Substring(root.Length);
            if (dir == root) {
                bool skip = false;
                foreach (string s in skipTop) if (string.Equals(s, rel, StringComparison.OrdinalIgnoreCase)) skip = true;
                if (skip) continue;
            }
            FileAttributes a;
            try { a = File.GetAttributes(p); } catch (Exception e) { outp.Add("F\t0\tUNREADABLE:" + e.GetType().Name + "\t" + rel); continue; }
            if ((a & FileAttributes.ReparsePoint) != 0) { outp.Add("R\t\t\t" + rel); continue; }
            if ((a & FileAttributes.Directory) != 0) { outp.Add("D\t\t\t" + rel); Walk(root, p, skipTop, outp, sha); continue; }
            long len = 0; string h;
            try {
                len = new FileInfo(p).Length;
                using (FileStream fs = new FileStream(p, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 20, FileOptions.SequentialScan))
                    h = Hex(sha.ComputeHash(fs));
            } catch (Exception e) { h = "UNREADABLE:" + e.GetType().Name; }
            outp.Add("F\t" + len + "\t" + h + "\t" + rel);
        }
    }
}
'@

# ---------------------------------------------------------------- helpers
function Step($m) { Write-Host "==> $m" -ForegroundColor Cyan }
function Info($m) { Write-Host "    $m" }
function Ok($m)   { Write-Host "    OK   $m" -ForegroundColor Green }
function Warn($m) { Write-Host "    WARN $m" -ForegroundColor Yellow }
function Check($cond, $msg) { if (-not $cond) { throw "CHECK FAILED: $msg" }; Ok $msg }
function GiB($b) { '{0:N2} GiB' -f ($b / 1GB) }
function Strip-NtPath($p) { if ($p) { $p -replace '^\\\?\?\\', '' } }
function Full-Path($p) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) }
function Fail-Point($phase) {
    if ($FailAt -ne $phase) { return }
    if ($Crash) { Write-Host "INJECTED CRASH after phase '$phase'"; [Diagnostics.Process]::GetCurrentProcess().Kill(); Start-Sleep 30 }
    throw "INJECTED FAILURE after phase '$phase' (-FailAt)"
}
function Is-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Reads and validates an image from an open stream; returns its layout.
function Read-Image([IO.FileStream]$fs) {
    $len = $fs.Length
    if ($len % 4096 -eq 0) { throw "File length is a multiple of 4096: a version-1 (raw) image, or not a RAMDisk image. Not supported." }
    # Footer length = 0x30 + ceil(pages/64)*8 and disk = pages*4096; solve for pages.
    $pages = [long][Math]::Floor(($len - [RdResize]::HeaderLen) / 4096.125)
    $found = $null
    foreach ($p in ($pages - 2)..($pages + 2)) {
        if ($p -gt 0 -and ($p * 4096 + [RdResize]::HeaderLen + [RdResize]::BitmapBytes($p)) -eq $len) { $found = $p }
    }
    if (-not $found) { throw "File length $len does not match any RAMDisk v2 layout." }
    $disk = $found * 4096
    $hdr = [RdResize]::ReadAt($fs, $disk, [RdResize]::HeaderLen)
    if ([BitConverter]::ToString($hdr, 0, 16) -ne [BitConverter]::ToString([RdResize]::Magic)) { throw "Footer magic GUID not found at offset $disk." }
    $footLen = [BitConverter]::ToUInt64($hdr, 0x10)
    if ($disk + $footLen -ne $len) { throw "Footer length field ($footLen) is inconsistent with file length." }
    $flags = [BitConverter]::ToUInt32($hdr, 0x1C)
    $mbr = [RdResize]::ReadAt($fs, 0, 512)
    if ($mbr[510] -ne 0x55 -or $mbr[511] -ne 0xAA) { throw "No MBR boot signature at sector 0." }
    $pstart = [long][BitConverter]::ToUInt32($mbr, 0x1C6)
    $others = 0; foreach ($i in 1..3) { if ($mbr[0x1C2 + 16 * $i] -ne 0) { $others++ } }
    $boot = [RdResize]::ReadAt($fs, $pstart * 512, 512)
    [pscustomobject]@{
        Length = $len; Pages = $found; DiskBytes = $disk; Header = $hdr
        Bitmap = [RdResize]::ReadAt($fs, $disk + [RdResize]::HeaderLen, [int]([RdResize]::BitmapBytes($found)))
        Sequence = [BitConverter]::ToUInt32($hdr, 0x18); Dirty = [bool]($flags -band 1)
        Instance = [Guid]::new([byte[]]$hdr[0x20..0x2F])
        Mbr = $mbr; Signature = [BitConverter]::ToUInt32($mbr, 0x1B8)
        PartType = $mbr[0x1C2]; PartStart = $pstart; PartSectors = [long][BitConverter]::ToUInt32($mbr, 0x1CA); OtherParts = $others
        IsNtfs = [Text.Encoding]::ASCII.GetString($boot, 3, 4) -eq 'NTFS'; NtfsSectors = [BitConverter]::ToUInt64($boot, 0x28)
    }
}

function Show-Image($img) {
    Info ("Disk size      : {0} ({1} pages), file length {2}" -f (GiB $img.DiskBytes), $img.Pages, $img.Length)
    Info ("Footer         : seq={0} dirty={1} instance={2}" -f $img.Sequence, $img.Dirty, $img.Instance)
    Info ("MBR signature  : 0x{0:X8}" -f $img.Signature)
    Info ("Partition 1    : type 0x{0:X2}, start LBA {1}, {2} ({3} sectors), other partitions: {4}" -f $img.PartType, $img.PartStart, (GiB ($img.PartSectors * 512)), $img.PartSectors, $img.OtherParts)
    Info ("NTFS           : {0}, volume {1} ({2} sectors)" -f $img.IsNtfs, (GiB ($img.NtfsSectors * 512)), $img.NtfsSectors)
}

function Assert-Layout($img) {
    Check ($img.PartType -ne 0xEE) "MBR-partitioned (not GPT)"
    Check ($img.OtherParts -eq 0 -and $img.IsNtfs) "exactly one partition, NTFS"
    Check (($img.PartStart + $img.PartSectors) * 512 -le $img.DiskBytes) "partition fits inside the disk"
}

function Get-RegPages {
    $p = Get-Item -LiteralPath $ConfigKey
    $a = Get-Item -LiteralPath $ActiveKey -ErrorAction SilentlyContinue
    $r = [ordered]@{ Param = $p.GetValue('SizeIn4kPages'); ParamKind = $null; Active = $null; ActiveKind = $null }
    if ($null -ne $r.Param) { $r.ParamKind = "$($p.GetValueKind('SizeIn4kPages'))" }
    if ($a -and $null -ne $a.GetValue('SizeIn4KPages')) { $r.Active = $a.GetValue('SizeIn4KPages'); $r.ActiveKind = "$($a.GetValueKind('SizeIn4KPages'))" }
    [pscustomobject]$r
}

# Active is the driver's own copy of Parameters: made at every successful start, deleted when it refuses an image.
# So after a failed start it is missing, and that must not stop a rollback.
function Set-RegPages([long]$pages) {
    $active = Test-Path -LiteralPath $ActiveKey
    Set-ItemProperty -LiteralPath $ConfigKey -Name SizeIn4kPages -Value ([int]$pages) -Type DWord
    if ($active) { Set-ItemProperty -LiteralPath $ActiveKey -Name SizeIn4KPages -Value ([int]$pages) -Type DWord }
    foreach ($k in $ConfigKey, $ActiveKey | Where-Object { Test-Path -LiteralPath $_ }) { [RdResize]::FlushKey((Get-Item -LiteralPath $k).Handle) }   # on disk now, not in the lazy writer
    $rp = Get-RegPages
    Check ($rp.Param -eq $pages -and $rp.ParamKind -eq 'DWord' -and (-not $active -or ($rp.Active -eq $pages -and $rp.ActiveKind -eq 'DWord'))) "registry SizeIn4kPages = $pages in Parameters $(if ($active) { 'and Active ' } else { '(no Active key; the driver makes it at its next start) ' })(read back)"
}

# The RAMDisk must be stopped and its GUI closed. Only meaningful for the configured image.
function Assert-Quiet {
    if (-not $isConfigured) { return }
    $drv = $cfg.DiskDrive
    if ($drv -and (Test-Path -LiteralPath $drv)) { throw "$drv exists: the RAMDisk is running. Stop it first." }
    $gui = @(Get-Process -Name $GuiProcesses -ErrorAction SilentlyContinue)
    if ($gui.Count) { throw "RAMDisk GUI/console is running ($(($gui.Name | Sort-Object -Unique) -join ', ')). Close it first." }
    if ($ConfigKey -eq $DefaultKey) {
        $svc = Get-Service RAMDiskVE -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne 'Stopped') {
            $m = "the RAMDiskVE driver is still loaded (status $($svc.Status)) although $drv is absent"
            if ($Mode -eq 'Resize') { throw "$m. Stop the RAMDisk in its GUI (reboot if the GUI asks for it), then try again." }
            # A loaded driver writes to the image path at shutdown and would overwrite the restored original.
            if ($Guided) { throw "$m. Restart Windows and start Migrate-RamDisk.cmd again." }
            Warn $m
        }
    }
    Ok "RAMDisk stopped ($drv absent) and its GUI/console closed"
}

function Save-State($phase) {
    $state.phase = $phase; $state.updatedUtc = (Get-Date).ToUniversalTime().ToString('o')
    [RdResize]::WriteDurable($stateFile, ($state | ConvertTo-Json))
}

# Driver-signing policy (Windows, since April 2026): 'enforced' blocks this cross-signed 2016 driver from loading.
function Get-DriverPolicy {
    try {
        $j = (& "$env:SystemRoot\System32\CiTool.exe" -lp -json | Out-String | ConvertFrom-Json).Policies
        $on = @($j | Where-Object { $_.IsEnforced -and $_.IsAuthorized } | ForEach-Object { "$($_.PolicyID)".Trim('{}') })
        if ($on -contains '8F9CB695-5D48-48D6-A329-7202B44607E3') { return 'enforced' }
        if ($on -contains '784C4414-79F4-4C32-A6A5-F0FB42A51D0D') { return 'evaluation' }
        if ($null -ne $j) { return 'off' }
    } catch {}
    'unknown'
}

# Puts the original image back at $ImagePath if a swap happened. Never deletes data: a resized image that
# was in place is kept as $rejected. The backup's existence and file identity decide, not the file length:
# a blank image made by the driver has the same length as the original.
function Restore-Original([long]$origLen, [string]$sha) {
    $img = Get-Item -LiteralPath $ImagePath -Force -ErrorAction SilentlyContinue
    if (-not (Test-Path -LiteralPath $bak)) {
        if (-not $img) { throw "Neither $ImagePath nor $bak exists: cannot restore automatically." }
        if ($img.Length -ne $origLen) { throw "$ImagePath is not the original and $bak not found: cannot restore automatically." }
        Ok "no swap to undo: original image is in place at $ImagePath"; return
    }
    if ($img -and [RdResize]::SameFile($ImagePath, $bak)) {
        Remove-Item -LiteralPath $bak -Force      # second name of the same file; the image itself stays
        Ok "no swap to undo: original image is in place at $ImagePath"; return
    }
    if ($sha) { Check ([RdResize]::HashFile($bak) -eq $sha) "backup is byte-identical to the original (SHA-256)" }
    if ($img) {
        if (Test-Path -LiteralPath $rejected) {
            # A restore that was interrupted between the link and the rename leaves both names on one file.
            if (-not [RdResize]::SameFile($rejected, $ImagePath)) { throw "$rejected already exists; move it away, then run -Rollback again." }
        } else { [RdResize]::HardLink($rejected, $ImagePath) }
        Info "replaced image kept as $rejected"
    }
    [RdResize]::MoveReplace($bak, $ImagePath)
    Check ((Get-Item -LiteralPath $ImagePath -Force).Length -eq $origLen) "original image restored to $ImagePath"
}

function Scan-Volume($vol, $when) {
    $r = $null
    try { $r = $vol | Repair-Volume -Scan -ErrorAction Stop } catch { Warn "Repair-Volume failed ($($_.Exception.Message)); falling back to chkdsk" }
    if ($null -ne $r) { Check ("$r" -eq 'NoErrorsFound') "file system scan ($when): $r"; return }
    & chkdsk.exe $vol.Path.TrimEnd('\') | ForEach-Object { Info $_ }
    Check ($LASTEXITCODE -eq 0) "chkdsk ($when) exit code $LASTEXITCODE"
}

function Get-Manifest($root, $what) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $m = [RdResize]::Manifest($root, [string[]]@('System Volume Information'))
    $files = @($m | Where-Object { $_[0] -eq 'F' }); $bytes = 0L; foreach ($l in $files) { $bytes += [long]($l.Split("`t")[1]) }
    $unread = @($files | Where-Object { $_ -match "`tUNREADABLE:" }); $odd = @($m | Where-Object { $_[0] -eq 'E' -or $_[0] -eq 'R' })
    Info ("manifest {0}: {1} files ({2}), {3} dirs, {4} reparse/unlistable, {5} unreadable, {6:N0}s" -f $what, $files.Count, (GiB $bytes), @($m | Where-Object { $_[0] -eq 'D' }).Count, $odd.Count, $unread.Count, $sw.Elapsed.TotalSeconds)
    foreach ($l in ($unread + $odd | Select-Object -First 10)) { Warn "not hashed: $l" }
    , $m
}

function Compare-Manifest($a, $b, $what) {
    $same = $a.Count -eq $b.Count
    if ($same) { for ($i = 0; $i -lt $a.Count; $i++) { if ($a[$i] -cne $b[$i]) { $same = $false; break } } }
    if (-not $same) {
        $d = @(Compare-Object -CaseSensitive ([string[]]$a) ([string[]]$b))
        Warn "$($d.Count) differing manifest lines (<= only in first, => only in second); first 30:"
        $d | Select-Object -First 30 | ForEach-Object { Info ("{0} {1}" -f $_.SideIndicator, $_.InputObject) }
    }
    Check $same "$what ($($a.Count) entries identical: names, sizes, SHA-256)"
}

# ---------------------------------------------------------------- resize
function Invoke-Resize {
    $lock = $null; $fs = $null; $mounted = $false; $swapped = $false; $regChanged = $false; $origLen = 0
    $ownsFiles = $false     # true once this run may have created work/manifest/state files (cleanup only touches those)
    # Ctrl+C would skip the cleanup in 'catch', so it is ignored while this runs. (Closing the window or a crash: use -Rollback.)
    $ctrlC = $false; try { [Console]::TreatControlCAsInput = $true; $ctrlC = $true } catch {}
    try {
        Step "Preflight"
        Check (Is-Admin) "running elevated"
        if (-not $NewSizeGB) { throw "Specify -NewSizeGB." }
        Check (Test-Path -LiteralPath $ImagePath -PathType Leaf) "image exists: $ImagePath"
        foreach ($p in $work, $bak, $stateFile, "$stateFile.new", $rejected, $manifestFile) {
            if (Test-Path -LiteralPath $p) { throw "Leftover from a previous run: $p. If a run was interrupted, use -Rollback; otherwise inspect and remove it." }
        }
        Ok "no leftovers from a previous run"
        if ($isConfigured) {
            Info "target is the CONFIGURED RAMDisk image (registry: $ConfigKey)"
            Check ($cfgSave -and (Full-Path $cfgSave) -eq $ImagePath) "SaveImageFile is the same file as LoadImageFile"
            Check ([bool]$cfg.DiskDrive) "DiskDrive configured ($($cfg.DiskDrive))"
            Assert-Quiet
            if ($ConfigKey -eq $DefaultKey -and (Get-DriverPolicy) -eq 'enforced') { throw "Windows Driver Policy is in ENFORCEMENT mode: Windows will not load the RAMDisk driver at any size. Solve that first." }
        } else {
            Info "target is NOT the configured image: registry will not be changed"
        }
        $orig = Get-Item -LiteralPath $ImagePath -Force
        $origLen = $orig.Length; $origLwt = $orig.LastWriteTimeUtc
        $newPages = [long]$NewSizeGB * 262144; $newDisk = $newPages * 4096
        $newLen = $newDisk + [RdResize]::HeaderLen + [RdResize]::BitmapBytes($newPages)
        $ram = (Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory
        Check ($newDisk -le $ram - 8GB) "new size $(GiB $newDisk) leaves at least 8 GiB of RAM ($(GiB $ram) installed)"
        $avail = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB
        if ($isConfigured -and $avail -lt $newDisk + 2GB) { Warn "only $(GiB $avail) of memory is free now; close programs before starting the $(GiB $newDisk) disk" }
        if ($newDisk -gt $ram / 2) { Warn "new size is more than half of installed RAM" }
        $free = (Get-PSDrive ([IO.Path]::GetPathRoot($ImagePath).Substring(0, 1))).Free
        Check ($free -gt $newLen + 1GB) "free space on $([IO.Path]::GetPathRoot($ImagePath)) $(GiB $free) (need $(GiB ($newLen + 1GB)))"

        Step "Locking the original (read-only share) and validating it"
        $lock = [IO.File]::Open($ImagePath, 'Open', 'Read', 'Read')
        $img = Read-Image $lock; Show-Image $img
        Assert-Layout $img
        if ($img.Dirty) {
            if ($isConfigured) { throw "The configured image is marked dirty (unclean save). Not resizing it. Start/stop the RAMDisk cleanly first." }
            if (-not $Force) { throw "Image is marked dirty. Use -Force (non-configured images only)." }
            Warn "image is dirty; continuing because of -Force"
        } else { Ok "image not dirty" }
        Check ($newDisk -gt $img.DiskBytes) "new size $(GiB $newDisk) is larger than current $(GiB $img.DiskBytes)"
        $missing = [RdResize]::ScanPages($lock, $img.DiskBytes, $img.Bitmap, $false)
        Check ($missing -eq 0) "UsedMap of the original covers every non-zero page"
        if ($isConfigured) {
            $rp = Get-RegPages
            Check ($rp.Param -eq $img.Pages -and $rp.Active -eq $img.Pages -and $rp.ParamKind -eq 'DWord' -and $rp.ActiveKind -eq 'DWord') "registry SizeIn4kPages (Parameters=$($rp.Param), Active=$($rp.Active)) matches the image ($($img.Pages)), both DWORD"
        }

        $script:state = [ordered]@{
            image = $ImagePath; work = $work; backup = $bak; configKey = $ConfigKey; configured = [bool]$isConfigured
            oldPages = $img.Pages; newPages = $newPages; originalLength = $origLen; newLength = $newLen
            originalSha256 = $null; startedUtc = (Get-Date).ToUniversalTime().ToString('o'); swappedUtc = $null; phase = $null; updatedUtc = $null
        }
        $ownsFiles = $true
        Save-State 'copying'

        Step "Copying to work file $work"
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $h1 = [RdResize]::CopyHash($lock, $work)
        $h2 = [RdResize]::HashFile($work)
        Check ($h1 -eq $h2) ("work copy is byte-identical to the original (SHA-256 {0}, {1:N0}s)" -f $h1, $sw.Elapsed.TotalSeconds)
        $state.originalSha256 = $h1; Save-State 'copied'
        $wa = (Get-Item -LiteralPath $work).Attributes
        Check (-not ($wa -band ([IO.FileAttributes]::SparseFile -bor [IO.FileAttributes]::Compressed -bor [IO.FileAttributes]::Encrypted))) "work file is not sparse/compressed/encrypted (mountable): $wa"
        Fail-Point 'Copy'

        Step "Preparing work file: extend to $(GiB $newDisk), temporary disk signature, VHD footer"
        $used = @(Get-Disk | ForEach-Object { [uint32]$_.Signature }) + $img.Signature
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create(); $tmpSig = New-Object byte[] 4
        do { $rng.GetBytes($tmpSig); $tmpSigU = [BitConverter]::ToUInt32($tmpSig, 0) } while ($tmpSigU -eq 0 -or $used -contains $tmpSigU)
        $fs = [IO.File]::Open($work, 'Open', 'ReadWrite', 'None')
        $fs.SetLength($img.DiskBytes)        # drop the RAMDisk footer (kept in memory)
        $fs.SetLength($newDisk)              # new space reads as zeros
        [RdResize]::WriteAt($fs, 0x1B8, $tmpSig)
        [RdResize]::WriteAt($fs, $newDisk, [RdResize]::VhdFooter($newDisk))
        $fs.Flush($true); $fs.Dispose(); $fs = $null
        Info ("temporary signature 0x{0:X8} (original 0x{1:X8})" -f $tmpSigU, $img.Signature)
        Save-State 'prepared'
        Fail-Point 'Prepare'

        Step "Mounting work file"
        $mounted = $true    # set first so cleanup always tries to dismount
        Mount-DiskImage -ImagePath $work -StorageType VHD -NoDriveLetter -Access ReadWrite | Out-Null
        $disk = $null
        for ($i = 0; $i -lt 60 -and -not $disk; $i++) {
            $disk = Get-DiskImage -ImagePath $work | Get-Disk -ErrorAction SilentlyContinue
            if (-not $disk) { Start-Sleep -Milliseconds 500 }
        }
        if (-not $disk) { throw "Mounted VHD did not show up as a disk." }
        if ($disk.IsOffline)  { Set-Disk -Number $disk.Number -IsOffline $false }
        if ($disk.IsReadOnly) { Set-Disk -Number $disk.Number -IsReadOnly $false }
        $disk = Get-Disk -Number $disk.Number
        Check ([uint32]$disk.Signature -eq $tmpSigU) ("mounted as disk {0} with the temporary signature 0x{1:X8}" -f $disk.Number, [uint32]$disk.Signature)
        $part = $null
        for ($i = 0; $i -lt 60 -and -not $part; $i++) {
            $part = Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue | Where-Object { $_.Offset -eq $img.PartStart * 512 }
            if (-not $part) { Start-Sleep -Milliseconds 500 }
        }
        if (-not $part) { throw "Could not find the NTFS partition on the mounted VHD." }
        if ([int]$part.DriveLetter -ne 0) {
            Warn "Windows assigned $($part.DriveLetter): despite -NoDriveLetter; removing it"
            Remove-PartitionAccessPath -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber -AccessPath "$($part.DriveLetter):\"
        }
        $vol = $null
        for ($i = 0; $i -lt 60 -and -not $vol; $i++) {
            $vol = Get-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber | Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.FileSystem -eq 'NTFS' }
            if (-not $vol) { Start-Sleep -Milliseconds 500 }
        }
        if (-not $vol) { throw "NTFS volume on the mounted VHD did not come online." }
        Ok "volume $($vol.Path) online, NTFS, $(GiB $vol.Size), no drive letter"
        Save-State 'mounted'
        Fail-Point 'Mount'

        Step "Checking the file system and hashing every file (before growing)"
        Scan-Volume $vol 'before'
        $mA = Get-Manifest $vol.Path 'before'
        Fail-Point 'CheckBefore'

        Step "Growing the partition and NTFS"
        $max = (Get-PartitionSupportedSize -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber).SizeMax
        Check ($max -gt $part.Size) "partition can grow: $(GiB $part.Size) -> $(GiB $max)"
        Resize-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber -Size $max
        $part2 = Get-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber
        Check ($part2.Size -eq $max) "partition is now $(GiB $part2.Size)"
        for ($i = 0; $i -lt 20; $i++) {
            $vol2 = $part2 | Get-Volume
            if ($vol2.Size -gt $max - 1MB) { break }
            Start-Sleep -Milliseconds 500
        }
        Check ($vol2.Size -gt $max - 1MB) "NTFS volume is now $(GiB $vol2.Size)"
        Fail-Point 'Grow'

        Step "Checking the file system and hashing every file (after growing)"
        Scan-Volume $vol2 'after'
        $mB = Get-Manifest $vol2.Path 'after'
        Compare-Manifest $mA $mB "every file and folder unchanged by the resize"
        [IO.File]::WriteAllLines($manifestFile, [string[]]$mB)
        Save-State 'checked'
        Fail-Point 'CheckAfter'

        Step "Dismounting"
        Dismount-DiskImage -ImagePath $work | Out-Null
        for ($i = 0; $i -lt 60 -and (Get-DiskImage -ImagePath $work).Attached; $i++) { Start-Sleep -Milliseconds 500 }
        Check (-not (Get-DiskImage -ImagePath $work).Attached) "work file detached"
        $mounted = $false
        Fail-Point 'Dismount'

        Step "Finalizing: strip VHD footer, restore signature, rebuild UsedMap, write RAMDisk footer"
        for ($i = 0; $i -lt 20 -and -not $fs; $i++) {
            try { $fs = [IO.File]::Open($work, 'Open', 'ReadWrite', 'None') } catch { if ($i -eq 19) { throw }; Start-Sleep -Milliseconds 500 }
        }
        $sigNow = [RdResize]::ReadAt($fs, 0x1B8, 4)
        Check ([BitConverter]::ToUInt32($sigNow, 0) -eq $tmpSigU) "Windows left the temporary signature as it was"
        $fs.SetLength($newDisk)
        # Restore the original signature and partition-1 entry except its sector count. Windows rewrites the CHS
        # fields from the VHD geometry; keep the driver's own values so the only MBR change is the size.
        [RdResize]::WriteAt($fs, 0x1B8, [byte[]]$img.Mbr[0x1B8..0x1C9])
        $bitmap = New-Object byte[] ([RdResize]::BitmapBytes($newPages))
        [Array]::Copy($img.Bitmap, $bitmap, $img.Bitmap.Length)
        $added = [RdResize]::ScanPages($fs, $newDisk, $bitmap, $true)
        Info "marked $added additional non-zero pages in the UsedMap"
        $hdr = [byte[]]$img.Header.Clone()
        [BitConverter]::GetBytes([uint64]([RdResize]::HeaderLen + $bitmap.Length)).CopyTo($hdr, 0x10)
        [RdResize]::WriteAt($fs, $newDisk, $hdr)
        [RdResize]::WriteAt($fs, $newDisk + [RdResize]::HeaderLen, $bitmap)
        $fs.Flush($true)
        Save-State 'finalized'
        Fail-Point 'Finalize'

        Step "Verifying the finished work file"
        $res = Read-Image $fs; Show-Image $res
        Assert-Layout $res
        Check ($res.Length -eq $newLen -and $res.Pages -eq $newPages) "length $($res.Length) = expected $newLen ($newPages pages)"
        $missing = [RdResize]::ScanPages($fs, $res.DiskBytes, $res.Bitmap, $false)
        Check ($missing -eq 0) "UsedMap covers every non-zero page"
        $hd = @(0..0x2F | Where-Object { ($_ -lt 0x10 -or $_ -gt 0x17) -and $img.Header[$_] -ne $res.Header[$_] })
        Check ($hd.Count -eq 0) "header identical to the original except footer length (seq, flags, instance kept)"
        $allowed = 0x1CA, 0x1CB, 0x1CC, 0x1CD
        $md = @(0..511 | Where-Object { $img.Mbr[$_] -ne $res.Mbr[$_] -and $allowed -notcontains $_ })
        foreach ($o in $md) { Warn ("MBR byte 0x{0:X3}: 0x{1:X2} -> 0x{2:X2}" -f $o, $img.Mbr[$o], $res.Mbr[$o]) }
        Check ($md.Count -eq 0) "MBR identical to the original except the partition-1 sector count; signature 0x$('{0:X8}' -f $res.Signature) restored"
        Check ($res.PartStart -eq $img.PartStart -and $res.PartType -eq $img.PartType) "partition start and type unchanged"
        Check ($res.PartSectors * 512 -eq $part2.Size) "partition entry matches what Windows reported"
        Check ($res.NtfsSectors -le $res.PartSectors -and $res.NtfsSectors -ge $res.PartSectors - 8) "NTFS fills the partition"
        $fs.Dispose(); $fs = $null
        Fail-Point 'Verify'

        Step "Swapping the work file in (original kept as $bak)"
        Assert-Quiet
        $lock.Dispose(); $lock = $null
        $o = Get-Item -LiteralPath $ImagePath -Force
        Check ($o.Length -eq $origLen -and $o.LastWriteTimeUtc -eq $origLwt) "original unchanged during the run (length and LastWriteTime)"
        # The new file gets the original's permissions (a rename keeps the work file's own).
        Set-Acl -LiteralPath $work -AclObject (Get-Acl -LiteralPath $ImagePath)
        Save-State 'swapping'
        $swapped = $true    # from here on, cleanup must consider the swap
        [RdResize]::HardLink($bak, $ImagePath)          # the original now has two names
        Fail-Point 'SwapLink'
        [RdResize]::MoveReplace($work, $ImagePath)      # atomic: the path holds the old or the new file, never nothing
        Check ((Get-Item -LiteralPath $ImagePath).Length -eq $newLen) "resized image is at $ImagePath"
        Check ((Get-Item -LiteralPath $bak).Length -eq $origLen) "original kept at $bak"
        $state.swappedUtc = (Get-Date).ToUniversalTime().ToString('o'); Save-State 'swapped'
        Fail-Point 'Swap'

        if ($isConfigured) {
            Step "Updating registry SizeIn4kPages: $($img.Pages) -> $newPages"
            $rp = Get-RegPages
            Check ($rp.Param -eq $img.Pages -and $rp.Active -eq $img.Pages) "registry still at the old size"
            $regChanged = $true
            Set-RegPages $newPages
        }
        Save-State 'done'
        Fail-Point 'Registry'

        if ($Guided) { Ok "resize finished"; return }
        Write-Host ""
        if ($isConfigured) {
            Write-Host "DONE. Open the RAMDisk GUI fresh. It must show $($NewSizeGB * 1024) MB and 'load' the image. Change nothing, press Start.`nIf it warns that the image could be OVERWRITTEN, answer NO and run -Rollback. After the start, immediately run:" -ForegroundColor Green
            Write-Host "    $PSCommandPath -PostCheck$(if ($ConfigKey -ne $DefaultKey) { " -ConfigKey '$ConfigKey'" })" -ForegroundColor Green
            Write-Host "If anything is wrong: stop the RAMDisk and run -Rollback. Keep $bak until you're satisfied." -ForegroundColor Green
        } else {
            Write-Host "DONE (not the configured image; registry untouched; it would need SizeIn4kPages = $newPages)." -ForegroundColor Green
        }
    }
    catch {
        $err = $_
        Write-Host "ERROR: $($err.Exception.Message)" -ForegroundColor Red
        Write-Host "Undoing..." -ForegroundColor Yellow
        if ($fs) { try { $fs.Dispose() } catch {} ; $fs = $null }
        if ($mounted) {
            try { Dismount-DiskImage -ImagePath $work | Out-Null; Ok "work file dismounted" } catch { Warn "dismount failed: $($_.Exception.Message)" }
        }
        if ($regChanged) {
            try { Set-RegPages $state.oldPages } catch { Write-Host "COULD NOT RESTORE THE REGISTRY: set SizeIn4kPages back to $($state.oldPages) in $ConfigKey and $ActiveKey by hand." -ForegroundColor Red }
        }
        if ($lock) { $lock.Dispose(); $lock = $null }
        if ($swapped) {
            try { Restore-Original $origLen $state.originalSha256 } catch { Write-Host "COULD NOT RESTORE THE ORIGINAL: $($_.Exception.Message)" -ForegroundColor Red }
        }
        if ($ownsFiles) {
            for ($i = 0; $i -lt 20 -and (Test-Path -LiteralPath $work); $i++) {
                try { Remove-Item -LiteralPath $work -Force } catch { Start-Sleep -Milliseconds 500 }
            }
            if (Test-Path -LiteralPath $work) { Warn "could not delete $work" } else { Ok "work file removed" }
            if (Test-Path -LiteralPath $manifestFile) { Remove-Item -LiteralPath $manifestFile -Force }
            $o = Get-Item -LiteralPath $ImagePath -Force -ErrorAction SilentlyContinue
            if ($o -and $o.Length -eq $origLen) {
                Ok "original image is in place and unchanged in size: $ImagePath"
                if (-not (Test-Path -LiteralPath $bak) -and -not (Test-Path -LiteralPath $rejected) -and -not (Test-Path -LiteralPath $work)) { Remove-Item -LiteralPath $stateFile -Force -ErrorAction SilentlyContinue }
            } else {
                Write-Host "ATTENTION: $ImagePath is not the original. Run -Rollback (state: $stateFile)." -ForegroundColor Red
            }
        }
        throw $err
    }
    finally {
        if ($fs) { $fs.Dispose() }
        if ($lock) { $lock.Dispose() }
        if ($ctrlC) { try { [Console]::TreatControlCAsInput = $false } catch {} }
    }
}

# ---------------------------------------------------------------- rollback
function Invoke-Rollback {
    Step "Rollback"
    Check (Is-Admin) "running elevated"
    Check (Test-Path -LiteralPath $stateFile) "state file found: $stateFile"
    $script:state = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
    Info "state: phase=$($state.phase) oldPages=$($state.oldPages) newPages=$($state.newPages) started=$($state.startedUtc)"
    Assert-Quiet
    if ((Test-Path -LiteralPath $work) -and (Get-DiskImage -ImagePath $work -ErrorAction SilentlyContinue).Attached) {
        Dismount-DiskImage -ImagePath $work | Out-Null; Ok "work file dismounted"
    }
    if ($isConfigured) {
        $rp = Get-RegPages
        if ($Guided -and @($state.oldPages, $state.newPages) -notcontains $rp.Param) { Warn "the registry holds a size that is not from this run ($($rp.Param)); it will be set to $($state.oldPages)" }
        else { Check (@($state.oldPages, $state.newPages) -contains $rp.Param) "registry holds a size from this run ($($rp.Param))" }
    }
    Restore-Original ([long]$state.originalLength) $state.originalSha256
    if ($isConfigured) {
        Set-RegPages ([long]$state.oldPages)
    }
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Force; Ok "work file removed" }
    if (Test-Path -LiteralPath $manifestFile) { Remove-Item -LiteralPath $manifestFile -Force }
    $fs = [IO.File]::Open($ImagePath, 'Open', 'Read', 'Read')
    try { $img = Read-Image $fs; Check ($img.Pages -eq $state.oldPages) "restored image has $($img.Pages) pages" } finally { $fs.Dispose() }
    Save-State 'rolled-back'
    if (Test-Path -LiteralPath "$stateFile.new") { Remove-Item -LiteralPath "$stateFile.new" -Force }
    if ($Guided) { return }
    Write-Host "`nROLLED BACK. Start the RAMDisk from its GUI (after a GUI Stop, a reboot alone does not bring it back); it will load the original $(GiB ($state.oldPages * 4096)) image." -ForegroundColor Green
    Write-Host "Leftovers to delete when satisfied: $stateFile$(if (Test-Path -LiteralPath $rejected) { ", $rejected" })" -ForegroundColor Green
}

# ---------------------------------------------------------------- post-check
function Invoke-PostCheck {
    Step "Post-start check"
    Check (Is-Admin) "running elevated"
    Check (Test-Path -LiteralPath $stateFile) "state file found: $stateFile"
    $st = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
    Check ($st.phase -eq 'done') "resize completed (phase=$($st.phase))"
    Check $isConfigured "image is the configured RAMDisk image"
    $rp = Get-RegPages
    Check ($rp.Param -eq $st.newPages) "Parameters\SizeIn4kPages = $($rp.Param)"
    Check ($rp.Active -eq $st.newPages) "Active\SizeIn4KPages = $($rp.Active) (the driver copies this at start)"
    $since = [datetime]::Parse($st.swappedUtc).ToLocalTime()
    $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'RAMDiskVE'; StartTime = $since } -ErrorAction SilentlyContinue)
    foreach ($e in $ev) { Info ("event {0:yyyy-MM-dd HH:mm:ss}  {1}" -f $e.TimeCreated, ($e.Message -replace '\s+', ' ')) }
    $bad = @($ev | Where-Object { $_.Message -match $DriverErrors })
    Check ($bad.Count -eq 0) "no driver load errors since the swap"
    if ($ConfigKey -eq $DefaultKey) { Check (@($ev | Where-Object { $_.Message -match 'Version 2 image file found' }).Count -gt 0) "driver loaded a version-2 image since the swap" }
    $drv = $cfg.DiskDrive
    Check (Test-Path -LiteralPath $drv) "$drv is present"
    $di = [IO.DriveInfo]::new($drv)
    Check ($di.DriveFormat -eq 'NTFS' -and $di.TotalSize -gt ($st.newPages * 4096) - 64MB) "$drv is NTFS, $(GiB $di.TotalSize)"
    $saved = [IO.File]::ReadAllLines($manifestFile)
    $root = "\\?\$($drv.Substring(0, 2))\"
    $now = Get-Manifest $root 'now'      # \\?\ so that paths over 260 characters work
    # The disk is in use again, so new files are normal. Missing or changed ones are not.
    $h = @{}; foreach ($l in $now) { $f = $l.Split("`t"); $h[$f[3]] = $l }
    $missing = @(); $changed = @(); $locked = @()
    foreach ($l in $saved) {
        $path = $l.Split("`t")[3]
        if (-not $h.ContainsKey($path)) { $missing += $path } elseif ($h[$path] -cne $l) { if ($h[$path] -match "`tUNREADABLE:") { $locked += $path } else { $changed += $path } }
        $h.Remove($path)
    }
    # Programs use the disk again. A difference is normal if the file was written, or its folder changed, after the
    # resize, or if a program holds the file open for writing. Damage would not update those times.
    $normal = $h.Count
    $changed = @(foreach ($p in $changed) {
        if ([IO.File]::GetLastWriteTimeUtc("$root$p") -gt $since.ToUniversalTime()) { $normal++; continue }
        try { [IO.File]::Open("$root$p", 'Open', 'Read', 'Read').Dispose(); $p } catch { $locked += $p }
    })
    $missing = @(foreach ($p in $missing) {
        $up = $p; do { $up = if ($up.Contains('\')) { $up.Substring(0, $up.LastIndexOf('\')) } else { '' } } while ($up -and -not [IO.Directory]::Exists("$root$up"))
        if ([IO.Directory]::GetLastWriteTimeUtc("$root$up") -gt $since.ToUniversalTime()) { $normal++ } else { $p }
    })
    if ($normal) { Info "$normal files or folders added, changed or deleted by programs since the resize (normal)" }
    foreach ($p in ($locked | Select-Object -First 10)) { Info "in use, not compared: $p" }
    foreach ($p in ($missing | Select-Object -First 20)) { Warn "MISSING: $p" }
    foreach ($p in ($changed | Select-Object -First 20)) { Warn "CHANGED: $p" }
    Check ($missing.Count + $changed.Count -eq 0) "$drv contents match the resized image ($($saved.Count) entries; $($missing.Count) missing, $($changed.Count) changed, $($locked.Count) in use)"
    if ($Guided) { return }
    Write-Host "`nPOST-CHECK PASSED. When satisfied, delete $bak, $stateFile and $manifestFile." -ForegroundColor Green
}

# ---------------------------------------------------------------- ready check (before stopping the RAMDisk)
function Invoke-ReadyCheck {
    Step "Ready check (read-only; the image is not opened)"
    $t = { param($cond, $msg) if ($cond) { Ok $msg } else { Write-Host "    FAIL $msg" -ForegroundColor Red; $script:readyBad++ } }
    $script:readyBad = 0
    & $t (Is-Admin) "running elevated"
    & $t $isConfigured "image is the configured RAMDisk image"
    & $t ($cfgSave -and (Full-Path $cfgSave) -eq $ImagePath) "SaveImageFile is the same file as LoadImageFile"
    $rp = Get-RegPages
    & $t ($rp.Param -and $rp.Param -eq $rp.Active) "registry size consistent (Parameters=$($rp.Param), Active=$($rp.Active))"
    $f = Get-Item -LiteralPath $ImagePath -Force -ErrorAction SilentlyContinue
    & $t ($f -and $f.Length -eq [long]$rp.Param * 4096 + [RdResize]::HeaderLen + [RdResize]::BitmapBytes([long]$rp.Param)) "image length matches the registry size"
    $left = @($work, $bak, $stateFile, "$stateFile.new", $rejected, $manifestFile | Where-Object { Test-Path -LiteralPath $_ })
    & $t ($left.Count -eq 0) "no leftovers from a previous run $($left -join ', ')"
    $pol = Get-DriverPolicy
    & $t ($pol -in 'evaluation', 'off') "Windows Driver Policy: $pol (enforced = Windows refuses to load the RAMDisk driver)"
    if ($pol -eq 'evaluation') { Warn "Windows only tolerates this driver while it keeps being used. Don't leave the RAMDisk stopped for weeks, or Windows will start blocking it." }
    if ($NewSizeGB) {
        $new = [long]$NewSizeGB * 1GB; $cur = [long]$rp.Param * 4096; $os = Get-CimInstance Win32_OperatingSystem
        & $t ($new -gt $cur) "new size $(GiB $new) is larger than the current $(GiB $cur)"
        & $t ($new -le (Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory - 8GB) "new size leaves at least 8 GiB of RAM"
        & $t ($os.FreePhysicalMemory * 1KB + $cur -ge $new + 2GB) "enough free memory once the current disk is stopped ($(GiB ($os.FreePhysicalMemory * 1KB)) free now)"
        $free = (Get-PSDrive ([IO.Path]::GetPathRoot($ImagePath).Substring(0, 1))).Free
        & $t ($free -gt $new + 2GB) "free space for the work copy ($(GiB $free))"
        if (-not $Guided) { Write-Host "    ASK  Open the RAMDisk GUI: does its maximum disk size allow $($NewSizeGB * 1024) MB? If not, it will refuse to start the resized image." -ForegroundColor Yellow }
    }
    $d2 = "$($cfg.DiskDrive)".TrimEnd('\')
    foreach ($n in 'TEMP', 'TMP') {
        $v = [Environment]::GetEnvironmentVariable($n, 'User')
        if (-not $Guided -and $d2 -and $v -like "$d2*") { Warn "user $n is $v. Move it to %LOCALAPPDATA%\Temp and sign out/in before stopping the RAMDisk." }
    }
    if ($script:readyBad) { throw "$($script:readyBad) check(s) failed. Do NOT stop the RAMDisk yet." }
    if ($Guided) { return }
    Write-Host "`nREADY. Settle any WARN/ASK lines above, then stop the RAMDisk." -ForegroundColor Green
}

# ---------------------------------------------------------------- verify only
function Invoke-Verify {
    Step "Verifying $ImagePath (read-only)"
    Info "attributes: $((Get-Item -LiteralPath $ImagePath -Force).Attributes)"
    $fs = [IO.File]::Open($ImagePath, 'Open', 'Read', 'Read')
    try {
        $img = Read-Image $fs; Show-Image $img
        $missing = [RdResize]::ScanPages($fs, $img.DiskBytes, $img.Bitmap, $false)
        Info ("UsedMap        : {0} non-zero pages NOT marked {1}" -f $missing, $(if ($missing) { '<-- PROBLEM: data would be lost on load' } else { '(OK)' }))
        Info ("Partition fits : {0}" -f (($img.PartStart + $img.PartSectors) * 512 -le $img.DiskBytes))
        Info ("NTFS fills part: {0}" -f ($img.NtfsSectors -le $img.PartSectors -and $img.NtfsSectors -ge $img.PartSectors - 8))
        if ($isConfigured) {
            $rp = Get-RegPages
            Info ("Registry pages : Parameters={0} Active={1} -> {2}" -f $rp.Param, $rp.Active, $(if ($rp.Param -eq $img.Pages -and $rp.Active -eq $img.Pages) { 'match' } else { 'MISMATCH, driver will reject image' }))
        }
        if ($missing) { throw "UsedMap is missing $missing non-zero pages." }
    } finally { $fs.Dispose() }
}

# ---------------------------------------------------------------- main
$DefaultKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\RAMDiskVE\Parameters'
$logDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$logFile = Join-Path $logDir ("{0:yyyyMMdd-HHmmss}-{1}-{2}.log" -f (Get-Date), $Mode, $PID)
try { Start-Transcript -LiteralPath $logFile | Out-Null; $transcript = $true } catch { $transcript = $false; Write-Warning "Could not start transcript: $($_.Exception.Message)" }

$exitCode = 0
try {
    $cfg = Get-ItemProperty -LiteralPath $ConfigKey -ErrorAction SilentlyContinue
    $cfgImage = Strip-NtPath $cfg.LoadImageFile
    $cfgSave = Strip-NtPath $cfg.SaveImageFile
    if (-not $ImagePath) { $ImagePath = $cfgImage }
    if (-not $ImagePath) { throw "No -ImagePath given and no LoadImageFile in $ConfigKey." }
    $ImagePath = Full-Path $ImagePath
    $isConfigured = [bool]($cfgImage -and (Full-Path $cfgImage) -eq $ImagePath)
    $work = "$ImagePath.resize-work.vhd"; $bak = "$ImagePath.pre-resize.bak"; $rejected = "$ImagePath.resized-rejected"
    $stateFile = "$ImagePath.resize-state.json"; $manifestFile = "$ImagePath.resize-manifest.tsv"
    $state = $null
    Info "mode=$Mode image=$ImagePath configured=$isConfigured configKey=$ConfigKey log=$logFile"
    switch ($Mode) {
        'Resize'    { Invoke-Resize }
        'Rollback'  { Invoke-Rollback }
        'PostCheck' { Invoke-PostCheck }
        'Verify'    { Invoke-Verify }
        'ReadyCheck' { Invoke-ReadyCheck }
    }
}
catch {
    Write-Host "FAILED: $($_.Exception.Message)" -ForegroundColor Red
    $exitCode = 1
}
finally {
    if ($transcript) { Stop-Transcript | Out-Null }
}
exit $exitCode
