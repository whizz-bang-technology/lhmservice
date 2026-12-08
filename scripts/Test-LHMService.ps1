<#
.SYNOPSIS
    Read-only check: is the sensor endpoint LHMService or the old LibreHardwareMonitor app,
    and which hardware driver (PawnIO or legacy WinRing0) is installed and loaded?

.DESCRIPTION
    Both LHMService and the old LibreHardwareMonitor desktop app can show up as
    "LibreHardwareMonitor" and serve sensors on port 8085, so the name alone doesn't tell
    them apart. This script looks at what is actually installed and running:

      1. The "LibreHardwareMonitor" service: which exe it runs (LHMService.exe = LHMService).
      2. Processes: LHMService.exe and the old LibreHardwareMonitor.exe (GUI).
      3. Old-app autostart: scheduled tasks and Run keys that start LibreHardwareMonitor.exe.
      4. Port 8085: answers /health (LHMService only) and /api/hardware.
      5. Drivers: PawnIO (wanted) and WinRing0 in any of its names (legacy; blocked by
         Memory Integrity / the vulnerable driver blocklist).

    Changes nothing. Run as administrator for complete driver and service details.

.PARAMETER Port
    Port the sensor endpoint listens on (default 8085).

.PARAMETER AsJson
    Print the result as one JSON object (e.g. for Zabbix or an RMM) instead of a report.

.EXAMPLE
    .\Test-LHMService.ps1
.EXAMPLE
    .\Test-LHMService.ps1 -AsJson
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 65535)] [int] $Port = 8085,
    [switch] $AsJson
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$ServiceName = 'LibreHardwareMonitor'          # name Install-LHMService.ps1 registers
$OldAppExe   = 'LibreHardwareMonitor.exe'      # old desktop app
$WinRing0Re  = 'WinRing0|^R0|LibreHardwareMonitor|LHMService'   # driver names/paths WinRing0 has used

function Get-ExePath([string] $cmd) {
    if (-not $cmd) { return $null }
    if ($cmd -match '^\s*"([^"]+)"') { return $Matches[1] }
    if ($cmd -match '^\s*(\S+\.(exe|sys))') { return $Matches[1] }
    return $cmd.Trim()
}

function Get-FileFacts([string] $path) {
    if (-not $path) { return $null }
    $p = [Environment]::ExpandEnvironmentVariables(($path -replace '^\\\?\?\\', '' -replace '^\\SystemRoot', $env:SystemRoot))
    if ($p -match '^(system32|System32)\\') { $p = Join-Path $env:SystemRoot $p }
    $f = [ordered]@{ Path = $p; Exists = (Test-Path -LiteralPath $p) }
    if ($f.Exists) {
        $i = Get-Item -LiteralPath $p
        $f.Version = $i.VersionInfo.FileVersion
        $f.Product = $i.VersionInfo.ProductName
        try {
            $s = Get-AuthenticodeSignature -LiteralPath $p
            $f.Signature = "$($s.Status)"
            $f.Signer    = if ($s.SignerCertificate) { $s.SignerCertificate.GetNameInfo('SimpleName', $false) } else { $null }
        } catch { $f.Signature = 'Unknown' }
    }
    [pscustomobject]$f
}

$r = [ordered]@{
    Computer  = $env:COMPUTERNAME
    CheckedAt = (Get-Date).ToString('s')
    IsAdmin   = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ── 1. The "LibreHardwareMonitor" service, and any other service running either exe ──
$svcs = @(Get-CimInstance Win32_Service | Where-Object {
    $_.Name -eq $ServiceName -or $_.PathName -match 'LHMService\.exe|LibreHardwareMonitor\.exe'
})
$r.Services = @(foreach ($s in $svcs) {
    $exe  = Get-ExePath $s.PathName
    $kind = if ($exe -match 'LHMService\.exe$') { 'LHMService' }
            elseif ($exe -match 'LibreHardwareMonitor\.exe$') { 'Old LibreHardwareMonitor app (as a service)' }
            else { 'Unknown' }
    [pscustomobject]@{
        Name = $s.Name; DisplayName = $s.DisplayName; Kind = $kind
        State = $s.State; StartMode = $s.StartMode; ProcessId = $s.ProcessId
        File = Get-FileFacts $exe
    }
})

# ── 2. Processes ──
$r.Processes = @(Get-CimInstance Win32_Process -Filter "Name='LHMService.exe' OR Name='$OldAppExe'" | ForEach-Object {
    $owner = try { $o = Invoke-CimMethod -InputObject $_ -MethodName GetOwner; if ($o.User) { "$($o.Domain)\$($o.User)" } } catch { $null }
    [pscustomobject]@{
        Name = $_.Name; ProcessId = $_.ProcessId; SessionId = $_.SessionId; User = $owner
        Kind = if ($_.Name -eq 'LHMService.exe') { 'LHMService' } else { 'Old LibreHardwareMonitor app' }
        Path = $_.ExecutablePath
    }
})

# ── 3. Autostart entries for the old app (its "Run on Windows startup" makes a scheduled task) ──
$auto = @()
try {
    $auto += Get-ScheduledTask -ErrorAction Stop | Where-Object {
        $_.TaskName -match 'LibreHardwareMonitor' -or ($_.Actions | Where-Object { $_.Execute -match [regex]::Escape($OldAppExe) })
    } | ForEach-Object {
        [pscustomobject]@{ Type = 'Scheduled task'; Name = "$($_.TaskPath)$($_.TaskName)"; State = "$($_.State)"
                           Command = (($_.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)".Trim() }) -join '; ') }
    }
} catch { }
foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
               'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run',
               'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run') {
    $p = Get-ItemProperty -Path $k -ErrorAction SilentlyContinue
    if ($p) {
        foreach ($prop in $p.PSObject.Properties | Where-Object { $_.Value -is [string] -and $_.Value -match [regex]::Escape($OldAppExe) }) {
            $auto += [pscustomobject]@{ Type = 'Run key'; Name = "$k\$($prop.Name)"; State = ''; Command = $prop.Value }
        }
    }
}
$r.OldAppAutostart = $auto

# ── 4. Port: /health only exists in LHMService ──
$ep = [ordered]@{ Port = $Port; Listening = $false; Health = $null; HardwareItems = $null; ServedBy = 'Nothing' }
try { $ep.Listening = [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop) } catch { }
try {
    $h = Invoke-RestMethod "http://127.0.0.1:$Port/health" -TimeoutSec 5
    $ep.Health = ($h | ConvertTo-Json -Compress -Depth 3)
    $ep.ServedBy = 'LHMService'
} catch {
    $ep.Health = "no /health ($($_.Exception.Message))"
}
try {
    $hw = Invoke-RestMethod "http://127.0.0.1:$Port/api/hardware" -TimeoutSec 10
    $ep.HardwareItems = @($hw).Count
    if ($ep.ServedBy -eq 'Nothing') {
        $ep.ServedBy = if ($r.Processes | Where-Object Kind -like 'Old*') { 'Old LibreHardwareMonitor app (probably)' } else { 'Unknown' }
    }
} catch {
    if (-not $ep.Listening) { $ep.ServedBy = 'Nothing' }
}
$r.Endpoint = [pscustomobject]$ep

# ── 5. Drivers ──
$pawnUninst = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                               'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
              Where-Object { $_.PSObject.Properties['DisplayName'] -and $_.DisplayName -eq 'PawnIO' } | Select-Object -First 1
$pawnDrv = Get-CimInstance Win32_SystemDriver -Filter "Name='PawnIO'" -ErrorAction SilentlyContinue
$r.PawnIO = [pscustomobject]@{
    Installed        = [bool]$pawnUninst
    InstalledVersion = if ($pawnUninst) { $pawnUninst.DisplayVersion } else { $null }
    DriverState      = if ($pawnDrv) { $pawnDrv.State } else { 'Not registered' }
    StartMode        = if ($pawnDrv) { $pawnDrv.StartMode } else { $null }
    File             = if ($pawnDrv) { Get-FileFacts $pawnDrv.PathName } else { $null }
}
$r.WinRing0 = @(Get-CimInstance Win32_SystemDriver | Where-Object {
    $_.Name -ne 'PawnIO' -and ($_.Name -match $WinRing0Re -or $_.PathName -match 'WinRing0|LibreHardwareMonitor|LHMService')
} | ForEach-Object {
    [pscustomobject]@{ Name = $_.Name; State = $_.State; StartMode = $_.StartMode; File = Get-FileFacts $_.PathName }
})

# Memory Integrity (HVCI) blocks WinRing0, so note whether it's on
try {
    $dg = Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard -ClassName Win32_DeviceGuard -ErrorAction Stop
    $r.MemoryIntegrityRunning = @($dg.SecurityServicesRunning) -contains 2
} catch { $r.MemoryIntegrityRunning = $null }

# ── Verdict ──
$lhmSvc   = $r.Services  | Where-Object Kind -eq 'LHMService'
# ── 6. Security: folders installers run from must not be writable by ordinary users ──
# A user who can write there can swap an installer, or plant a DLL beside it, that later runs as SYSTEM.
$trusted = 'S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'   # SYSTEM, Administrators, TrustedInstaller
$writeBits = 0x2 -bor 0x4 -bor 0x10 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000 -bor 0x40000000  # write/append/EA/attr/delete/DACL/owner/GENERIC_ALL/GENERIC_WRITE
function Get-WritableBy([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $acl = Get-Acl -LiteralPath $Path
    $who = @(foreach ($a in $acl.Access) {
        if ("$($a.AccessControlType)" -ne 'Allow') { continue }
        $sid = try { $a.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { "$($a.IdentityReference)" }
        if ($trusted -contains $sid -or $sid -eq 'S-1-3-0') { continue }   # CREATOR OWNER only matters via the owner check below
        if ([int64]$a.FileSystemRights -band $writeBits) { "$($a.IdentityReference)" }
    })
    $ownerSid = try { (New-Object Security.Principal.NTAccount $acl.Owner).Translate([Security.Principal.SecurityIdentifier]).Value } catch { $acl.Owner }
    if ($trusted -notcontains $ownerSid) { $who += "owner $($acl.Owner)" }
    ,@($who | Select-Object -Unique)
}
$folders = [ordered]@{
    'WhizzBang'          = Join-Path $env:ProgramData 'WhizzBang'
    'WhizzBang\endpoint' = Join-Path $env:ProgramData 'WhizzBang\endpoint'
    'WhizzBang\BGInfo'   = Join-Path $env:ProgramData 'WhizzBang\BGInfo'
    'LHMService work'    = Join-Path $env:ProgramData 'LHMService'
    'LHMService program' = Join-Path $env:ProgramFiles 'LHMService'
}
$r.Folders = @(foreach ($k in $folders.Keys) {
    $w = Get-WritableBy $folders[$k]
    [pscustomobject]@{ Folder = $k; Path = $folders[$k]; Exists = ($null -ne $w); WritableBy = if ($w) { $w -join ', ' } else { '' } }
})
$r.WritableFolders = @($r.Folders | Where-Object { $_.WritableBy })

# Port: HTTP.sys listens on every address, so what keeps LHMService local is the URL reservation
# (localhost/127.0.0.1 only) plus no inbound firewall rule for the port.
$urlacl = (& netsh http show urlacl) -join "`n"
$r.UrlReservations = @([regex]::Matches($urlacl, "Reserved URL\s*:\s*(\S*:$Port/\S*)") | ForEach-Object { $_.Groups[1].Value })
$r.NonLocalReservations = @($r.UrlReservations | Where-Object { $_ -notmatch "^https?://(localhost|127\.0\.0\.1|\[::1\]):$Port/" })
$r.FirewallAllowsPort = @(try {
    Get-NetFirewallPortFilter -Protocol TCP -ErrorAction Stop | Where-Object { @($_.LocalPort) -contains "$Port" } |
        Get-NetFirewallRule | Where-Object { "$($_.Enabled)" -eq 'True' -and "$($_.Direction)" -eq 'Inbound' -and "$($_.Action)" -eq 'Allow' } |
        ForEach-Object { $_.DisplayName }
} catch { })

$oldSvc   = $r.Services  | Where-Object Kind -like 'Old*'
$oldProc  = $r.Processes | Where-Object Kind -like 'Old*'
$wrLoaded = $r.WinRing0  | Where-Object State -eq 'Running'
$v = @()
$v += if ($lhmSvc) { "LHMService: installed, $($lhmSvc.State) ($($lhmSvc.File.Path), v$($lhmSvc.File.Version))" } else { 'LHMService: NOT installed' }
$oldBits = New-Object System.Collections.Generic.List[string]
if ($oldSvc)  { $oldBits.Add("service $(@($oldSvc.Name) -join ',')") }
if ($oldProc) { $oldBits.Add("running as PID $(@($oldProc.ProcessId) -join ',')") }
foreach ($a in @($r.OldAppAutostart)) { if ($a) { $oldBits.Add("$($a.Type) $($a.Name) -> $($a.Command)") } }
$v += if ($oldBits.Count) { "Old LibreHardwareMonitor app: PRESENT ($($oldBits -join '; '))" }
      else { 'Old LibreHardwareMonitor app: not running, no service or autostart' }
$v += "Port ${Port}: $($r.Endpoint.ServedBy)" + $(if ($r.Endpoint.HardwareItems) { ", $($r.Endpoint.HardwareItems) hardware items" } else { '' })
$v += if ($r.PawnIO.Installed) { "PawnIO: v$($r.PawnIO.InstalledVersion), driver $($r.PawnIO.DriverState)" } else { "PawnIO: NOT installed (driver $($r.PawnIO.DriverState))" }
$v += if ($r.WinRing0.Count -eq 0) { 'WinRing0: none registered' }
      elseif ($wrLoaded) { "WinRing0: LOADED ($(@($wrLoaded.Name) -join ', ')) - unloads after removal + reboot" }
      else { "WinRing0: registered but not loaded ($(@($r.WinRing0.Name) -join ', ')) - can be deleted" }
$v += if ($r.WritableFolders.Count) { 'Folders: USER-WRITABLE: ' + (($r.WritableFolders | ForEach-Object { "$($_.Folder) ($($_.WritableBy))" }) -join '; ') }
      else { 'Folders: installer folders admin-only, WhizzBang/BGInfo read-only for users' }
$v += if ($r.NonLocalReservations.Count -or $r.FirewallAllowsPort.Count) {
          "Port ${Port}: EXPOSED (" + ((@($r.NonLocalReservations) + @($r.FirewallAllowsPort | ForEach-Object { "firewall rule '$_'" })) -join '; ') + ')'
      } else { "Port ${Port}: local only (reserved for localhost/127.0.0.1, no inbound allow rule)" }
$secOk = (-not $r.WritableFolders.Count) -and (-not $r.NonLocalReservations.Count) -and (-not $r.FirewallAllowsPort.Count)
$r.SecurityStatus = if ($secOk) { 'OK' } else { 'ATTENTION' }
$ok = $lhmSvc -and $lhmSvc.State -eq 'Running' -and $oldBits.Count -eq 0 -and $r.Endpoint.ServedBy -eq 'LHMService' -and
      $r.PawnIO.DriverState -eq 'Running' -and -not $wrLoaded -and $secOk
$r.Status  = if ($ok) { 'OK' } else { 'ATTENTION' }
$r.Verdict = $v

if ($AsJson) { [pscustomobject]$r | ConvertTo-Json -Depth 5; return }

Write-Host "== $($r.Computer)  $($r.CheckedAt)  [$($r.Status)]" -ForegroundColor $(if ($ok) { 'Green' } else { 'Yellow' })
if (-not $r.IsAdmin) { Write-Warning 'Not running as administrator: driver and service details may be incomplete.' }
$v | ForEach-Object { Write-Host "  $_" }
if ($r.MemoryIntegrityRunning -ne $null) { Write-Host "  Memory Integrity: $(if ($r.MemoryIntegrityRunning) { 'on' } else { 'off' })" }
Write-Host ''
Write-Host '-- Services';   if ($r.Services)        { $r.Services        | Format-Table Name, Kind, State, StartMode, ProcessId, @{n='Exe';e={$_.File.Path}}, @{n='Version';e={$_.File.Version}} -AutoSize | Out-String -Width 220 | Write-Host } else { Write-Host '   none' }
Write-Host '-- Processes';  if ($r.Processes)       { $r.Processes       | Format-Table Name, ProcessId, SessionId, User, Path -AutoSize | Out-String -Width 220 | Write-Host } else { Write-Host '   none' }
Write-Host '-- Old app autostart'; if ($r.OldAppAutostart) { $r.OldAppAutostart | Format-Table Type, Name, State, Command -AutoSize | Out-String -Width 220 | Write-Host } else { Write-Host '   none' }
Write-Host '-- Drivers'
@(
    [pscustomobject]@{ Name = 'PawnIO'; State = $r.PawnIO.DriverState; StartMode = $r.PawnIO.StartMode; File = $r.PawnIO.File.Path; Signer = $r.PawnIO.File.Signer }
    $r.WinRing0 | ForEach-Object { [pscustomobject]@{ Name = $_.Name; State = $_.State; StartMode = $_.StartMode; File = $_.File.Path; Signer = $_.File.Signer } }
) | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
Write-Host "-- Port $Port /health: $($r.Endpoint.Health)"
Write-Host "-- Port $Port reservations: $(if ($r.UrlReservations) { $r.UrlReservations -join ', ' } else { 'none' }); inbound allow rules: $(if ($r.FirewallAllowsPort) { $r.FirewallAllowsPort -join ', ' } else { 'none' })"
Write-Host '-- Folders (who besides SYSTEM/Administrators can write)'
$r.Folders | Format-Table Folder, Exists, @{n='WritableBy';e={ if ($_.WritableBy) { $_.WritableBy } elseif ($_.Exists) { '-' } else { '' } }}, Path -AutoSize | Out-String -Width 220 | Write-Host
