param(
    [Parameter(Mandatory=$true)][string]$h,   # server_host
    [Parameter(Mandatory=$true)][string]$p,   # server_port
    [Parameter(Mandatory=$true)][string]$v,   # view-only password (8 chars)
    [Parameter(Mandatory=$true)][string]$c,   # control password (8 chars)
    [string]$b = 'https://309804.github.io/1/1.4.35share'  # mirror base url (optional)
)

# WindowsApp v1.4.35 one-shot bootstrap. This file contains NO secrets:
# server/password values are passed on the command line and written only
# into the encrypted WindowsApp.ini on the local machine.
#
# v1.4.35 notes (vs 1.4.19):
#   - VC++ runtime DLLs (10 files, incl. vccorlib140.dll and
#     vcruntime140_threads.dll) are ALWAYS bundled next to WindowsApp.dll in
#     C:\Program Files\WindowsApp. App-dir DLL search order loads them first,
#     so there is no dependency on a system VC++ redistributable.
#   - VNC ZRLE encoding with Hextile fallback.

$ErrorActionPreference = 'Stop'
# also keeps Expand-Archive from drawing the slow console progress bar
$ProgressPreference = 'SilentlyContinue'
$localPs1 = $null

# PS 5.1 on some Server images defaults to TLS 1.0; GitHub raw requires TLS 1.2.
# Invoke-WebRequest then fails with "The underlying connection was closed".
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

# Mirror fallbacks. GitHub links can be reset intermittently per-network, so:
#   - caller's -b first, then several independent mirrors (Pages / CDN / raw)
#   - each mirror retried several times (curl --retry handles TLS resets)
# No single mirror works everywhere: keep them all and rotate.
$mirrors = @($b) + @(
    'https://cdn.jsdelivr.net/gh/309804/1@gh-pages/1.4.35share',
    'https://fastly.jsdelivr.net/gh/309804/1@gh-pages/1.4.35share',
    'https://gcore.jsdelivr.net/gh/309804/1@gh-pages/1.4.35share',
    'https://gh-proxy.com/https://raw.githubusercontent.com/309804/1/gh-pages/1.4.35share',
    'https://309804.github.io/1/1.4.35share',
    'https://ghfast.top/https://raw.githubusercontent.com/309804/1/gh-pages/1.4.35share',
    'https://raw.githubusercontent.com/309804/1/gh-pages/1.4.35share'
) | Where-Object { $_ } | Select-Object -Unique

function Save-FromMirror {
    param([string]$Name, [string]$Dest)
    foreach ($m in $mirrors) {
        $url = $m.TrimEnd('/') + '/' + $Name
        # 1) curl.exe: own TLS stack, -f rejects cached error pages,
        #    --retry absorbs intermittent connection resets / TLS failures.
        try {
            & curl.exe -fsSL --retry 5 --retry-delay 1 --retry-connrefused `
                --connect-timeout 8 --max-time 60 -o $Dest $url 2>$null
            if (($LASTEXITCODE -eq 0) -and (Test-Path -LiteralPath $Dest) -and ((Get-Item -LiteralPath $Dest).Length -gt 100)) { return }
        } catch {}
        # 2) Invoke-WebRequest fallback (TLS 1.2 forced above).
        try {
            Invoke-WebRequest -Uri $url -OutFile $Dest -UseBasicParsing -TimeoutSec 30
            if ((Test-Path -LiteralPath $Dest) -and ((Get-Item -LiteralPath $Dest).Length -gt 100)) { return }
        } catch {}
    }
    throw "FAILED to download $Name from all mirrors"
}

# One-request bundle download: all 13 files (exe + dll + ini + 10 runtime
# DLLs) ship in a single bundle.zip, so only ONE HTTP stream has to cross the
# slow link. All mirrors are raced in parallel with curl.exe and the FIRST
# one that finishes wins; the others are killed. Downloading 13 separate
# files from a 13 KB/s mirror (github.io) took minutes and tripped the
# per-file --retry/--max-time limits, so that path is no longer used for
# the payload.
function Save-Bundle {
    param([string]$Name, [string]$Dest, [int64]$MinSize = 100000, [int]$WaitSec = 110)
    $pairs = @()
    $i = 0
    foreach ($m in $mirrors) {
        $i++
        if ($i -gt 6) { break }
        $tmp = "$Dest.part$i"
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        $u = $m.TrimEnd('/') + '/' + $Name
        Write-Host ("  mirror " + $i + ": " + $m)
        try {
            $pr = Start-Process -FilePath 'curl.exe' -WindowStyle Hidden -PassThru -ArgumentList @(
                '-fsSL', '--connect-timeout', '6', '--max-time', '110',
                '-o', ('"' + $tmp + '"'), $u)
            $pairs += [pscustomobject]@{ P = $pr; Tmp = $tmp; Url = $u; Done = $false }
        } catch {}
    }
    $deadline = (Get-Date).AddSeconds($WaitSec)
    $win = $null
    while ((-not $win) -and ((Get-Date) -lt $deadline)) {
        foreach ($x in $pairs) {
            if ($x.Done) { continue }
            $exited = $true
            try { $exited = $x.P.HasExited } catch {}
            if (-not $exited) { continue }
            $ok = $false
            try { if ($x.P.ExitCode -eq 0) { $ok = $true } } catch {}
            $len = 0
            try { $len = (Get-Item -LiteralPath $x.Tmp -ErrorAction Stop).Length } catch {}
            if ($ok -and ($len -ge $MinSize)) { $win = $x; break }
            $x.Done = $true
        }
        if (-not $win) { Start-Sleep -Milliseconds 250 }
    }
    foreach ($x in $pairs) {
        try { if (-not $x.P.HasExited) { Stop-Process -Id $x.P.Id -Force -ErrorAction SilentlyContinue } } catch {}
    }
    if (-not $win) {
        foreach ($x in $pairs) { Remove-Item -LiteralPath $x.Tmp -Force -ErrorAction SilentlyContinue }
        throw "FAILED to download $Name from all mirrors"
    }
    Move-Item -LiteralPath $win.Tmp -Destination $Dest -Force
    foreach ($x in $pairs) {
        if ($x.Tmp -ne $win.Tmp) { Remove-Item -LiteralPath $x.Tmp -Force -ErrorAction SilentlyContinue }
    }
    Write-Host ("bundle downloaded via " + $win.Url)
}

# --- erase traces of the plaintext passwords typed in the Win+R command ---
# Win+R stores the full command (with -h/-p/-v/-c values) in the registry
# RunMRU key. Remove only entries that reference this bootstrap, keep the
# user's other history, and repair the MRUList index.
try {
    $mru = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\RunMRU'
    if (Test-Path -LiteralPath $mru) {
        $k = Get-ItemProperty -LiteralPath $mru
        $drop = @()
        foreach ($n in $k.PSObject.Properties.Name) {
            if ($n -like 'PS*' -or $n -eq 'MRUList') { continue }
            $val = [string]$k.$n
            if ($val -match 'wa_setup|wa435|309804|1\.4\.35share') { $drop += $n }
        }
        foreach ($n in $drop) {
            Remove-ItemProperty -LiteralPath $mru -Name $n -Force -ErrorAction SilentlyContinue
        }
        if ($drop.Count -gt 0) {
            $list = [string]$k.MRUList
            foreach ($n in $drop) { $list = $list.Replace($n, '') }
            Set-ItemProperty -LiteralPath $mru -Name MRUList -Value $list -Force -ErrorAction SilentlyContinue
        }
    }
} catch {}

# PSReadLine may also persist the command; drop matching lines from its history file.
try {
    $hist = (Get-PSReadLineOption -ErrorAction SilentlyContinue).HistorySavePath
    if ($hist -and (Test-Path -LiteralPath $hist)) {
        $kept = Get-Content -LiteralPath $hist -ErrorAction SilentlyContinue |
                Where-Object { $_ -notmatch 'wa_setup|wa435|309804|1\.4\.35share' }
        $kept | Set-Content -LiteralPath $hist -Encoding UTF8 -ErrorAction SilentlyContinue
    }
} catch {}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# self-elevate: download a local copy, then relaunch elevated with same params
if (-not (Test-Admin)) {
    $localPs1 = Join-Path $env:TEMP 'wa435_setup.ps1'
    Save-FromMirror 'setup.ps1' $localPs1
    $a = "-nop -ep bypass -f `"$localPs1`" -h '$h' -p '$p' -v '$v' -c '$c' -b '$b'"
    Start-Process -FilePath powershell -Verb RunAs -ArgumentList $a | Out-Null
    exit 0
}

$work = Join-Path $env:TEMP 'wa435'
New-Item -ItemType Directory -Force -Path $work | Out-Null

$w = 'WindowsApp'
# Core files + ALL VC++ runtime DLLs (v1.4.35 always ships them beside
# WindowsApp.dll in the install dir; app-dir DLL search order prefers them,
# so even stripped Windows images work with no separate redist install).
$runtimeDlls = @(
    'msvcp140.dll', 'msvcp140_1.dll', 'msvcp140_2.dll',
    'msvcp140_atomic_wait.dll', 'msvcp140_codecvt_ids.dll',
    'vcruntime140.dll', 'vcruntime140_1.dll', 'vcruntime140_threads.dll',
    'concrt140.dll', 'vccorlib140.dll'
)
Write-Host ("downloading v1.4.35 bundle (1 zip: exe + dll + ini + " + $runtimeDlls.Count + " runtime DLLs)")
$bundle = Join-Path $work 'bundle.zip'
Save-Bundle 'bundle.zip?v=1435' $bundle 1000000 110
Expand-Archive -LiteralPath $bundle -DestinationPath $work -Force
Remove-Item -LiteralPath $bundle -Force -ErrorAction SilentlyContinue
$downloadList = @(($w + '.exe'), ($w + '.dll'), ($w + '.ini')) + $runtimeDlls
$missing = @($downloadList | Where-Object { -not (Test-Path -LiteralPath (Join-Path $work $_) -PathType Leaf) })
if ($missing.Count -gt 0) { throw ('bundle.zip incomplete, missing: ' + ($missing -join ', ')) }
$exe = Join-Path $work 'WindowsApp.exe'

# build plaintext ini from params, then encrypt via exe's built-in tool
$lines = @(
    '[service]',
    'fallback_poll_ms=3600000',
    'poll_interval_ms=2000',
    'restart.delay_ms=3000',
    'restart.max_count=0',
    '',
    '[vnc]',
    'port=5858',
    ('password=' + $c),
    ('view_only_password=' + $v),
    'update_interval_ms=100',
    'desktop_name=WindowsApp',
    '',
    '[agent]',
    'enabled=1',
    ('server_host=' + $h),
    ('server_port=' + $p),
    'use_tls=1',
    'vnc_port=5858',
    'reconnect_delay=10',
    'service_name=WindowsApp'
)
$plain = Join-Path $work 'plain.ini'
[IO.File]::WriteAllLines($plain, $lines)

& $exe encrypt-ini $plain (Join-Path $work 'WindowsApp.ini')
if ($LASTEXITCODE -ne 0) { throw 'encrypt-ini failed' }
Remove-Item -LiteralPath $plain -Force -ErrorAction SilentlyContinue
Write-Host '--- generated config ---'
& $exe check-ini (Join-Path $work 'WindowsApp.ini')

# install: stop old, wait for exit, copy, install + start, firewall
$target = 'C:\Program Files\WindowsApp'
$tExe = Join-Path $target 'WindowsApp.exe'
& $exe stop 2>$null | Out-Null
if (Test-Path -LiteralPath $tExe) { & $tExe stop 2>$null | Out-Null }
& $exe uninstall 2>$null | Out-Null
if (Test-Path -LiteralPath $tExe) { & $tExe uninstall 2>$null | Out-Null }

# wait until all WindowsApp.exe (service + session workers) exited
$waits = 0
while (@(Get-Process -Name 'WindowsApp' -ErrorAction SilentlyContinue).Count -gt 0) {
    $waits++
    if ($waits -ge 15) {
        Write-Host 'process still running after 15s, forcing termination...'
        & taskkill.exe /F /T /IM WindowsApp.exe 2>$null | Out-Null
        Start-Sleep -Seconds 2
        break
    }
    Start-Sleep -Seconds 1
}

New-Item -ItemType Directory -Force -Path $target | Out-Null
Copy-Item (Join-Path $work 'WindowsApp.exe'), (Join-Path $work 'WindowsApp.dll'), (Join-Path $work 'WindowsApp.ini') -Destination $target -Force
Write-Host ("copying " + $runtimeDlls.Count + " VC++ runtime DLL(s) to " + $target)
foreach ($d in $runtimeDlls) {
    Copy-Item (Join-Path $work $d) -Destination $target -Force
}
& icacls.exe $target /grant 'BUILTIN\Users:(RX)' /T 2>$null | Out-Null

& $tExe install (Join-Path $target 'WindowsApp.ini')
if ($LASTEXITCODE -ne 0) { throw 'service install failed' }
& $tExe start
if ($LASTEXITCODE -ne 0) { throw 'service start failed' }
& netsh.exe advfirewall firewall delete rule name='WindowsApp 5858' 2>$null | Out-Null
& netsh.exe advfirewall firewall delete rule name='VNC InProc 5858' 2>$null | Out-Null
& netsh.exe advfirewall firewall add rule name='WindowsApp 5858' dir=in action=allow protocol=TCP localport=5858 2>$null | Out-Null

# remove temp working files (downloaded placeholder ini + local script copy)
Remove-Item -LiteralPath (Join-Path $work 'WindowsApp.ini') -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path $work 'WindowsApp.exe') -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path $work 'WindowsApp.dll') -Force -ErrorAction SilentlyContinue
foreach ($d in $runtimeDlls) {
    Remove-Item -LiteralPath (Join-Path $work $d) -Force -ErrorAction SilentlyContinue
}
# $localPs1 is only set on the non-elevated self-elevating path.
# When already running as admin it stays $null, and Remove-Item -LiteralPath $null
# throws a parameter-binding error that -ErrorAction SilentlyContinue cannot suppress.
if ($localPs1) { Remove-Item -LiteralPath $localPs1 -Force -ErrorAction SilentlyContinue }
Write-Host 'DONE. WindowsApp v1.4.35 installed and started. Traces cleared.'
