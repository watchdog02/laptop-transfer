# Laptop transfer with a window. Run START.cmd on BOTH laptops: the new one first, then the old one.
param([string]$UserProfilePath = $env:USERPROFILE)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$DashFile = "$PSScriptRoot\dashboard.json"      # optional, written by the dashboard
. "$PSScriptRoot\Engine.ps1"
. "$PSScriptRoot\Finder.ps1"
. "$PSScriptRoot\Screens.ps1"
. "$PSScriptRoot\Checks.ps1"
. "$PSScriptRoot\Update.ps1"

$principal = New-Object System.Security.Principal.WindowsPrincipal([System.Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Asking Windows for administrator permission...'
    try {
        Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -UserProfilePath `"$env:USERPROFILE`""
        exit 0
    } catch { Write-Host 'Administrator permission is needed. Run START again and choose Yes.' -ForegroundColor Red; exit 1 }
}

$role = ''
Read-Resume
$updated = [bool]$script:Resume
$started = $false
try {
    if ($UserProfilePath.TrimEnd('\') -ne $env:USERPROFILE.TrimEnd('\')) {
        throw "Administrator permission came from a different account ($env:USERNAME). Sign in to Windows with the account whose files you are moving, make it an administrator, and run START again."
    }
    # Optional: {"OldName": "...", "NewName": "..."} in laptops.json skips the question.
    if (Test-Path -LiteralPath "$PSScriptRoot\laptops.json") {
        $names = Get-Content -LiteralPath "$PSScriptRoot\laptops.json" -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $updated) { $script:NewName = [string]$names.NewName }
        if ($names.OldName -and $env:COMPUTERNAME -eq $names.OldName) { $role = 'old' }
        if ($names.NewName -and $env:COMPUTERNAME -eq $names.NewName) { $role = 'new' }
    }
    if ($updated -and $script:Resume.Role) { $role = [string]$script:Resume.Role }
    Add-Type -TypeDefinition $ServerCode
    try { [WindowServer]::DisableQuickEdit() } catch { }
    try { Set-KeepAwake $true } catch { Write-Host 'Turn off sleep on this laptop while it transfers.' -ForegroundColor Yellow }
    $script:Server = Start-WindowServer (Get-Content -LiteralPath "$PSScriptRoot\window.html" -Raw -Encoding UTF8)
    $script:WindowUrl = "http://127.0.0.1:$($script:Server.Port)/$($script:Server.Token)/"
    Publish-Ui
    $samePage = $updated -and $script:Server.Port -eq $script:Resume.Port
    Set-Started
    $started = $true
    Write-Host '=== Laptop transfer ===' -ForegroundColor Cyan
    Write-Host 'Keep this black window open: the transfer runs here. Use the other window to control it.'
    Write-Host 'If the other window is closed or did not open, press O here.'
    Write-Host ''
    if (-not $samePage) { Open-Window }
    Invoke-Window $role
    if (-not $script:Restart) {
        Show-Screen 'closed'
        Start-Sleep -Seconds 2
    }
} catch {
    Write-Host "STOPPED: $($_.Exception.Message)" -ForegroundColor Red
    if ($updated -and -not $started) { exit 1 }        # the older version is waiting to put itself back
    [void](Read-Host 'Press Enter to close')
} finally {
    if (-not $script:Restart -and @('done', 'stopped', 'failed') -notcontains $script:Dash.State) { Send-Report -State 'closed' }
    if ($script:Server) { $script:Server.Stop() }
    try { Set-KeepAwake $false } catch { }
}
if ($script:Restart) {
    Start-NextVersion { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$PSScriptRoot\Window.ps1" -UserProfilePath $UserProfilePath } $script:Server.Port $script:Server.Token
}
