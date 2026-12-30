# Is this laptop set up so that the transfer can work? Loaded by Window.ps1, after Screens.ps1.
# Nothing here changes a setting. Each problem comes with what to do about it.
#
# Every check returns what it found: ok, warn (may cause trouble) or fail (the transfer will not work).

function New-Finding([string]$Status, [string]$Note, [string]$Fix = '', [string]$Open = '') {
    return [pscustomobject]@{ status = $Status; note = $Note; fix = $Fix; open = $Open }
}

# The only Settings pages the window may open.
$SettingPages = @{
    network  = 'ms-settings:network-status'
    vpn      = 'ms-settings:network-vpn'
    power    = 'ms-settings:powersleep'
    storage  = 'ms-settings:storagesense'
    firewall = 'windowsdefender://network'
}

function Get-ActiveNetwork {
    # The adapter that reaches the home network.
    return Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq 'Up' } | Select-Object -First 1
}

function Test-SlowBand($Network) {
    # Windows only tells the Wi-Fi band through netsh, and may refuse. Then nothing is said about it.
    if ([int]$Network.NetAdapter.NdisPhysicalMedium -ne 9) { return $false }        # 9 = Wi-Fi
    try { return ((& netsh.exe wlan show interfaces) -join "`n") -match ':\s*2[.,]4\s*GHz' } catch { return $false }
}

$ChecksForBoth = [ordered]@{
    'Windows and PowerShell' = {
        if ("$($ExecutionContext.SessionState.LanguageMode)" -ne 'FullLanguage') { return New-Finding 'fail' 'Windows is limiting what scripts can do.' 'Windows may be in S mode, or managed by a workplace or school. See Settings > System > Activation.' }
        if (-not (Get-Command robocopy.exe -ErrorAction SilentlyContinue)) { return New-Finding 'fail' 'The Windows copy tool (robocopy) is missing.' 'Run Windows Update, then try again.' }
        return New-Finding 'ok' "PowerShell $($PSVersionTable.PSVersion)"
    }
    'Home network' = {
        $n = Get-ActiveNetwork
        if (-not $n) { return New-Finding 'fail' 'This laptop is not connected to a network.' 'Join the same Wi-Fi as the other laptop, or plug in a network cable.' 'network' }
        $speed = "$($n.NetAdapter.LinkSpeed)"
        $text = "$($n.InterfaceAlias), address $(@($n.IPv4Address)[0].IPAddress), $speed"
        if ([int64]$n.NetAdapter.ReceiveLinkSpeed -gt 0 -and [int64]$n.NetAdapter.ReceiveLinkSpeed -lt 100000000) { return New-Finding 'warn' $text 'This is a slow connection. Move closer to the router, choose its 5 GHz network, or use a cable.' 'network' }
        if (Test-SlowBand $n) { return New-Finding 'warn' "$text, 2.4 GHz" 'This is the slower kind of Wi-Fi. If your router also has a 5 GHz network, join that on both laptops, or use a cable.' 'network' }
        return New-Finding 'ok' $text
    }
    'VPN' = {
        $on = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' -and "$($_.InterfaceDescription) $($_.Name)" -match '\bVPN\b|WireGuard|Wintun|TAP-|OpenVPN|AnyConnect|Fortinet|GlobalProtect|NordLynx|Tailscale|ZeroTier' })
        $on += @(Get-VpnConnection -ErrorAction SilentlyContinue | Where-Object { $_.ConnectionStatus -eq 'Connected' })
        if ($on.Count) { return New-Finding 'warn' "On: $($on[0].Name)" 'Turn the VPN off until the transfer is finished. It can hide the laptops from each other.' 'vpn' }
        return New-Finding 'ok' 'Off'
    }
    'Power' = {
        $b = @(Get-CimInstance Win32_Battery -ErrorAction Stop)
        if ($b.Count -and $b[0].BatteryStatus -eq 1) { return New-Finding 'warn' "On battery, $($b[0].EstimatedChargeRemaining)%" 'Plug in the charger and keep the lid open. Closing the lid stops the transfer.' }
        return New-Finding 'ok' 'Plugged in'
    }
    'Security software' = {
        $other = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction Stop | Where-Object { $_.displayName -notmatch 'Defender' } | ForEach-Object { $_.displayName } | Select-Object -Unique)
        if ($other.Count) { return New-Finding 'warn' ($other -join ', ') 'If the laptops cannot connect, look in this program for a setting that blocks file sharing on your home network.' }
        return New-Finding 'ok' 'Windows Security'
    }
}

$ChecksForNew = [ordered]@{
    'File sharing service' = {
        $s = Get-Service LanmanServer -ErrorAction Stop
        if ("$($s.StartType)" -eq 'Disabled') { return New-Finding 'fail' 'The Server service is disabled.' 'Press Win+R, open services.msc, find Server, and set Startup type to Automatic.' }
        $c = Get-SmbServerConfiguration -ErrorAction Stop
        if (-not $c.EnableSMB2Protocol) { return New-Finding 'fail' 'Modern file sharing (SMB 2 and 3) is turned off.' 'In PowerShell as administrator, run: Set-SmbServerConfiguration -EnableSMB2Protocol $true' }
        return New-Finding 'ok' 'Ready, with encryption'
    }
    'File sharing on this connection' = {
        $n = Get-ActiveNetwork
        if (-not $n) { return New-Finding 'fail' 'No network connection to check.' 'Connect to your home network first.' 'network' }
        $b = Get-NetAdapterBinding -InterfaceAlias $n.InterfaceAlias -ComponentID ms_server -ErrorAction Stop
        if (-not $b.Enabled) { return New-Finding 'fail' "File and Printer Sharing is off for $($n.InterfaceAlias)." "Press Win+R, open ncpa.cpl, right-click $($n.InterfaceAlias), choose Properties, and tick File and Printer Sharing for Microsoft Networks." }
        return New-Finding 'ok' "On for $($n.InterfaceAlias)"
    }
    'Firewall' = {
        $n = Get-ActiveNetwork
        $kind = 'Public'
        if ($n) { $kind = "$((Get-NetConnectionProfile -InterfaceAlias $n.InterfaceAlias -ErrorAction Stop | Select-Object -First 1).NetworkCategory)" -replace 'DomainAuthenticated', 'Domain' }
        $p = Get-NetFirewallProfile -Name $kind -PolicyStore ActiveStore -ErrorAction Stop
        if ("$($p.Enabled)" -eq 'True' -and "$($p.AllowInboundRules)" -eq 'False') { return New-Finding 'fail' 'Windows is blocking all incoming connections.' "Open the $($kind.ToLower()) network page and untick Blocks all incoming connections." 'firewall' }
        if ("$($p.Enabled)" -eq 'True' -and "$($p.AllowLocalFirewallRules)" -eq 'False') { return New-Finding 'fail' 'A workplace or school policy ignores this laptop''s own firewall rules.' 'Ask whoever manages this laptop to allow file sharing (TCP port 445) on the local network.' }
        return New-Finding 'ok' "Allows the temporary rule ($($kind.ToLower()) network)"
    }
    'Sign-in for the other laptop' = {
        if (-not (Get-Command New-LocalUser -ErrorAction SilentlyContinue)) { return New-Finding 'fail' 'Windows cannot create the temporary account.' 'Run Windows Update, then try again.' }
        $v = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\MSV1_0' -ErrorAction Stop).RestrictReceivingNTLMTraffic   # 1 only blocks domain accounts
        if ($v -ge 2) { return New-Finding 'fail' 'A security policy blocks sign-in with a local account over the network (incoming NTLM).' 'In secpol.msc, under Local Policies > Security Options, set Restrict NTLM: Incoming NTLM traffic to Allow all until the transfer is finished.' }
        return New-Finding 'ok' 'Temporary account can be used'
    }
    'Free space' = {
        $d = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$env:SystemDrive'" -ErrorAction Stop
        if ($d.FreeSpace -lt 11GB) { return New-Finding 'fail' "$(Format-Size $d.FreeSpace) free" 'Free up some space. 10 GB is always kept spare.' 'storage' }
        return New-Finding 'ok' "$(Format-Size $d.FreeSpace) free"
    }
}

$ChecksForOld = [ordered]@{
    'Connecting to shared folders' = {
        $s = Get-Service LanmanWorkstation -ErrorAction Stop
        if ("$($s.Status)" -ne 'Running') { return New-Finding 'fail' 'The Workstation service is not running.' 'Press Win+R, open services.msc, find Workstation, set Startup type to Automatic, and start it.' }
        $n = Get-ActiveNetwork
        if ($n) {
            $b = Get-NetAdapterBinding -InterfaceAlias $n.InterfaceAlias -ComponentID ms_msclient -ErrorAction Stop
            if (-not $b.Enabled) { return New-Finding 'fail' "Client for Microsoft Networks is off for $($n.InterfaceAlias)." "Press Win+R, open ncpa.cpl, right-click $($n.InterfaceAlias), choose Properties, and tick Client for Microsoft Networks." }
        }
        return New-Finding 'ok' 'Ready'
    }
    'Sign-in to the other laptop' = {
        $v = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa\MSV1_0' -ErrorAction Stop).RestrictSendingNTLMTraffic
        if ($v -ge 2) { return New-Finding 'fail' 'A security policy blocks signing in to other computers with a local account (outgoing NTLM).' 'In secpol.msc, under Local Policies > Security Options, set Restrict NTLM: Outgoing NTLM traffic to Allow all until the transfer is finished.' }
        $c = Get-SmbClientConfiguration -ErrorAction Stop
        if ($c.PSObject.Properties['BlockNTLM'] -and $c.BlockNTLM) { return New-Finding 'fail' 'Windows is set to refuse this kind of sign-in for shared folders.' 'In PowerShell as administrator, run: Set-SmbClientConfiguration -BlockNTLM $false. Turn it back on afterwards with $true.' }
        return New-Finding 'ok' 'Allowed'
    }
    'Open programs' = {
        $names = @{ OUTLOOK = 'Outlook'; olk = 'Outlook'; WINWORD = 'Word'; EXCEL = 'Excel'; POWERPNT = 'PowerPoint'; ONENOTE = 'OneNote' }
        $open = @(Get-Process -ErrorAction Stop | Where-Object { $names.ContainsKey($_.ProcessName) } | ForEach-Object { $names[$_.ProcessName] } | Sort-Object -Unique)
        if ($open.Count) { return New-Finding 'warn' "Open: $($open -join ', ')" 'Save your work and close these. Files that are in use may not copy.' }
        return New-Finding 'ok' 'No Office programs are open'
    }
}

function Invoke-Checks($Checks, [string]$Where) {
    # Fills in the list on screen one line at a time. Returns nothing; the results are in $script:Ui.checks.
    foreach ($name in $Checks.Keys) {
        $row = @{ label = $name; status = 'now'; note = ''; fix = ''; open = '' }
        $script:Ui.checks = @(@($script:Ui.checks) + $row)
        Publish-Ui
        # A check that cannot run is not a reason to stop: the transfer may still work.
        try { $f = & $Checks[$name] | Select-Object -Last 1 }
        catch { $f = New-Finding 'unknown' 'Could not check this. The transfer may still work.'; Write-Host "Check '$name': $($_.Exception.Message)" }
        foreach ($k in 'status', 'note', 'fix', 'open') { $row[$k] = [string]$f.$k }
        if ($f.status -eq 'warn' -or $f.status -eq 'fail') { Send-Report -Note "Check on the $Where laptop: $name. $($f.note)" }
        Publish-Ui
    }
}

function Confirm-Checks($Checks, [string]$Where, [string]$Screen) {
    # Shows the checks and waits for Continue. Settings can be corrected and checked again as often as needed.
    while ($true) {
        Show-Screen $Screen @{ checks = @(); checking = $true }
        Invoke-Checks $Checks $Where
        $script:Ui.checking = $false
        Publish-Ui
        while ($true) {
            $c = Wait-Ui @('continue', 'recheck', 'settings')
            if ($c.do -ne 'settings') { break }
            $page = $SettingPages[[string]$c.page]
            if ($page) { try { Start-Process $page } catch { Show-Problem 'Could not open that page. Follow the written steps instead.' } }
        }
        if ($c.do -eq 'continue') { return }
    }
}

function Join-Checks($First, $Second) {
    $all = [ordered]@{}
    foreach ($set in @($First, $Second)) { foreach ($k in $set.Keys) { $all[$k] = $set[$k] } }
    return $all
}

# ---------- once the laptops are paired: does the link really work? ----------

$ChecksForLink = [ordered]@{
    'New laptop''s settings' = {
        $file = "$($script:Link.Root)\_checks.json"
        foreach ($try in 1..10) { if (Test-Path -LiteralPath $file) { break }; Start-Sleep -Milliseconds 500 }
        if (-not (Test-Path -LiteralPath $file)) { return New-Finding 'unknown' 'The new laptop did not send its results. Look at its window.' }
        $bad = @((Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json) | ForEach-Object { $_ } | Where-Object { $_.status -eq 'fail' -or $_.status -eq 'warn' })
        if ($bad.Count) { return New-Finding 'warn' ((@($bad | ForEach-Object { "$($_.label): $($_.note)" })) -join ' ') 'You are connected, so this may not matter. The steps to correct it are in the new laptop''s window under Details.' }
        return New-Finding 'ok' 'All fine'
    }
    'Writing to the new laptop' = {
        try { $l = Measure-Link $script:Link.Root }
        catch { return New-Finding 'fail' "Could not write a test file: $($_.Exception.Message)" 'On the new laptop, close its window, run START again, and use the new pairing code.' }
        if (-not $l.Same) { return New-Finding 'fail' 'The test file arrived damaged.' 'Restart the router and both laptops, then try again.' }
        $script:LinkRate = $l.Rate
        $script:LinkResume = $l.Resume
        $text = "Works, at about $(Format-Size $l.Rate)/s. At that speed, 10 GB takes about $(Format-Duration (10GB / $l.Rate))."
        if ($l.Rate -lt $SlowLink) { return New-Finding 'warn' $text 'This is slow. A network cable from each laptop to the router is fastest. Otherwise use the router''s 5 GHz Wi-Fi, or move both laptops closer to it. Then check again.' }
        return New-Finding 'ok' $text
    }
    'Encryption' = {
        $c = @(Get-SmbConnection -ErrorAction Stop | Where-Object { $_.ShareName -eq $ShareName })
        if ($c.Count -and $c[0].PSObject.Properties['Encrypted'] -and -not $c[0].Encrypted) { return New-Finding 'fail' 'The connection is not encrypted.' 'Install Windows updates on both laptops, then try again.' }
        if (-not $c.Count) { return New-Finding 'unknown' 'Could not check this. The new laptop only accepts encrypted connections.' }
        return New-Finding 'ok' 'On'
    }
}

function Get-ConnectAdvice([string]$Name, [string]$Typed) {
    # Why could the new laptop not be reached? Looks before guessing.
    $ip = $Typed
    if (-not $ip) {
        foreach ($n in @($Name, "$Name.local")) {
            try { $ip = [string]([System.Net.Dns]::GetHostAddresses($n) | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1) } catch { }
            if ($ip) { break }
        }
    }
    if (-not $ip) { return "No computer called $Name was found on this network. Check the name, and that both laptops are on the same Wi-Fi (not a guest network). You can also type its IP address below." }
    try {
        $mine = @((Get-ActiveNetwork).IPv4Address)[0]
        if (-not (Test-SameNetwork $mine.IPAddress $ip $mine.PrefixLength)) { return "The laptops are on different networks: this one is $($mine.IPAddress) and the new one is $ip. Put both on the same Wi-Fi, not a guest network, and turn off any VPN." }
    } catch { }
    return "Found the new laptop at $ip, but it is not accepting the connection. Check that its window shows a pairing code. If it does, look at the results of its own check, and turn off any VPN or extra security software there."
}

function Test-SameNetwork([string]$A, [string]$B, [int]$Bits) {
    $x = ([System.Net.IPAddress]$A).GetAddressBytes()
    $y = ([System.Net.IPAddress]$B).GetAddressBytes()
    for ($i = 0; $i -lt 4 -and $Bits -gt 0; $i++) {
        $keep = [Math]::Min(8, $Bits)
        $mask = 256 - [int][Math]::Pow(2, 8 - $keep)
        if (($x[$i] -band $mask) -ne ($y[$i] -band $mask)) { return $false }
        $Bits -= $keep
    }
    return $true
}
