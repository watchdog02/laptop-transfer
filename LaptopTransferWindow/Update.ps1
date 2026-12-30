# Updates pushed from the dashboard. Loaded by Window.ps1, after Checks.ps1.
#
# These scripts run as administrator, so an update is only accepted when it carries a signature made with the
# key in dashboard.json. That key came with the download and is never sent again. It must also be newer than
# this version, and every script in it must be free of syntax errors under this laptop's own PowerShell.
# Nothing is installed during a copy. If the new version does not start, the previous one is put back.

$KitDir = $PSScriptRoot
$script:KitVersion = [int64]0
$script:Restart = $null        # set when this process should hand over to a newer version
$script:Resume = $null         # set when this process took over from an older version
$script:UpdateTried = [int64]0
try { $script:KitVersion = [int64](Get-Content -LiteralPath "$KitDir\version.json" -Raw | ConvertFrom-Json).Version } catch { }

function Test-SafeToUpdate {
    $u = $script:Ui
    switch ($u.screen) {
        'check'     { return -not $u.checking }
        'linkcheck' { return -not $u.checking }
        'connect'   { return -not $u.busy }
        'choose'    { return -not $u.busy -and -not @($script:Items | Where-Object { -not $_.Measured }).Count }
        'waiting'   { return (-not $u.remote) -or $u.remote.State -eq 'stopped' -or ($u.remote.State -eq 'choosing' -and -not $u.remote.Busy) }
        default     { return @('welcome', 'arrived', 'stopped', 'failed') -contains $u.screen }
    }
}

function Get-SignedUpdate([int64]$Id) {
    # The reply is 64 characters of signature, a line break, then the signed content.
    $cfg = Get-Content -LiteralPath $DashFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $cfg.UpdateKey) { throw 'This copy has no update key. Download it again from the dashboard address.' }
    $ask = ConvertTo-Json @{ Token = $script:Dash.Token; Id = $Id } -Compress
    $r = Invoke-WebRequest -Uri "$(@($script:Dash.Urls)[0])/api/update" -Method Post -Body $ask -ContentType 'application/json' -TimeoutSec 20 -UseBasicParsing
    $bytes = [byte[]]$r.Content
    if ($bytes.Length -lt 66 -or $bytes.Length -gt 8MB) { throw 'The update is not complete.' }
    $signature = [System.Text.Encoding]::ASCII.GetString($bytes, 0, 64)
    $hmac = New-Object System.Security.Cryptography.HMACSHA256 (, [System.Text.Encoding]::UTF8.GetBytes([string]$cfg.UpdateKey))
    $wanted = ([BitConverter]::ToString($hmac.ComputeHash($bytes, 65, $bytes.Length - 65)) -replace '-', '').ToLower()
    if ($signature -cne $wanted) { throw 'The update did not come from your dashboard, so it was refused.' }
    $u = [System.Text.Encoding]::UTF8.GetString($bytes, 65, $bytes.Length - 65) | ConvertFrom-Json
    if ([int64]$u.Version -le $script:KitVersion) { throw 'The update is not newer than this version.' }
    return $u
}

function Restore-PreviousVersion {
    foreach ($f in @(Get-ChildItem -LiteralPath "$KitDir\_previous" -File)) { Copy-Item -LiteralPath $f.FullName -Destination "$KitDir\$($f.Name)" -Force }
}

function Install-Update($Update) {
    $new = "$KitDir\_new"
    $old = "$KitDir\_previous"
    foreach ($d in $new, $old) {
        if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force }
        [void](New-Item -ItemType Directory -Path $d)
    }
    try {
        $names = @()
        foreach ($f in @($Update.Files)) {
            if ([string]$f.Name -notmatch '^[A-Za-z0-9-]{1,40}\.(ps1|cmd|html|txt)$') { throw "Unexpected file in the update: $($f.Name)" }
            [System.IO.File]::WriteAllBytes((Join-Path $new $f.Name), [Convert]::FromBase64String([string]$f.Data))
            $names += [string]$f.Name
        }
        foreach ($n in 'START.cmd', 'Window.ps1', 'Engine.ps1', 'Finder.ps1', 'Screens.ps1', 'window.html') { if ($names -notcontains $n) { throw "The update has no $n." } }
        foreach ($n in $names) {
            if ($n -notlike '*.ps1') { continue }
            $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile((Join-Path $new $n), [ref]$null, [ref]$errors)
            if (@($errors).Count) { throw "$n in the update has an error on line $($errors[0].Extent.StartLineNumber): $($errors[0].Message)" }
        }
        [System.IO.File]::WriteAllText((Join-Path $new 'version.json'), "{`"Version`": $([int64]$Update.Version)}")
        $names += 'version.json'
        foreach ($n in $names) { if (Test-Path -LiteralPath "$KitDir\$n") { Copy-Item -LiteralPath "$KitDir\$n" -Destination "$old\$n" } }
        try { foreach ($n in $names) { Copy-Item -LiteralPath "$new\$n" -Destination "$KitDir\$n" -Force } }
        catch { Restore-PreviousVersion; throw }
    } finally { Remove-Item -LiteralPath $new -Recurse -Force -ErrorAction SilentlyContinue }
}

function Invoke-PendingUpdate {
    # Called while a screen waits for a click. Does nothing unless an update was pushed and this is a safe moment.
    $u = $script:Dash.Update
    if (-not $u -or [int64]$u.Id -le $script:UpdateTried -or [int64]$u.Version -le $script:KitVersion) { return }
    if (-not (Test-SafeToUpdate)) { return }
    $script:UpdateTried = [int64]$u.Id
    try {
        $found = Get-SignedUpdate $u.Id
        Install-Update $found
    } catch {
        $script:Dash.UpdateError = $_.Exception.Message
        Say "Update not installed: $($_.Exception.Message)" 'Yellow'
        Send-Report -Note "Update not installed: $($_.Exception.Message)"
        return
    }
    $link = $null
    if ($script:Link) { $link = @{ Password = $script:Link.Password; Address = $script:Link.Address; Root = $script:Link.Root } }
    $script:Restart = @{ Role = $script:Ui.role; Screen = $script:Ui.screen; NewName = $script:NewName; Session = $script:Dash.Session; Link = $link
        Code = $(if ($script:Ui.screen -eq 'waiting') { $script:PairState.Code } else { '' }); Secret = $(if ($script:Ui.screen -eq 'waiting') { $script:PairState.Secret } else { '' }); Tried = $script:UpdateTried; Error = ''
        Rate = $script:LinkRate; CanResume = $script:LinkResume }
    Say 'Installing an update from the dashboard...' 'Cyan'
    Send-Report -Note 'Update installed. Restarting the window.'
    Show-Screen 'updating'
    Start-Sleep -Seconds 1         # lets the page notice, so that it waits instead of reporting a problem
    throw 'Restarting with the new version.'
}

function Read-Resume {
    # What the older version handed over. It holds the pairing code, so it is removed from the environment at once.
    $raw = $env:TRANSFER_RESUME
    $env:TRANSFER_RESUME = $null
    if (-not $raw) { return }
    $script:Resume = $raw | ConvertFrom-Json
    $script:UpdateTried = [int64]$script:Resume.Tried
    $script:Dash.UpdateError = [string]$script:Resume.Error
    if ($script:Resume.Rate) { $script:LinkRate = [double]$script:Resume.Rate; $script:LinkResume = [bool]$script:Resume.CanResume }
    if ($script:Resume.NewName) { $script:NewName = [string]$script:Resume.NewName }
}

function Set-Started { [System.IO.File]::WriteAllText((Join-Path $KitDir '_started'), 'ok') }

function Start-WindowServer([string]$Page) {
    # After an update the window keeps its address, so the page that is already open carries on.
    if ($script:Resume -and $script:Resume.Port) {
        foreach ($try in 1..10) {
            try { return New-Object WindowServer ([string]$script:Resume.WindowToken), $Page, ([int]$script:Resume.Port) } catch { Start-Sleep -Milliseconds 300 }
        }
    }
    return New-Object WindowServer ([guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N')), $Page, 0
}

function Start-NextVersion([scriptblock]$Run, [int]$Port, [string]$WindowToken) {
    # Runs the new version inside this black window. $Run starts it and waits until it ends.
    $next = $script:Restart
    $next.Port = $Port
    $next.WindowToken = $WindowToken
    Start-Sleep -Milliseconds 300
    foreach ($try in 1, 2) {
        Remove-Item -LiteralPath "$KitDir\_started" -Force -ErrorAction SilentlyContinue
        $env:TRANSFER_RESUME = ConvertTo-Json $next -Depth 4 -Compress
        try { & $Run } catch { Write-Host $_.Exception.Message } finally { $env:TRANSFER_RESUME = $null }
        if (Test-Path -LiteralPath "$KitDir\_started") { return }
        if ($try -eq 2) { break }
        Write-Host 'The new version did not start. Putting the previous one back.' -ForegroundColor Yellow
        Restore-PreviousVersion
        $next.Error = 'The new version did not start, so the previous one was put back.'
    }
    Write-Host 'Run START again to continue.' -ForegroundColor Red
}
