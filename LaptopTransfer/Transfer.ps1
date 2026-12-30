# Copies personal files from an old Windows laptop to a new one over the local network.
# Run on BOTH laptops via START.cmd. It asks which laptop is which, unless laptops.json says so.
param(
    [string]$UserProfilePath = $env:USERPROFILE,
    [switch]$AppsOnly,
    [switch]$SettingsOnly
)

$ErrorActionPreference = 'Stop'
$OldName   = ''
$NewName   = ''
# Optional: {"OldName": "...", "NewName": "..."} next to this script skips the questions.
$NamesFile = "$PSScriptRoot\laptops.json"
if (Test-Path -LiteralPath $NamesFile) {
    $names = Get-Content -LiteralPath $NamesFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $OldName = [string]$names.OldName
    $NewName = [string]$names.NewName
}
$ShareName = 'LaptopTransfer$'
$TempUser  = 'laptopxfer'
$RuleName  = 'LaptopTransfer-SMB-In'
$Staging   = Join-Path $env:SystemDrive 'FromOldLaptop'
$LogDir    = Join-Path $env:TEMP 'LaptopTransfer'
# Optional: written by the dashboard. Without it everything works as before.
$DashFile = "$PSScriptRoot\dashboard.json"
$AppListName = 'Apps from old laptop.html'
if ($AppsOnly) {
    # Separate names, so this mode never touches a file transfer that is still running.
    $ShareName = 'LaptopApps$'
    $TempUser  = 'laptopapps'
    $RuleName  = 'LaptopApps-SMB-In'
    $Staging   = Join-Path $env:SystemDrive 'FromOldLaptop-Apps'
}
if ($SettingsOnly) {
    $ShareName = 'LaptopSettings$'
    $TempUser  = 'laptopsettings'
    $RuleName  = 'LaptopSettings-SMB-In'
    $Staging   = Join-Path $env:SystemDrive 'FromOldLaptop-Settings'
}
# Per-user Windows preferences that are safe to move between different machines.
$SettingKeys = [ordered]@{
    'Mouse'           = 'Control Panel\Mouse'
    'Cursors'         = 'Control Panel\Cursors'
    'Keyboard'        = 'Control Panel\Keyboard'
    'Accessibility'   = 'Control Panel\Accessibility'
    'Region formats'  = 'Control Panel\International'
    'File Explorer and taskbar' = 'Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    'Light or dark mode'        = 'Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
    'Accent color'    = 'Software\Microsoft\Windows\DWM'
}
# App preferences, relative to AppData. None of these hold passwords.
$PreferencePaths = @(
    'Roaming\Microsoft\Signatures', 'Roaming\Microsoft\UProof', 'Roaming\Microsoft\Templates',
    'Roaming\Code\User\settings.json', 'Roaming\Code\User\keybindings.json', 'Roaming\Code\User\snippets',
    'Roaming\Notepad++',
    'Local\Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json'
)
$KnownNames = @('Desktop', 'Documents', 'Pictures', 'Music', 'Videos', 'Downloads')

# ---------- shared helpers ----------

function Say([string]$Text, [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }

function Ask-YesNo([string]$Question) {
    while ($true) {
        $a = (Read-Host "$Question (y/n)").Trim().ToLower()
        if ($a -eq 'y' -or $a -eq 'yes') { return $true }
        if ($a -eq 'n' -or $a -eq 'no') { return $false }
    }
}

function Get-Role {
    if ($OldName -and $env:COMPUTERNAME -eq $OldName) { return 'old' }
    if ($NewName -and $env:COMPUTERNAME -eq $NewName) { return 'new' }
    Say "This computer is $env:COMPUTERNAME."
    while ($true) {
        $a = (Read-Host 'Is it the OLD laptop (sends files) or the NEW laptop (receives them)? Type old or new').Trim().ToLower()
        if ($a -eq 'old' -or $a -eq 'new') { return $a }
    }
}

$FindKind = 'text'
if ($AppsOnly) { $FindKind = 'apps' }
if ($SettingsOnly) { $FindKind = 'settings' }

# ---------- finding the other laptop on the network ----------
#
# While the new laptop shows a pairing code it answers "who is there?" messages from the local network with its
# computer name and which version it runs. The pairing code is never sent, and is still needed to connect.

$FindPort = 8790
$FindRule = 'LaptopTransfer-Find-In'
$script:Beacon = $null         # the new laptop's listening socket
$script:Seekers = @{}          # old laptops that asked, and when
$script:Finder = $null         # the old laptop's search
$script:Nearby = @{}           # new laptops that answered

function Read-FindMessage([byte[]]$Data) {
    # Anyone on the network can send these, so anything unexpected is ignored.
    if (-not $Data -or $Data.Length -gt 1400) { return $null }
    try { $m = [System.Text.Encoding]::UTF8.GetString($Data) | ConvertFrom-Json } catch { return $null }
    if (-not $m -or [string]$m.App -cne 'laptop-transfer' -or [string]$m.V -ne '1') { return $null }
    if ([string]$m.Name -notmatch '\A[A-Za-z0-9-]{1,63}\z' -or [string]$m.Id -cnotmatch '\A[0-9a-f]{32}\z') { return $null }
    if (@('ask', 'answer', 'pair', 'pairkey', 'proof', 'result') -cnotcontains [string]$m.Type -or @('window', 'text', 'apps', 'settings') -cnotcontains [string]$m.Kind) { return $null }
    if (@('pair', 'pairkey') -ccontains [string]$m.Type -and [string]$m.Key -cnotmatch '\A[0-9a-f]{512}\z') { return $null }
    if (([string]$m.Type -ceq 'proof' -or [string]$m.Ok -eq '1') -and [string]$m.Proof -cnotmatch '\A[0-9a-f]{64}\z') { return $null }
    if ([string]$m.Ok -eq '1' -and [string]$m.Box -cnotmatch '\A[0-9a-f]{64}\z') { return $null }
    return $m
}

function New-FindMessage([string]$Type, [string]$Id, [hashtable]$More = @{}) {
    $all = @{ App = 'laptop-transfer'; V = 1; Type = $Type; Id = $Id; Name = $env:COMPUTERNAME; Kind = $FindKind } + $More
    return , [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $all -Compress))
}

function New-FindSocket([System.Net.IPAddress]$Address, [int]$Port) {
    $u = New-Object System.Net.Sockets.UdpClient (New-Object System.Net.IPEndPoint $Address, $Port)
    $u.EnableBroadcast = $true
    # Windows otherwise reports "nobody listening" replies as errors on the next read.
    try { [void]$u.Client.IOControl(-1744830452, [byte[]](0, 0, 0, 0), $null) } catch { }
    return $u
}

function Open-Beacon {
    Close-Beacon
    try {
        [void](New-NetFirewallRule -Name $FindRule -DisplayName 'Laptop transfer finder (temporary)' -Direction Inbound -Action Allow `
            -Protocol UDP -LocalPort $FindPort -RemoteAddress LocalSubnet -Profile Any)
        $script:Beacon = New-FindSocket ([System.Net.IPAddress]::Any) $FindPort
    } catch {
        $why = $_.Exception.Message
        Close-Beacon
        throw "Could not get ready for pairing: $why Close other copies of this program, or restart this laptop, and try again."
    }
}

function Close-Beacon {
    if ($script:Beacon) { try { $script:Beacon.Close() } catch { } }
    $script:Beacon = $null
    $script:Seekers = @{}
    try { Remove-NetFirewallRule -Name $FindRule -ErrorAction SilentlyContinue } catch { Say "Could not remove the firewall rule: $_" 'Yellow' }
}

function Send-FindAnswers {
    # Answers waiting questions. A limited number each time, so a flood cannot hold up the window.
    if (-not $script:Beacon) { return }
    $script:PairBudget = 2         # the slow part of pairing, limited per pass
    foreach ($n in 1..20) {
        try {
            if ($script:Beacon.Available -le 0) { break }
            $from = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
            $m = Read-FindMessage $script:Beacon.Receive([ref]$from)
            if (-not $m -or $m.Name -eq $env:COMPUTERNAME -or @('ask', 'pair', 'proof') -cnotcontains $m.Type) { continue }
            if ($m.Type -cne 'ask') {
                $data = [byte[]](Get-PairReply $m)
                if ($data) { [void]$script:Beacon.Send($data, $data.Length, $from) }
                continue
            }
            $data = New-FindMessage 'answer' $m.Id
            [void]$script:Beacon.Send($data, $data.Length, $from)
            if ($script:Seekers.Count -lt 8 -or $script:Seekers.ContainsKey([string]$m.Name)) { $script:Seekers[[string]$m.Name] = [DateTime]::UtcNow }
        } catch { }
    }
    foreach ($k in @($script:Seekers.Keys)) { if (([DateTime]::UtcNow - $script:Seekers[$k]).TotalSeconds -gt 15) { $script:Seekers.Remove($k) } }
}

function Get-FindTargets {
    # This laptop's address on each network, with that network's "everyone" address.
    foreach ($n in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ("$($n.OperationalStatus)" -ne 'Up' -or "$($n.NetworkInterfaceType)" -eq 'Loopback') { continue }
        foreach ($a in $n.GetIPProperties().UnicastAddresses) {
            if ("$($a.Address.AddressFamily)" -ne 'InterNetwork') { continue }
            $ip = $a.Address.GetAddressBytes()
            $mask = $a.IPv4Mask.GetAddressBytes()
            if ($mask[0] -eq 0) { continue }
            $all = [byte[]](0..3 | ForEach-Object { $ip[$_] -bor (255 - $mask[$_]) })
            [pscustomobject]@{ Local = $a.Address; Everyone = (New-Object System.Net.IPAddress (, $all)) }
        }
    }
}

function Search-Nearby {
    # Asks every 2 seconds and collects answers. Call it often; it never waits. Results are in $script:Nearby.
    $now = [DateTime]::UtcNow
    if (-not $script:Finder) { $script:Finder = @{ Id = [guid]::NewGuid().ToString('N'); Key = ''; Sockets = @(); Next = $now } }
    $f = $script:Finder
    if ($now -ge $f.Next) {
        $f.Next = $now.AddSeconds(2)
        try {
            $targets = @(Get-FindTargets)
            $key = ($targets | ForEach-Object { "$($_.Local)" }) -join ','
            if ($key -ne $f.Key) {
                # First time, or the network changed.
                foreach ($s in $f.Sockets) { try { $s.Udp.Close() } catch { } }
                $f.Key = $key
                $f.Sockets = @(foreach ($t in $targets) { try { @{ Udp = (New-FindSocket $t.Local 0); To = (New-Object System.Net.IPEndPoint $t.Everyone, $FindPort) } } catch { } })
            }
        } catch { }
        $data = New-FindMessage 'ask' $f.Id
        foreach ($s in $f.Sockets) { try { [void]$s.Udp.Send($data, $data.Length, $s.To) } catch { } }
    }
    foreach ($s in $f.Sockets) {
        foreach ($n in 1..20) {
            try {
                if ($s.Udp.Available -le 0) { break }
                $from = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
                $m = Read-FindMessage $s.Udp.Receive([ref]$from)
                if (-not $m -or $m.Type -cne 'answer' -or $m.Id -cne $f.Id -or $m.Name -eq $env:COMPUTERNAME) { continue }
                $name = ([string]$m.Name).ToUpper()
                $known = $script:Nearby[$name]
                # On two networks at once: stay with the address that answered first.
                if ($known -and $known.Address -ne "$($from.Address)" -and ($now - $known.Seen).TotalSeconds -lt 5) { continue }
                if ($known -or $script:Nearby.Count -lt 8) { $script:Nearby[$name] = @{ Name = $name; Address = "$($from.Address)"; Kind = [string]$m.Kind; Seen = $now } }
            } catch { }
        }
    }
    foreach ($k in @($script:Nearby.Keys)) { if (($now - $script:Nearby[$k].Seen).TotalSeconds -gt 9) { $script:Nearby.Remove($k) } }
}

function Close-Finder {
    if ($script:Finder) { foreach ($s in $script:Finder.Sockets) { try { $s.Udp.Close() } catch { } } }
    $script:Finder = $null
    $script:Nearby = @{}
}

function Find-ByName([string]$Name, [double]$Seconds = 4) {
    # Works when Windows cannot look up the name, or the address has changed.
    $mine = -not $script:Finder
    $end = [DateTime]::UtcNow.AddSeconds($Seconds)
    try {
        while ($true) {
            Search-Nearby
            $n = $script:Nearby[$Name.ToUpper()]
            if ($n) { return $n.Address }
            if ([DateTime]::UtcNow -ge $end) { return $null }
            Start-Sleep -Milliseconds 200
        }
    } finally { if ($mine) { Close-Finder } }
}

# ---------- pairing with a 4-number code ----------
#
# Four numbers are too few to be a password: anyone who recorded the connection could try all 10,000. So the shared
# folder has a long random password that nobody sees, and the code is only used to hand it over. The laptops do a
# password-authenticated key exchange (the SPAKE2 design, with the 2048-bit group from RFC 3526). A recording of it
# gives no way to test a guess, and each guess needs a new attempt at the new laptop, which counts the wrong ones.

$PairPrime = (
    'ffffffffffffffffc90fdaa22168c234c4c6628b80dc1cd129024e088a67cc74020bbea63b139b22514a08798e3404ddef95' +
    '19b3cd3a431b302b0a6df25f14374fe1356d6d51c245e485b576625e7ec6f44c42e9a637ed6b0bff5cb6f406b7edee386bfb' +
    '5a899fa5ae9f24117c4b1fe649286651ece45b3dc2007cb8a163bf0598da48361c55d39a69163fa8fd24cf5f83655d23dca3' +
    'ad961c62f356208552bb9ed529077096966d670c354e4abc9804f1746c08ca18217c32905e462e36ce3be39e772c180e8603' +
    '9b2783a2ec07a28fb5c55df06f4c52c9de2bcbf6955817183995497cea956ae515d2261898fa051015728e5a8aacaa68ffff' +
    'ffffffffffff'
)
$PairTries = 3                 # wrong codes before the code changes
$PairRounds = 5                # changes before pairing is switched off
$script:PairMath = $null
$script:Pairs = @{}            # attempts under way on the new laptop
$script:PairState = @{ Code = ''; Secret = ''; Wrong = 0; Rounds = 0; Off = $false }

function Get-RandomBytes([int]$Count) {
    $b = New-Object byte[] $Count
    $r = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $r.GetBytes($b) } finally { $r.Dispose() }
    return , $b
}

function New-PairingCode { return '{0:0000}' -f ([BitConverter]::ToUInt32((Get-RandomBytes 4), 0) % 10000) }

function New-PairingSecret {
    $alphabet = 'abcdefghjkmnpqrstuvwxyz23456789'
    return -join ((Get-RandomBytes 32) | ForEach-Object { $alphabet[$_ % $alphabet.Length] })
}

function ConvertTo-Hex([byte[]]$Data) { return ([BitConverter]::ToString($Data) -replace '-', '').ToLower() }
function ConvertFrom-PairHex([string]$Hex) { return [bigint]::Parse("0$Hex", [System.Globalization.NumberStyles]::AllowHexSpecifier) }
function ConvertTo-PairHex([bigint]$Number) { return $Number.ToString('x').TrimStart('0').PadLeft(512, '0') }

function Get-PairHash([string]$Text) {
    $h = [System.Security.Cryptography.SHA256]::Create()
    try { return ConvertTo-Hex $h.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text)) } finally { $h.Dispose() }
}

function Get-PairMac([string]$Key, [string]$Text) {
    $h = New-Object System.Security.Cryptography.HMACSHA256 (, [System.Text.Encoding]::ASCII.GetBytes($Key))
    try { return ConvertTo-Hex $h.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text)) } finally { $h.Dispose() }
}

function Get-PairMath {
    if (-not $script:PairMath) {
        $m = @{ P = (ConvertFrom-PairHex $PairPrime) }
        $m.Q = ($m.P - 1) / 2
        # Two fixed numbers made from a hash, so nobody can know how they relate to each other.
        foreach ($n in 'Old', 'New') {
            $wide = ConvertFrom-PairHex (-join (1..8 | ForEach-Object { Get-PairHash "laptop-transfer pairing $n $_" }))
            $m[$n] = [bigint]::ModPow($wide, 2, $m.P)
        }
        $script:PairMath = $m
    }
    return $script:PairMath
}

function Test-PairNumber([bigint]$Number) {
    $m = Get-PairMath
    return $Number -gt 1 -and $Number -lt ($m.P - 1) -and [bigint]::ModPow($Number, $m.Q, $m.P).IsOne
}

function New-PairNumber([string]$Side, [string]$Code) {
    # This side's secret number, and the public one that hides both it and the code.
    $m = Get-PairMath
    $w = ConvertFrom-PairHex (Get-PairHash "laptop-transfer code $Code")
    $x = ConvertFrom-PairHex (ConvertTo-Hex (Get-RandomBytes 32))
    $public = ([bigint]::ModPow(4, $x, $m.P) * [bigint]::ModPow($m[$Side], $w, $m.P)) % $m.P
    return @{ Secret = $x; Word = $w; Public = (ConvertTo-PairHex $public) }
}

function Get-PairKey($Mine, [string]$OtherSide, [string]$OtherPublic, [string]$Id, [string]$OldName, [string]$NewName, [string]$OldPublic, [string]$NewPublic) {
    $m = Get-PairMath
    # Takes the code back out of the other side's number. Only the same code leads to the same key.
    $bare = ((ConvertFrom-PairHex $OtherPublic) * [bigint]::ModPow($m[$OtherSide], $m.Q - $Mine.Word, $m.P)) % $m.P
    $shared = ConvertTo-PairHex ([bigint]::ModPow($bare, $Mine.Secret, $m.P))
    return Get-PairHash (('laptop-transfer 1', $Id, $OldName.ToUpper(), $NewName.ToUpper(), $OldPublic, $NewPublic, $shared, (ConvertTo-PairHex $Mine.Word)) -join '|')
}

function Protect-PairSecret([string]$Key, [byte[]]$Data) {
    # Used once per key, for exactly 32 bytes. The same step hides and reveals.
    $pad = Get-PairMac $Key 'box'
    return , [byte[]](0..31 | ForEach-Object { $Data[$_] -bxor [Convert]::ToByte($pad.Substring(2 * $_, 2), 16) })
}

function Start-Pairing([string]$Code, [string]$Secret) {
    $script:Pairs = @{}
    $script:PairState = @{ Code = $Code; Secret = $Secret; Wrong = 0; Rounds = 0; Off = $false }
}

function Get-PairReply($Message) {
    # The new laptop's side. Asking again gives the same answer and does not count as another guess.
    $s = $script:PairState
    $id = [string]$Message.Id
    foreach ($k in @($script:Pairs.Keys)) { if (([DateTime]::UtcNow - $script:Pairs[$k].At).TotalSeconds -gt 90) { $script:Pairs.Remove($k) } }
    $a = $script:Pairs[$id]
    if ($Message.Type -ceq 'pair') {
        if ($a) { return $a.First }
        if ($s.Off -or -not $s.Code) { return New-FindMessage 'result' $id @{ Ok = 0; Why = 'off' } }
        if ($script:Pairs.Count -ge 8 -or $script:PairBudget -le 0) { return $null }      # the other side asks again
        $script:PairBudget--
        if (-not (Test-PairNumber (ConvertFrom-PairHex $Message.Key))) { return $null }
        $mine = New-PairNumber 'New' $s.Code
        $a = @{ At = [DateTime]::UtcNow; Last = $null; First = (New-FindMessage 'pairkey' $id @{ Key = $mine.Public }) }
        $a.Key = Get-PairKey $mine 'Old' $Message.Key $id $Message.Name $env:COMPUTERNAME $Message.Key $mine.Public
        $script:Pairs[$id] = $a
        return $a.First
    }
    if (-not $a) { return New-FindMessage 'result' $id @{ Ok = 0; Why = 'wrong' } }
    if ($a.Last) { return $a.Last }
    if ([string]$Message.Proof -ceq (Get-PairMac $a.Key 'old')) {
        $s.Wrong = 0
        $box = ConvertTo-Hex (Protect-PairSecret $a.Key ([System.Text.Encoding]::ASCII.GetBytes($s.Secret.PadRight(32))))
        $a.Last = New-FindMessage 'result' $id @{ Ok = 1; Box = $box; Proof = (Get-PairMac $a.Key "new $box") }
        return $a.Last
    }
    $a.Last = New-FindMessage 'result' $id @{ Ok = 0; Why = 'wrong' }
    $s.Wrong++
    if ($s.Wrong -ge $PairTries) {
        # Attempts begun with the previous code are dropped with it.
        $s.Wrong = 0
        $s.Rounds++
        $script:Pairs = @{ $id = $a }
        if ($s.Rounds -ge $PairRounds) { $s.Code = ''; $s.Off = $true; Say 'Too many wrong codes, so pairing is off. Close this window and run START again.' 'Red' }
        else { $s.Code = New-PairingCode; Say "The pairing code changed after $PairTries wrong tries. It is now $($s.Code)" 'Yellow' }
    }
    return $a.Last
}

function Wait-PairReply($Socket, $To, [byte[]]$Data, [string]$Id, [string]$Want) {
    # Messages can get lost, so it asks again until there is an answer.
    $end = [DateTime]::UtcNow.AddSeconds(20)
    $next = [DateTime]::MinValue
    while ([DateTime]::UtcNow -lt $end) {
        if ([DateTime]::UtcNow -ge $next) { [void]$Socket.Send($Data, $Data.Length, $To); $next = [DateTime]::UtcNow.AddSeconds(2) }
        try {
            while ($Socket.Available -gt 0) {
                $from = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
                $m = Read-FindMessage $Socket.Receive([ref]$from)
                if ($m -and "$($from.Address)" -eq "$($To.Address)" -and $m.Id -ceq $Id -and @($Want, 'result') -ccontains $m.Type) { return $m }
            }
        } catch { }
        Start-Sleep -Milliseconds 100
    }
    return $null
}

function Invoke-Pairing([string]$Address, [string]$Name, [string]$Code) {
    # The old laptop's side. Why is empty when it worked, or: silent, wrong, off, name.
    $id = [guid]::NewGuid().ToString('N')
    $to = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Parse($Address)), $FindPort
    $u = New-FindSocket ([System.Net.IPAddress]::Any) 0
    try {
        $mine = New-PairNumber 'Old' $Code
        $m = Wait-PairReply $u $to (New-FindMessage 'pair' $id @{ Key = $mine.Public }) $id 'pairkey'
        if (-not $m) { return @{ Why = 'silent' } }
        if ($m.Type -ceq 'result') { return @{ Why = $(if ($m.Why -ceq 'off') { 'off' } else { 'wrong' }) } }
        if ([string]$m.Name -ne $Name) { return @{ Why = 'name'; Name = [string]$m.Name } }
        if (-not (Test-PairNumber (ConvertFrom-PairHex $m.Key))) { return @{ Why = 'silent' } }
        $key = Get-PairKey $mine 'New' $m.Key $id $env:COMPUTERNAME $Name $mine.Public $m.Key
        $r = Wait-PairReply $u $to (New-FindMessage 'proof' $id @{ Proof = (Get-PairMac $key 'old') }) $id 'result'
        if (-not $r) { return @{ Why = 'silent' } }
        # The new laptop has to prove that it knows the code too.
        if ([string]$r.Ok -ne '1' -or [string]$r.Proof -cne (Get-PairMac $key "new $($r.Box)")) { return @{ Why = 'wrong' } }
        $box = [byte[]](0..31 | ForEach-Object { [Convert]::ToByte(([string]$r.Box).Substring(2 * $_, 2), 16) })
        return @{ Why = ''; Secret = [System.Text.Encoding]::ASCII.GetString((Protect-PairSecret $key $box)).Trim() }
    } finally { $u.Close() }
}

function Get-PairAdvice($Result) {
    switch ($Result.Why) {
        'wrong' { return 'That code did not match. Look at the new laptop again: the code changes after a few wrong tries.' }
        'off'   { return 'The new laptop stopped pairing after too many wrong codes. Close its window, run START there again, and use the new code.' }
        'name'  { return "The laptop at that address is called $($Result.Name). Type that name if it is the right one." }
        default { return 'The new laptop did not answer the pairing. Check that its window shows a 4-number code, and that both laptops run the same version of this program.' }
    }
}

function Read-NewName {
    $found = Select-Nearby
    if ($found) { return $found }
    # The new laptop shows its name next to the pairing code.
    while ($true) {
        $a = (Read-Host 'Computer name shown on the new laptop').Trim()
        if ($a -match '^[A-Za-z0-9-]{1,63}$' -and $a -ne $env:COMPUTERNAME) { return $a }
        Say 'Type the name exactly as the new laptop shows it, for example LAPTOP-ABC123.' 'Yellow'
    }
}

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    return ('{0:N1} MB' -f ($Bytes / 1MB))
}

function Set-KeepAwake([bool]$On) {
    if (-not ('LaptopTransfer.Power' -as [type])) {
        Add-Type -Namespace LaptopTransfer -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);'
    }
    # ES_CONTINUOUS = 2147483648, ES_SYSTEM_REQUIRED = 1
    $flags = [uint32]2147483648
    if ($On) { $flags = [uint32]2147483649 }
    [void][LaptopTransfer.Power]::SetThreadExecutionState($flags)
}

function ConvertTo-TransferPassword([string]$Code) {
    # Case and dashes in the typed code do not matter.
    return 'Xf-' + ($Code.ToLower() -replace '[^a-z0-9]', '')
}

function Get-KnownFolders {
    # Real locations, so folders redirected into OneDrive or another drive work.
    $result = [ordered]@{}
    $result['Desktop']   = [Environment]::GetFolderPath('Desktop')
    $result['Documents'] = [Environment]::GetFolderPath('MyDocuments')
    $result['Pictures']  = [Environment]::GetFolderPath('MyPictures')
    $result['Music']     = [Environment]::GetFolderPath('MyMusic')
    $result['Videos']    = [Environment]::GetFolderPath('MyVideos')
    $downloads = $null
    try { $downloads = (New-Object -ComObject Shell.Application).Namespace('shell:Downloads').Self.Path } catch { }
    if (-not $downloads) { $downloads = Join-Path $env:USERPROFILE 'Downloads' }
    $result['Downloads'] = $downloads
    return $result
}

function Get-OneDriveRoot {
    $p = $null
    try { $p = (Get-ItemProperty 'HKCU:\Software\Microsoft\OneDrive\Accounts\Personal' -ErrorAction Stop).UserFolder } catch { }
    if ($p -and (Test-Path -LiteralPath $p)) { return $p.TrimEnd('\') }
    return $null
}

function Get-MySid { return [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value }

function Test-Smb([string]$Address) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $wait = $client.BeginConnect($Address, 445, $null, $null)
        if (-not $wait.AsyncWaitHandle.WaitOne(3000)) { return $false }
        $client.EndConnect($wait)
        return $true
    } catch { return $false } finally { $client.Close() }
}

# ---------- live progress and the dashboard ----------

$FastLink = 30MB          # per second: a cable or very good Wi-Fi
$SlowLink = 10MB          # per second: below this, say so before starting
$LargeFile = [int64]64MB
$script:LinkRate = [double]0      # 0 = not measured
$script:LinkResume = $false

$script:Dash = @{ Urls = @(); Token = ''; Online = $false; LastId = $null; Next = [DateTime]::MinValue; Role = ''; Mode = ''
                  Session = ''; State = 'setup'; Command = ''; Specs = $null; Events = (New-Object System.Collections.ArrayList)
                  Sending = $null; Fails = 0; Patience = 20 }
$script:Prog = @{ DoneBytes = [int64]0; TotalBytes = [int64]0; DoneFiles = [int64]0; TotalFiles = [int64]0
                  Rate = [double]0; Folder = ''; Pass = 0; FreeBytes = [int64]0 }

function Get-Specs {
    # No serial numbers or account names. Each lookup may fail without losing the others.
    $r = [ordered]@{ Name = $env:COMPUTERNAME }
    try { $c = Get-CimInstance Win32_ComputerSystem; $r.Model = "$($c.Manufacturer) $($c.Model)".Trim(); $r.MemoryBytes = [int64]$c.TotalPhysicalMemory } catch { }
    try { $o = Get-CimInstance Win32_OperatingSystem; $r.Windows = "$($o.Caption) (build $($o.BuildNumber))" } catch { }
    try { $u = @(Get-CimInstance Win32_Processor)[0]; $r.Processor = "$($u.Name)".Trim(); $r.Cores = [int]$u.NumberOfCores } catch { }
    try { $d = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$env:SystemDrive'"; $r.DiskBytes = [int64]$d.Size; $r.DiskFreeBytes = [int64]$d.FreeSpace } catch { }
    try { $r.Disk = (@(Get-PhysicalDisk | ForEach-Object { "$($_.FriendlyName) ($($_.MediaType))" }) -join ', ') } catch { }
    try { $r.Network = (@(Get-NetAdapter -Physical | Where-Object { $_.Status -eq 'Up' } | ForEach-Object { "$($_.InterfaceDescription), $($_.LinkSpeed)" }) -join '; ') } catch { }
    try { $b = @(Get-CimInstance Win32_Battery)[0]; if ($b) { $r.Battery = "$($b.EstimatedChargeRemaining)%" } } catch { }
    return $r
}

function Connect-Dashboard([string]$Role) {
    if (-not (Test-Path -LiteralPath $DashFile)) { return }
    try {
        $cfg = Get-Content -LiteralPath $DashFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:Dash.Urls = @($cfg.Urls)
        $script:Dash.Token = [string]$cfg.Token
        [System.Net.ServicePointManager]::Expect100Continue = $false      # saves a round trip on every report
        # Skip proxy detection, which can stall for seconds on a home network.
        [System.Net.WebRequest]::DefaultWebProxy = New-Object System.Net.WebProxy
        $script:Dash.Role = $Role
        $script:Dash.Mode = 'Files'
        if ($AppsOnly) { $script:Dash.Mode = 'Apps' }
        if ($SettingsOnly) { $script:Dash.Mode = 'Settings' }
        if ($Role -eq 'old') { $script:Dash.Session = [guid]::NewGuid().ToString('N') }
        $script:Dash.Specs = Get-Specs
        Send-Report -State 'setup'
        if ($script:Dash.Online) { Say 'Connected to the dashboard.' 'Green' }
        else { Say 'The dashboard is not answering. Carrying on without it; it can join later.' 'Yellow' }
    } catch { Say "Dashboard is off: $($_.Exception.Message)" 'Yellow' }
}

function Read-Reply($Reply, [string]$Url, [int]$Count) {
    $d = $script:Dash
    $d.Online = $true
    $d.Fails = 0
    if ($Count -gt 0) { $d.Events.RemoveRange(0, [Math]::Min($Count, $d.Events.Count)) }
    $d.Urls = @($Url) + @($d.Urls | Where-Object { $_ -ne $Url })
    $d.Next = [DateTime]::UtcNow.AddSeconds(2)
    if ($null -ne $d.LastId -and [int64]$Reply.Id -gt $d.LastId -and @('start', 'pause', 'resume', 'stop') -contains $Reply.Command) {
        $d.Command = [string]$Reply.Command
    }
    $d.LastId = [int64]$Reply.Id
}

function Complete-Report([int]$Wait) {
    # Picks up the answer to a report sent in the background. Returns whether none is under way any more.
    $d = $script:Dash
    $s = $d.Sending
    if (-not $s) { return $true }
    if ($Wait -gt 0) { try { [void]$s.Task.Wait($Wait) } catch { } }
    if (-not $s.Task.IsCompleted) {
        if ($Wait -le 0 -and ([DateTime]::UtcNow - $s.At).TotalSeconds -lt $d.Patience) { return $false }
        $s.Client.CancelAsync()
    }
    $d.Sending = $null
    $ok = $false
    if ("$($s.Task.Status)" -eq 'RanToCompletion') {
        try { Read-Reply ([System.Text.Encoding]::UTF8.GetString($s.Task.Result) | ConvertFrom-Json) $s.Url $s.Count; $ok = $true } catch { }
    }
    $s.Client.Dispose()
    if (-not $ok -and $Wait -le 0) {
        # Try the other address next. When none answers, leave it for a while.
        $d.Urls = @($d.Urls | Where-Object { $_ -ne $s.Url }) + @($s.Url)
        $d.Fails++
        if ($d.Fails -ge $d.Urls.Count) { $d.Fails = 0; $d.Online = $false; $d.Next = [DateTime]::UtcNow.AddSeconds(15) }
    }
    return $true
}

function Send-Report {
    # Never throws. Routine reports go out in the background, so a busy network cannot hold up the copy or the
    # buttons. A change of state or a note is sent at once and waits a few seconds for the answer.
    param([string]$State, [string]$Note)
    $d = $script:Dash
    $now = [DateTime]::UtcNow
    $force = [bool]($State -or $Note)
    if ($State) { $d.State = $State }
    if ($d.Urls.Count -eq 0) { return }
    if ($Note -and $d.Events.Count -lt 200) { [void]$d.Events.Add(@{ At = $now.ToString('o'); Text = $Note }) }
    if ($force) { [void](Complete-Report 4000) } elseif (-not (Complete-Report 0)) { return }
    if ($now -lt $d.Next -and -not ($force -and $d.Online)) { return }
    $body = @{ Token = $d.Token; Role = $d.Role; Mode = $d.Mode; Session = $d.Session; State = $d.State
               Progress = $script:Prog; Specs = $d.Specs; Events = @($d.Events) }
    $json = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $body -Depth 5 -Compress))
    $count = $d.Events.Count
    if (-not $force) {
        $client = $null
        try {
            $url = @($d.Urls)[0]
            $client = New-Object System.Net.WebClient
            $client.Proxy = $null
            $client.Headers['Content-Type'] = 'application/json'
            $d.Sending = @{ Client = $client; Url = $url; Count = $count; At = $now; Task = $client.UploadDataTaskAsync([Uri]"$url/api/report", 'POST', $json) }
        } catch { if ($client) { $client.Dispose() }; $d.Sending = $null; $d.Next = $now.AddSeconds(15) }
        return
    }
    foreach ($url in @($d.Urls)) {
        try {
            $r = Invoke-RestMethod -Uri "$url/api/report" -Method Post -Body $json -ContentType 'application/json' -TimeoutSec 8
            Read-Reply $r $url $count
            return
        } catch { }
    }
    $d.Online = $false
    $d.Next = [DateTime]::UtcNow.AddSeconds(15)
}

function Get-KeyCommand {
    try {
        if ([Console]::IsInputRedirected -or -not [Console]::KeyAvailable) { return '' }
        switch ([string][Console]::ReadKey($true).KeyChar) {
            's' { return 'start' }
            'p' { return 'pause' }
            'r' { return 'resume' }
            'q' { return 'stop' }
        }
    } catch { }
    return ''
}

function Receive-Command {
    Send-Report
    $c = Get-KeyCommand
    if (-not $c) { $c = $script:Dash.Command }
    $script:Dash.Command = ''
    return $c
}

function Wait-ForStart {
    if (-not $script:Dash.Online) { return (Ask-YesNo 'Start copying?') }
    Say 'Ready. Press Start on the dashboard, or S here. Q cancels.' 'Green'
    Send-Report -State 'ready'
    while ($true) {
        $c = Receive-Command
        if ($c -eq 'start') { return $true }
        if ($c -eq 'stop') { return $false }
        Start-Sleep -Milliseconds 500
    }
}

function Get-SendingInterface([string]$Address) {
    # The network card that carries traffic to the new laptop, for measuring real throughput.
    $udp = New-Object System.Net.Sockets.UdpClient
    try {
        $udp.Connect($Address, 445)
        $local = $udp.Client.LocalEndPoint.Address.ToString()
        foreach ($n in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            foreach ($a in $n.GetIPProperties().UnicastAddresses) { if ($a.Address.ToString() -eq $local) { return $n } }
        }
    } catch { } finally { $udp.Close() }
    return $null
}

function Update-Rate($Meter, [int64]$DoneBytes) {
    # Average of the last 10 seconds. Uses the network card's counter, or copied bytes without one.
    $value = $DoneBytes
    if ($Meter.Nic) { try { $value = [int64]$Meter.Nic.GetIPv4Statistics().BytesSent } catch { $Meter.Nic = $null; $Meter.Points.Clear() } }
    $now = [DateTime]::UtcNow
    [void]$Meter.Points.Add(@($now, $value))
    while ($Meter.Points.Count -gt 2 -and ($now - $Meter.Points[0][0]).TotalSeconds -gt 10) { $Meter.Points.RemoveAt(0) }
    $seconds = ($now - $Meter.Points[0][0]).TotalSeconds
    if ($seconds -lt 0.5) { return }
    $script:Prog.Rate = [Math]::Max([double]0, ($value - $Meter.Points[0][1]) / $seconds)
}

function Update-Totals($Jobs) {
    $b = [int64]0; $f = [int64]0
    foreach ($j in $Jobs) { $b += $j.DoneBytes; $f += $j.DoneFiles }
    $script:Prog.DoneBytes = $b
    $script:Prog.DoneFiles = $f
}

function Set-JobPending($Job, $Pending) {
    $Job.DoneBytes = [Math]::Max([int64]0, $Job.Bytes - $Pending.Bytes)
    $Job.DoneFiles = [Math]::Max([int64]0, $Job.Files - $Pending.Files)
}

function Show-Progress {
    $p = $script:Prog
    $line = "  $(Format-Size $p.DoneBytes) of $(Format-Size $p.TotalBytes)"
    if ($p.TotalBytes -gt 0) { $line += ' ({0:N0}%)' -f (100 * $p.DoneBytes / $p.TotalBytes) }
    $line += "   $(Format-Size $p.Rate)/s"
    if ($p.Rate -gt 100KB) {
        $left = [TimeSpan]::FromSeconds(($p.TotalBytes - $p.DoneBytes) / $p.Rate)
        if ($left.TotalHours -ge 1) { $line += '   about {0:N1} hours left' -f $left.TotalHours }
        else { $line += '   about {0} min left' -f [Math]::Ceiling($left.TotalMinutes) }
    }
    Write-Host ("`r" + ($line + '   P pause, Q stop').PadRight(100)) -NoNewline
}

function Start-Robocopy([string[]]$CopyArgs) {
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = 'robocopy.exe'
    $info.Arguments = (@($CopyArgs | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' ')
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    return [System.Diagnostics.Process]::Start($info)
}

function Measure-Link([string]$Root) {
    # Sends a real 16 MB file with made-up content and compares it byte for byte. Then sends it again in
    # robocopy's resume mode, which is much slower on some connections, to see whether it is worth using here.
    $bytes = New-Object byte[] (16MB)
    (New-Object Random).NextBytes($bytes)
    $id = [guid]::NewGuid().ToString('N')
    $from = Join-Path $env:TEMP "link-test-$id"
    $to = Join-Path $Root "_link-test-$id"
    try {
        [void](New-Item -ItemType Directory -Path $from, $to)
        [System.IO.File]::WriteAllBytes((Join-Path $from 'test.tmp'), $bytes)
        $w = [System.Diagnostics.Stopwatch]::StartNew()
        Copy-Item -LiteralPath (Join-Path $from 'test.tmp') -Destination (Join-Path $to 'test.tmp') -Force
        $rate = $bytes.Length / [Math]::Max($w.Elapsed.TotalSeconds, 0.001)
        $same = (Get-FileHash -LiteralPath (Join-Path $from 'test.tmp')).Hash -eq (Get-FileHash -LiteralPath (Join-Path $to 'test.tmp')).Hash
        $resume = $false
        if ($same -and $rate -lt $FastLink) {
            try {
                Remove-Item -LiteralPath (Join-Path $to 'test.tmp') -Force
                $w.Restart()
                & robocopy.exe $from $to 'test.tmp' /Z /R:0 /W:0 /NP /NFL /NDL /NJH /NJS | Out-Null
                $code = $LASTEXITCODE
                $resume = $code -lt 8 -and ($bytes.Length / [Math]::Max($w.Elapsed.TotalSeconds, 0.001)) -ge 0.7 * $rate
            } catch { }
        }
        return [pscustomobject]@{ Rate = [double]$rate; Same = $same; Resume = $resume }
    } finally { Remove-Item -LiteralPath $from, $to -Recurse -Force -ErrorAction SilentlyContinue }
}

function Format-Duration([double]$Seconds) {
    if ($Seconds -ge 5400) { return ('{0:N1} hours' -f ($Seconds / 3600)) }
    if ($Seconds -ge 90) { return ('{0:N0} minutes' -f [Math]::Ceiling($Seconds / 60)) }
    return 'a minute or two'
}

function Get-CopySteps($Job) {
    # How robocopy is run for one folder. A fast connection takes 16 files at once. A slow one is only made
    # slower by that, so there large files go few at a time, after the small ones, and can resume if interrupted.
    $rate = [double]$script:LinkRate
    if ($rate -ge $FastLink) { return , @('/MT:16') }
    $small = 8; $large = 2
    if ($rate -ge $SlowLink) { $small = 16; $large = 4 }
    $steps = @(, @("/MAX:$($LargeFile - 1)", "/MT:$small"))
    # Nothing large can be waiting if the whole folder is smaller than one large file. Later passes always look.
    $counted = -not ($Job.PSObject.Properties['Found'] -and $Job.Found -lt 0)
    if ($counted -and $Job.Bytes -lt $LargeFile -and $script:Prog.Pass -le 1) { return $steps }
    $last = @("/MIN:$LargeFile", "/MT:$large")
    if ($script:LinkResume) { $last += '/Z' }
    return $steps + , $last
}

function Invoke-MonitoredCopy($Job, $AllJobs, [string]$Dest, $Meter) {
    # Pause and Stop end robocopy; it skips finished files when it starts again.
    $base = Get-SendArgs $Job $AllJobs $Dest
    $script:Prog.Folder = $Job.Src
    $steps = @(Get-CopySteps $Job)
    $at = 0
    while ($at -lt $steps.Count) {
        $startBytes = $Job.DoneBytes
        $startFiles = $Job.DoneFiles
        $script:LogNumber++
        $log = Join-Path $LogDir ('{0}-{1:000}.log' -f $script:LogStamp, $script:LogNumber)
        $proc = Start-Robocopy ($base + $steps[$at] + @('/XA:O', '/R:3', '/W:5', '/NP', '/NDL', '/NJH', '/BYTES', "/UNILOG:$log"))
        $reader = $null
        $rest = ''
        $logBytes = [int64]0
        $logFiles = [int64]0
        $command = ''
        try {
            while (-not $proc.HasExited) {
                Start-Sleep -Milliseconds 500
                try {
                    if (-not $reader -and (Test-Path -LiteralPath $log)) {
                        $stream = New-Object System.IO.FileStream($log, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]'ReadWrite,Delete')
                        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::Unicode)
                    }
                    if ($reader) {
                        $rest += $reader.ReadToEnd()
                        $cut = $rest.LastIndexOf("`n")
                        if ($cut -ge 0) {
                            # File lines are: tab, status, tabs, size in bytes, tab, name.
                            foreach ($m in [regex]::Matches($rest.Substring(0, $cut), '(?m)\t[ ]*(\d+)\t[^\t\r\n]+\r?$')) {
                                $logBytes += [int64]$m.Groups[1].Value
                                $logFiles++
                            }
                            $rest = $rest.Substring($cut + 1)
                        }
                    }
                } catch { }
                $written = [int64]0
                try { $written = [int64](Get-CimInstance Win32_Process -Filter "ProcessId=$($proc.Id)").WriteTransferCount } catch { }
                # Bytes written shows progress inside a large file; the log is the fallback.
                $live = $logBytes
                if ($written -gt 0 -and $written -ge $logBytes / 2) { $live = $written }
                $Job.DoneBytes = [Math]::Min($Job.Bytes, $startBytes + $live)
                $Job.DoneFiles = [Math]::Min($Job.Files, $startFiles + $logFiles)
                Update-Totals $AllJobs
                Update-Rate $Meter $script:Prog.DoneBytes
                Show-Progress
                $command = Receive-Command
                if ($command -eq 'pause' -or $command -eq 'stop') { break }
            }
        } finally {
            # Also reached on Ctrl+C, so robocopy never keeps running unseen.
            if (-not $proc.HasExited) { try { $proc.Kill(); $proc.WaitForExit() } catch { } }
            if ($reader) { $reader.Dispose() }
            Write-Host ''
        }
        if ($command -ne 'pause' -and $command -ne 'stop') { $at++; continue }
        $script:Prog.Rate = [double]0
        $Meter.Points.Clear()
        if ($command -eq 'stop') { return $false }
        Say 'Paused. Press R to resume or Q to stop, here or on the dashboard.' 'Yellow'
        Send-Report -State 'paused'
        while ($command -ne 'resume') {
            Start-Sleep -Milliseconds 500
            $command = Receive-Command
            if ($command -eq 'stop') { return $false }
        }
        Say 'Resuming...' 'Green'
        Send-Report -State 'copying'
        try { Set-JobPending $Job (Measure-Pending ($base + '/XA:O')) } catch { }
        Update-Totals $AllJobs
    }
    $Job.DoneBytes = $Job.Bytes
    $Job.DoneFiles = $Job.Files
    Update-Totals $AllJobs
    return $true
}

# ---------- OLD laptop: send ----------

function Get-CopyJobs {
    $jobs = New-Object System.Collections.ArrayList
    $seen = @{}
    $add = {
        param($Src, $Dest, $IsRoot)
        if (-not $Src -or -not (Test-Path -LiteralPath $Src)) { return }
        $key = $Src.TrimEnd('\').ToLower()
        if ($seen.ContainsKey($key)) { return }
        $seen[$key] = $true
        [void]$jobs.Add([pscustomobject]@{ Src = $Src; Dest = $Dest; IsRoot = [bool]$IsRoot
            Bytes = [int64]0; Files = [int64]0; DoneBytes = [int64]0; DoneFiles = [int64]0 })
    }

    $known = Get-KnownFolders
    foreach ($n in $known.Keys) { & $add $known[$n] "Known\$n" $false }
    & $add (Get-OneDriveRoot) 'OneDrive' $false
    foreach ($d in @(Get-ChildItem -LiteralPath $env:USERPROFILE -Directory -Force -Filter 'OneDrive - *' -ErrorAction SilentlyContinue)) {
        & $add $d.FullName ('Other\' + $d.Name) $false
    }
    & $add $env:USERPROFILE 'Profile' $false

    Say ''
    Say 'Your user folder is always included. Checking for anything stored elsewhere...' 'Cyan'
    $skip = @('Windows', 'Windows.old', 'Program Files', 'Program Files (x86)', 'ProgramData', 'Users', 'PerfLogs',
              'Recovery', 'System Volume Information', 'Documents and Settings', 'Config.Msi', 'MSOCache',
              'Intel', 'AMD', 'NVIDIA', 'Drivers', 'SWSetup', 'OneDriveTemp', 'inetpub', 'PasswordExport')
    foreach ($d in @(Get-ChildItem -LiteralPath "$env:SystemDrive\" -Directory -ErrorAction SilentlyContinue)) {
        if ($skip -contains $d.Name -or $d.Name.StartsWith('$') -or $d.Name -like 'FromOldLaptop*') { continue }
        if (Ask-YesNo "  Also copy $($d.FullName) ?") { & $add $d.FullName ('Other\C\' + $d.Name) $false }
    }
    foreach ($disk in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3')) {
        if ($disk.DeviceID -eq $env:SystemDrive -or -not $disk.Size) { continue }
        $used = Format-Size ($disk.Size - $disk.FreeSpace)
        if (Ask-YesNo "  Also copy all of drive $($disk.DeviceID) '$($disk.VolumeName)' ($used used) ?") {
            & $add ($disk.DeviceID + '\') ('Other\' + $disk.DeviceID.Substring(0, 1)) $true
        }
    }
    return $jobs.ToArray()
}

function Get-SendArgs($Job, $AllJobs, [string]$Dest) {
    $xd = @()
    $prefix = $Job.Src.TrimEnd('\').ToLower() + '\'
    # Anything that is its own job must not be copied twice.
    foreach ($other in $AllJobs) {
        if ($other.Src -ne $Job.Src -and $other.Src.ToLower().StartsWith($prefix)) { $xd += $other.Src }
    }
    if ($Job.Dest -eq 'Profile') { $xd += (Join-Path $Job.Src 'AppData') }
    if ($Job.IsRoot) {
        $xd += ($Job.Src + '$RECYCLE.BIN')
        $xd += ($Job.Src + 'System Volume Information')
    }
    # A drive root is hidden+system, so its attributes must not be copied to the target folder.
    $dcopy = '/DCOPY:DAT'
    if ($Job.IsRoot) { $dcopy = '/DCOPY:DT' }
    $a = @($Job.Src, $Dest, '/E', '/COPY:DAT', $dcopy, '/XJ')
    $a += @('/XF', 'NTUSER.*', 'desktop.ini', 'Thumbs.db')
    if ($xd.Count -gt 0) { $a += '/XD'; $a += $xd }
    return $a
}

function Measure-Pending([string[]]$BaseArgs) {
    # Dry run: how many files and bytes still need copying. Works in any display language.
    $out = & robocopy.exe @BaseArgs /L /R:0 /W:0 /NFL /NDL /NJH /BYTES
    if ($LASTEXITCODE -ge 16) { throw "Could not compare folders: $($out -join ' ')" }
    $rows = @()
    foreach ($line in $out) {
        if ($line -match ':\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s*$') {
            $rows += , @([int64]$Matches[2], [int64]$Matches[5])
        }
    }
    if ($rows.Count -lt 3) { throw 'Could not read the robocopy summary.' }
    return [pscustomobject]@{ Files = $rows[1][0] + $rows[1][1]; Bytes = $rows[2][0]; DirsFailed = $rows[0][1] }
}

function Measure-Folder($Job, $AllJobs, [string]$Dest) {
    # What is in the folder, not only what is missing on the new laptop. Found is -1 if it could not be counted.
    $m = Measure-Pending ((Get-SendArgs $Job $AllJobs $Dest) + '/XA:O')
    $found = [int64]-1; $cloud = [int64]0; $already = [int64]0
    try {
        # Compared with a folder that does not exist, every file counts. A dry run never creates it.
        $all = Get-SendArgs $Job $AllJobs "$env:SystemDrive\LaptopTransfer-does-not-exist"
        $cloud = (Measure-Pending ($all + '/IA:O')).Files
        $found = (Measure-Pending $all).Files
        $already = [Math]::Max([int64]0, $found - $cloud - $m.Files)
    } catch { $found = [int64]-1; $cloud = [int64]0 }
    return [pscustomobject]@{ Files = $m.Files; Bytes = $m.Bytes; Found = $found; Already = $already; Cloud = $cloud }
}

function Format-Counts($m) {
    $left = "$($m.Files) left to copy ($(Format-Size $m.Bytes))"
    if ($m.Found -lt 0) { return $left }
    if ($m.Found -eq 0) { return 'no files in this folder' }
    $text = "$($m.Found) found, $($m.Already) already copied, $left"
    if ($m.Cloud -gt 0) { $text += ", $($m.Cloud) only in the cloud" }
    return $text
}

function Select-Nearby {
    # Offers the new laptops that answer. Returns nothing if there are none, or the right one is not among them.
    Say 'Looking for the new laptop...' 'Cyan'
    $end = (Get-Date).AddSeconds(8)
    try {
        while ((Get-Date) -lt $end) {
            Search-Nearby
            if (@($script:Nearby.Values | Where-Object { $_.Kind -eq $FindKind }).Count -and (Get-Date).AddSeconds(3) -lt $end) { $end = (Get-Date).AddSeconds(3) }
            Start-Sleep -Milliseconds 200
        }
        $all = @($script:Nearby.Values | Sort-Object { $_.Name })
    } finally { Close-Finder }
    foreach ($n in $all) {
        if ($n.Kind -eq $FindKind) { if (Ask-YesNo "Found $($n.Name) at $($n.Address). Is that the new laptop?") { return $n.Name } }
        else { Say "$($n.Name) is running a different version or step. Run the same one on both laptops." 'Yellow' }
    }
    Say 'Nothing else answered. Type its name instead.'
}

function Find-NewLaptop {
    foreach ($name in @($NewName, "$NewName.local")) {
        try {
            foreach ($ip in [System.Net.Dns]::GetHostAddresses($name)) {
                if ($ip.AddressFamily -eq 'InterNetwork' -and (Test-Smb $ip.ToString())) { return $ip.ToString() }
            }
        } catch { }
    }
    $ip = Find-ByName $NewName
    if ($ip -and (Test-Smb $ip)) { return $ip }
    Say "Could not reach $NewName by name." 'Yellow'
    Say 'Check that START is running there and is showing a pairing code.' 'Yellow'
    while ($true) {
        $ip = (Read-Host 'Type the IP address shown on the new laptop').Trim()
        if ($ip -and (Test-Smb $ip)) { return $ip }
        Say 'No answer at that address. Are both on the same Wi-Fi (not a guest network), with any VPN off?' 'Yellow'
    }
}

function Connect-Share([string]$Address, [string]$Password) {
    $root = "\\$Address\$ShareName"
    Get-SmbMapping -ErrorAction SilentlyContinue | Where-Object { $_.RemotePath -eq $root } |
        Remove-SmbMapping -Force -ErrorAction SilentlyContinue
    [void](New-SmbMapping -RemotePath $root -UserName "$NewName\$TempUser" -Password $Password -Persistent $false)
    if (-not (Test-Path -LiteralPath "$root\_info.json")) { throw 'Connected, but the transfer folder is not readable.' }
    return $root
}

function Connect-NewLaptop {
    if (-not $NewName) { $script:NewName = Read-NewName }
    $address = Find-NewLaptop
    Say "Found the new laptop at $address" 'Green'

    $root = $null
    $password = $null
    while (-not $root) {
        $code = (Read-Host 'Pairing code, the 4 numbers shown on the new laptop') -replace '\s', ''
        if ($code -notmatch '\A[0-9]{4}\z') { Say 'The code is 4 numbers.' 'Yellow'; continue }
        $pair = Invoke-Pairing $address $NewName $code
        if ($pair.Why) {
            Say (Get-PairAdvice $pair) 'Yellow'
            if ($pair.Why -eq 'name') { $script:NewName = Read-NewName; $address = Find-NewLaptop }
            continue
        }
        $password = ConvertTo-TransferPassword $pair.Secret
        try { $root = Connect-Share $address $password }
        catch { Say "Could not connect: $($_.Exception.Message)" 'Yellow'; Say 'The code was right, but the connection was refused. Try again, or run START again on both laptops.' }
    }
    return [pscustomobject]@{ Root = $root; Password = $password; Address = $address }
}

# ---------- OLD laptop: list of apps with download links ----------

function Get-SafeUrl([string]$Url) {
    $u = $null
    if ([Uri]::TryCreate($Url.Trim(), [UriKind]::Absolute, [ref]$u) -and ($u.Scheme -eq 'http' -or $u.Scheme -eq 'https')) { return $u.AbsoluteUri }
    return ''
}

function Get-NameKey([string]$Name) {
    # "7-Zip 23.01 (x64)" and "7-Zip" compare as equal; different products do not.
    $k = $Name.ToLower() -replace '\([^)]*\)', ' ' -replace '\b(x64|x86|64-bit|32-bit)\b', ' ' -replace '\bv?\d+(\.\d+)+\b', ' '
    return $k -replace '[^\p{L}\p{Nd}+#]', ''
}

function Get-WingetApps {
    # winget knows the official download address of common programs.
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) { return }
    $file = Join-Path $env:TEMP 'laptop-winget-export.json'
    Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    & winget.exe export --source winget --output $file | Out-Null
    if (-not (Test-Path -LiteralPath $file)) { return }
    $ids = @((Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json).Sources |
        ForEach-Object { $_.Packages } | ForEach-Object { $_.PackageIdentifier } | Where-Object { $_ } | Sort-Object -Unique)
    Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    $i = 0
    foreach ($id in $ids) {
        $i++
        Say "  Looking up $i of $($ids.Count): $id"
        $out = @(& winget.exe show --id $id --exact --source winget)
        $name = $id; $site = ''; $download = ''
        foreach ($line in $out) {
            if ($line -match ('\s(\S.*?) \[' + [regex]::Escape($id) + '\]\s*$')) { $name = $Matches[1] }
            elseif ($line -match '^\s*Homepage:\s*(\S+)') { $site = Get-SafeUrl $Matches[1] }
            elseif ($line -match '^\s*Installer Url:\s*(\S+)') { $download = Get-SafeUrl $Matches[1] }
        }
        [pscustomobject]@{ Name = $name; Download = $download; Site = $site }
    }
}

function Get-AppList {
    $apps = New-Object System.Collections.ArrayList
    $winget = @{}
    try { foreach ($w in @(Get-WingetApps)) { if ($w) { $winget[(Get-NameKey $w.Name)] = $w } } }
    catch { Say "winget lookup failed, using other links: $($_.Exception.Message)" 'Yellow' }

    $keys = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
    $seen = @{}
    foreach ($r in @(Get-ItemProperty $keys -ErrorAction SilentlyContinue)) {
        $name = [string]$r.DisplayName
        if (-not $name -or $r.SystemComponent -eq 1 -or $r.ParentKeyName -or $name -match '\bKB\d{6,}') { continue }
        if ($seen.ContainsKey($name)) { continue }
        $seen[$name] = $true
        $site = ''
        foreach ($u in @($r.URLInfoAbout, $r.URLUpdateInfo, $r.HelpLink)) { if ($u -and -not $site) { $site = Get-SafeUrl $u } }
        $download = ''
        $key = Get-NameKey $name
        if ($winget.ContainsKey($key)) {
            $download = $winget[$key].Download
            if ($winget[$key].Site) { $site = $winget[$key].Site }
            $winget[$key] | Add-Member -NotePropertyName Used -NotePropertyValue $true -Force
        }
        $group = 'Programs'
        if ($name -match 'Redistributable|\bRuntime\b|\bDriver|WebView2|Update Health|\.NET (Host|Framework)') { $group = 'Components' }
        [void]$apps.Add([pscustomobject]@{ Name = $name; Version = [string]$r.DisplayVersion; Publisher = [string]$r.Publisher; Download = $download; Site = $site; Store = ''; Group = $group })
    }
    # Anything winget found under a different name is listed too, rather than dropped.
    foreach ($w in $winget.Values) {
        if ($w.PSObject.Properties['Used']) { continue }
        $group = 'Programs'
        if ($w.Name -match 'Redistributable|\bRuntime\b|\bDriver|WebView2') { $group = 'Components' }
        [void]$apps.Add([pscustomobject]@{ Name = $w.Name; Version = ''; Publisher = ''; Download = $w.Download; Site = $w.Site; Store = ''; Group = $group })
    }
    try {
        $titles = @{}
        foreach ($a in @(Get-StartApps)) { $titles[($a.AppID -split '!')[0]] = $a.Name }
        foreach ($p in @(Get-AppxPackage | Where-Object { "$($_.SignatureKind)" -eq 'Store' -and -not $_.IsFramework })) {
            if (-not $titles.ContainsKey($p.PackageFamilyName)) { continue }
            $group = 'Store'
            if ($p.Name -like 'Microsoft*') { $group = 'Microsoft' }
            [void]$apps.Add([pscustomobject]@{ Name = $titles[$p.PackageFamilyName]; Version = "$($p.Version)"; Publisher = ''; Download = ''; Site = ''
                Store = 'ms-windows-store://pdp/?PFN=' + [Uri]::EscapeDataString($p.PackageFamilyName); Group = $group })
        }
    } catch { Say "Could not list Microsoft Store apps: $($_.Exception.Message)" 'Yellow' }
    return $apps.ToArray()
}

function ConvertTo-AppPage($Apps) {
    $enc = { param($t) [System.Net.WebUtility]::HtmlEncode([string]$t) }
    $h = New-Object System.Text.StringBuilder
    [void]$h.Append('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Apps from old laptop</title><style>' +
        'body{font:16px/1.5 "Segoe UI",sans-serif;max-width:960px;margin:32px auto;padding:0 16px;color:#1b1b1b}' +
        'table{width:100%;border-collapse:collapse}td,th{text-align:left;padding:8px;border-bottom:1px solid #ddd;vertical-align:top}' +
        'small{color:#595959}a{margin-right:16px}h2{margin-top:32px}</style></head><body><h1>Apps from old laptop</h1>' +
        '<p><b>Download</b> is the installer address from Microsoft''s winget catalog. <b>Website</b> is the maker''s site. ' +
        '<b>Store</b> opens the Microsoft Store. <b>Search</b> is a web search: check that you are on the maker''s real site before downloading.</p>')
    $groups = [ordered]@{ Programs = 'Programs'; Store = 'Microsoft Store apps'; Microsoft = 'Microsoft apps (many come with Windows)'
                          Components = 'Drivers and components (usually installed automatically)' }
    foreach ($g in $groups.Keys) {
        $rows = @($Apps | Where-Object { $_.Group -eq $g } | Sort-Object Name)
        if ($rows.Count -eq 0) { continue }
        [void]$h.Append("<h2>$($groups[$g]) ($($rows.Count))</h2><table><tr><th>App</th><th>Get it</th></tr>")
        foreach ($a in $rows) {
            $links = ''
            if ($a.Download) { $links += "<a href=""$(& $enc $a.Download)"">Download</a>" }
            if ($a.Site) { $links += "<a href=""$(& $enc $a.Site)"">Website</a>" }
            if ($a.Store) { $links += "<a href=""$(& $enc $a.Store)"">Store</a>" }
            if (-not $a.Download -and -not $a.Store) {
                $q = [Uri]::EscapeDataString("$($a.Name) $($a.Publisher) official download")
                $links += "<a href=""https://www.bing.com/search?q=$q"">Search</a>"
            }
            $info = (@($a.Publisher, $a.Version) | Where-Object { $_ }) -join ', '
            [void]$h.Append("<tr><td>$(& $enc $a.Name)<br><small>$(& $enc $info)</small></td><td>$links</td></tr>")
        }
        [void]$h.Append('</table>')
    }
    [void]$h.Append('</body></html>')
    return $h.ToString()
}

function Send-AppList([string]$Root) {
    Say 'Listing installed apps and finding download links (can take a few minutes)...' 'Cyan'
    $apps = @(Get-AppList)
    if ($apps.Count -eq 0) { throw 'No installed apps were found.' }
    ConvertTo-AppPage $apps | Set-Content -LiteralPath "$Root\$AppListName" -Encoding UTF8
    Say "Sent a list of $($apps.Count) apps." 'Green'
}

# ---------- settings, app preferences and Wi-Fi ----------

function Test-SettingKey([string]$Key) { return (Test-Path -LiteralPath "HKCU:\$Key") }

function Export-SettingKeys([string]$Folder) {
    [void](New-Item -ItemType Directory -Force -Path $Folder)
    foreach ($n in $SettingKeys.Keys) {
        if (-not (Test-SettingKey $SettingKeys[$n])) { continue }
        & reg.exe export "HKCU\$($SettingKeys[$n])" "$Folder\$n.reg" /y | Out-Null
        if ($LASTEXITCODE -ne 0) { Say "  Could not save: $n" 'Yellow' }
    }
}

function Get-WallpaperFile {
    $p = [string](Get-ItemProperty 'HKCU:\Control Panel\Desktop').WallPaper
    if (-not $p) { return $null }
    if (Test-Path -LiteralPath $p) { return $p }
    $p = Join-Path $env:APPDATA 'Microsoft\Windows\Themes\TranscodedWallpaper'
    if (Test-Path -LiteralPath $p) { return $p }
    return $null
}

function Set-Wallpaper([string]$Path) {
    if (-not ('LaptopTransfer.Desktop' -as [type])) {
        Add-Type -Namespace LaptopTransfer -Name Desktop -MemberDefinition '[DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern bool SystemParametersInfo(uint action, uint param, string value, uint flags);'
    }
    # 20 = SPI_SETDESKWALLPAPER, 3 = save it and tell Windows
    if (-not [LaptopTransfer.Desktop]::SystemParametersInfo(20, 0, $Path, 3)) { throw 'Windows did not accept the wallpaper.' }
}

function Send-Settings([string]$Root) {
    $dest = "$Root\Settings"
    [void](New-Item -ItemType Directory -Force -Path $dest)
    Say 'Sending Windows settings...' 'Cyan'
    try { Export-SettingKeys "$dest\Windows" } catch { Say "  Windows settings: $($_.Exception.Message)" 'Yellow' }
    try {
        $w = Get-WallpaperFile
        if ($w) {
            $ext = [System.IO.Path]::GetExtension($w)
            if (-not $ext) { $ext = '.jpg' }
            Copy-Item -LiteralPath $w -Destination "$dest\wallpaper$ext" -Force
        }
    } catch { Say "  Wallpaper: $($_.Exception.Message)" 'Yellow' }

    Say 'Sending app preferences...' 'Cyan'
    foreach ($p in $PreferencePaths) {
        try {
            $src = "$env:USERPROFILE\AppData\$p"
            if (-not (Test-Path -LiteralPath $src)) { continue }
            $to = "$dest\AppData\$p"
            if (Test-Path -LiteralPath $src -PathType Container) {
                & robocopy.exe $src $to /E /COPY:DAT /DCOPY:DAT /XJ /R:1 /W:1 /NP /NFL /NDL /NJH /NJS | Out-Null
                if ($LASTEXITCODE -ge 8) { Say "  Some files could not be read: $p" 'Yellow' }
            } else {
                [void](New-Item -ItemType Directory -Force -Path (Split-Path $to))
                Copy-Item -LiteralPath $src -Destination $to -Force
            }
        } catch { Say "  ${p}: $($_.Exception.Message)" 'Yellow' }
    }

    Say 'Sending saved Wi-Fi networks...' 'Cyan'
    # These files hold readable passwords, so the local copy is always deleted.
    $tmp = Join-Path $env:TEMP ('wifi-' + [guid]::NewGuid().ToString('N'))
    try {
        [void](New-Item -ItemType Directory -Force -Path $tmp)
        & netsh.exe wlan export profile key=clear "folder=$tmp" | Out-Null
        $files = @(Get-ChildItem -LiteralPath $tmp -Filter '*.xml')
        if ($files.Count -gt 0) {
            [void](New-Item -ItemType Directory -Force -Path "$dest\WiFi")
            foreach ($f in $files) { Copy-Item -LiteralPath $f.FullName -Destination "$dest\WiFi" -Force }
        }
        Say "  $($files.Count) Wi-Fi networks sent."
    } catch { Say "  Wi-Fi: $($_.Exception.Message)" 'Yellow' }
    finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

function Install-Settings {
    $from = "$Staging\Settings"
    if (-not (Test-Path -LiteralPath $from)) { return }
    Say ''
    Say 'Settings, app preferences and Wi-Fi networks from the old laptop are ready.' 'Cyan'
    try {
        if (-not (Ask-YesNo 'Apply them to this laptop? (your current Windows settings are backed up first)')) {
            Say "Not applied. Everything except the Wi-Fi passwords stays in $from."
            return
        }
        $keep = Join-Path $env:LOCALAPPDATA 'LaptopTransfer'
        $backup = Join-Path $keep ('settings-backup-{0:yyyyMMdd-HHmmss}' -f (Get-Date))

        $regs = @(Get-ChildItem -LiteralPath "$from\Windows" -Filter '*.reg' -ErrorAction SilentlyContinue)
        if ($regs.Count -gt 0) {
            Export-SettingKeys $backup
            foreach ($n in $SettingKeys.Keys) {
                $file = "$from\Windows\$n.reg"
                if (-not (Test-Path -LiteralPath $file)) { continue }
                & reg.exe import $file | Out-Null
                if ($LASTEXITCODE -eq 0) { Say "  Applied: $n" } else { Say "  Could not apply: $n" 'Yellow' }
            }
        }
        foreach ($w in @(Get-ChildItem -LiteralPath $from -Filter 'wallpaper.*')) {
            try {
                [void](New-Item -ItemType Directory -Force -Path $keep)
                $target = Join-Path $keep $w.Name
                Copy-Item -LiteralPath $w.FullName -Destination $target -Force
                Set-Wallpaper $target
                Say '  Applied: wallpaper'
            } catch { Say "  Could not apply the wallpaper: $($_.Exception.Message)" 'Yellow' }
        }
        foreach ($p in $PreferencePaths) {
            try {
                $src = "$from\AppData\$p"
                $to = "$env:USERPROFILE\AppData\$p"
                if (-not (Test-Path -LiteralPath $src)) { continue }
                if (Test-Path -LiteralPath $src -PathType Container) { Merge-Folder $src $to }
                elseif (Test-Path -LiteralPath $to) { Say "  Kept this laptop's own version of $p" }
                else {
                    [void](New-Item -ItemType Directory -Force -Path (Split-Path $to))
                    Copy-Item -LiteralPath $src -Destination $to
                    Say "  Added: $p"
                }
            } catch { Say "  ${p}: $($_.Exception.Message)" 'Yellow' }
        }
        $added = 0
        foreach ($f in @(Get-ChildItem -LiteralPath "$from\WiFi" -Filter '*.xml' -ErrorAction SilentlyContinue)) {
            try {
                $name = ([xml](Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8)).WLANProfile.name
                & netsh.exe wlan show profile "name=$name" | Out-Null
                if ($LASTEXITCODE -eq 0) { continue }
                & netsh.exe wlan add profile "filename=$($f.FullName)" | Out-Null
                if ($LASTEXITCODE -eq 0) { $added++ } else { Say "  Could not add Wi-Fi network: $name" 'Yellow' }
            } catch { Say "  Wi-Fi: $($_.Exception.Message)" 'Yellow' }
        }
        Say "  $added Wi-Fi networks added."
        Say 'Settings applied. Sign out and back in to see all of them.' 'Green'
        if ($regs.Count -gt 0) { Say "To undo the Windows settings, double-click the files in $backup" }
    } finally {
        # Readable Wi-Fi passwords must not be left on disk, whatever happened above.
        Remove-PrivateFolder "$from\WiFi"
    }
}

# ---------- browser passwords: the browser's own export and import, done by the user ----------

function Send-BrowserPasswords([string]$Root) {
    Say ''
    Say 'BROWSER PASSWORDS' 'Cyan'
    Say 'If your browser already syncs passwords, skip this: signing in on the new laptop is enough.'
    if (-not (Ask-YesNo 'Export browser passwords now?')) { return }
    $folder = Join-Path $env:SystemDrive 'PasswordExport'
    if (Test-Path -LiteralPath $folder) { throw "$folder already exists. Check what is in it, remove it, and run SETTINGS again." }
    try {
        [void](New-Item -ItemType Directory -Path $folder)
        $me = Get-MySid
        & icacls.exe $folder /inheritance:r /grant:r "*S-1-5-32-544:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" "*${me}:(OI)(CI)F" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not protect $folder" }
        Say 'In each browser you use, type the address shown and choose Export passwords (or Download file):'
        Say '  Chrome   chrome://password-manager/settings'
        Say '  Edge     edge://wallet/passwords      (three-dot menu)'
        Say '  Firefox  about:logins                 (three-dot menu)'
        Say 'Windows asks for your PIN or password. In the Save window, put this in front of the file name:'
        Say "  $folder\" 'Green'
        Say 'Use a different file name for each browser, such as chrome.csv and edge.csv.'
        while ($true) {
            [void](Read-Host 'Press Enter when every export is saved')
            $files = @(Get-ChildItem -LiteralPath $folder -Filter '*.csv' -File)
            if ($files.Count -gt 0) { break }
            Say "No .csv file found in $folder" 'Yellow'
            if (-not (Ask-YesNo 'Try again?')) { return }
        }
        [void](New-Item -ItemType Directory -Force -Path "$Root\Passwords")
        foreach ($f in $files) { Copy-Item -LiteralPath $f.FullName -Destination "$Root\Passwords" -Force }
        Say "  $($files.Count) password files sent: $(($files | ForEach-Object { $_.Name }) -join ', ')" 'Green'
        Say 'If you saved an export anywhere else (such as Downloads), delete that copy now.' 'Yellow'
    } finally {
        Remove-PrivateFolder $folder
    }
}

function Remove-PrivateFolder([string]$Folder) {
    Remove-Item -LiteralPath $Folder -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $Folder) { Say "Delete this folder yourself, it holds readable passwords: $Folder" 'Red' }
}

function Import-BrowserPasswords {
    $folder = "$Staging\Passwords"
    if (-not (Test-Path -LiteralPath $folder)) { return }
    try {
        Say ''
        Say 'BROWSER PASSWORDS have arrived. Import them in the matching browser:' 'Cyan'
        Say '  Chrome   chrome://password-manager/settings   Import passwords'
        Say '  Edge     edge://wallet/passwords              three-dot menu, Import passwords'
        Say '  Firefox  about:logins                         three-dot menu, Import from a File'
        Say 'Files to choose:'
        foreach ($f in @(Get-ChildItem -LiteralPath $folder -Filter '*.csv')) { Say "  $($f.FullName)" 'Green' }
        Say 'Check that a few passwords show up in the browser before you answer.'
        while (-not (Ask-YesNo 'Imported? y deletes these readable files')) { Say 'Take your time. The files stay until you answer y or close this window with Ctrl+C.' }
    } finally {
        Remove-PrivateFolder $folder
    }
}

function Invoke-OldLaptopExtra {
    Say 'OLD laptop: no files are copied in this mode, and nothing here is changed.' 'Green'
    Connect-Dashboard 'old'
    $link = Connect-NewLaptop
    try {
        Send-Report -State 'sending'
        if ($AppsOnly) { Send-AppList $link.Root } else {
            Send-Settings $link.Root
            # A problem here must not lose the settings that were already sent.
            try { Send-BrowserPasswords $link.Root } catch { Say "Browser passwords were not sent: $($_.Exception.Message)" 'Yellow' }
        }
        @{ Missing = 0 } | ConvertTo-Json | Set-Content -LiteralPath "$($link.Root)\_done.json" -Encoding UTF8
        Say 'DONE. Continue on the new laptop.' 'Green'
        Send-Report -State 'done'
    } finally {
        Get-SmbMapping -ErrorAction SilentlyContinue | Where-Object { $_.RemotePath -like "*\$ShareName" } |
            Remove-SmbMapping -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-OldLaptop {
    Say 'OLD laptop: this one SENDS. Nothing on it is changed or deleted.' 'Green'
    Say 'Close Outlook, Office, browsers and other open programs first, and stay plugged in.'
    Say ''
    Connect-Dashboard 'old'
    $link = Connect-NewLaptop
    $address = $link.Address
    $root = $link.Root
    $password = $link.Password

    try {
        $jobs = @(Get-CopyJobs)
        Remove-Item -LiteralPath "$root\_done.json" -Force -ErrorAction SilentlyContinue

        Say ''
        Say 'Testing the connection with a small made-up file...' 'Cyan'
        try {
            $l = Measure-Link $root
            if (-not $l.Same) { throw 'The test file arrived damaged. Restart the router and both laptops, then run START again.' }
            $script:LinkRate = $l.Rate
            $script:LinkResume = $l.Resume
            Say "Works, at about $(Format-Size $l.Rate)/s."
            Send-Report -Note "Speed measured before copying: $(Format-Size $l.Rate)/s. Large files can resume: $(if ($l.Resume) { 'yes' } else { 'no' })"
        } catch {
            if ($_.Exception.Message -like 'The test file arrived damaged*') { throw }
            Say "Could not measure the speed: $($_.Exception.Message)" 'Yellow'
        }

        Say 'Checking what is here and what still needs copying (this can take a few minutes)...' 'Cyan'
        Send-Report -State 'measuring'
        $total = [int64]0
        $files = [int64]0
        $cloud = [int64]0
        foreach ($j in $jobs) {
            $m = Measure-Folder $j $jobs "$root\$($j.Dest)"
            $cloud += $m.Cloud
            $j.Bytes = $m.Bytes
            $j.Files = $m.Files
            $total += $m.Bytes
            $files += $m.Files
            Send-Report -Note "Checked $($j.Src): $(Format-Counts $m)"
            Say "  $($j.Src)"
            Say "      $(Format-Counts $m)"
        }
        if ($cloud -gt 0) {
            Say "  $cloud files exist only in the cloud (OneDrive etc.) and are skipped; sign in on the new laptop to get them." 'Yellow'
        }
        $free = [int64](Get-Content -LiteralPath "$root\_info.json" -Raw | ConvertFrom-Json).FreeBytes
        Say ''
        Say "To copy: $(Format-Size $total).  Free on the new laptop: $(Format-Size $free)." 'Cyan'
        if ($script:LinkRate -gt 0 -and $total -gt 0) {
            $seconds = $total / $script:LinkRate
            Say "Expected time at the speed just measured: about $(Format-Duration $seconds)." 'Cyan'
            if ($script:LinkRate -lt $SlowLink -and $seconds -gt 1800) {
                Say 'This connection is slow. A network cable from each laptop to the router, or its 5 GHz Wi-Fi, is usually much faster.' 'Yellow'
                Say 'To switch, cancel here, change the connection on both laptops, and run START again.' 'Yellow'
            }
        }
        if ($total + 10GB -gt $free) { throw 'Not enough free space on the new laptop (10 GB is kept spare). Free some up, then run START again.' }
        $script:Prog.TotalBytes = $total
        $script:Prog.TotalFiles = $files

        $withSettings = Ask-YesNo 'Also send Windows settings, app preferences and saved Wi-Fi passwords?'
        if (-not (Wait-ForStart)) {
            Say 'Cancelled. Nothing was copied.'
            Send-Report -State 'stopped' -Note 'Cancelled before copying'
            return
        }

        [void](New-Item -ItemType Directory -Force -Path $LogDir)
        $script:LogStamp = 'copy-{0:yyyyMMdd-HHmmss}' -f (Get-Date)
        $script:LogNumber = 0
        $meter = @{ Nic = (Get-SendingInterface $address); Points = (New-Object System.Collections.ArrayList) }
        $began = Get-Date
        Say "Started at $($began.ToString('t'))"

        # Up to 3 passes: robocopy only re-sends what is missing, so Wi-Fi drops are recovered.
        $pending = [int64]0
        for ($pass = 1; $pass -le 3; $pass++) {
            $script:Prog.Pass = $pass
            Send-Report -State 'copying'
            if ($pass -gt 1) {
                if ($pending -lt 0) { Say "Reconnecting. Pass $pass of 3..." 'Yellow' }
                else { Say "$pending items are still missing. Pass $pass of 3..." 'Yellow' }
                Send-Report -Note "Pass $pass of 3"
                Start-Sleep -Seconds 10
                $address = Find-NewLaptop
                $root = Connect-Share $address $password
            }
            foreach ($j in $jobs) {
                Say "Copying $($j.Src)" 'Cyan'
                Send-Report -Note "Copying $($j.Src)"
                if (-not (Invoke-MonitoredCopy $j $jobs "$root\$($j.Dest)" $meter)) {
                    Say 'Stopped. Files already copied stay on the new laptop.' 'Yellow'
                    Say 'To carry on later, run START here again. The pairing code stays the same while the new laptop''s window is open.'
                    Send-Report -State 'stopped' -Note 'Stopped by you'
                    return
                }
            }
            $script:Prog.Rate = [double]0
            $script:Prog.Folder = ''
            Send-Report -State 'verifying'
            Say 'Verifying...' 'Cyan'
            $pending = [int64]0
            try {
                foreach ($j in $jobs) {
                    $m = Measure-Pending ((Get-SendArgs $j $jobs "$root\$($j.Dest)") + '/XA:O')
                    $pending += $m.Files + $m.DirsFailed
                    Set-JobPending $j $m
                    Send-Report
                }
                Update-Totals $jobs
            } catch {
                Say "Verification was interrupted: $($_.Exception.Message)" 'Yellow'
                $pending = -1
            }
            if ($pending -eq 0) { break }
        }
        if ($pending -eq -1) { throw 'The connection dropped and the copy could not be verified. Run START again; it will resume.' }

        $ended = Get-Date
        $took = $ended - $began
        Say ('Copied {0}. Started {1:t}, stopped {2:t}, took {3:00}:{4:00}:{5:00}.' -f (Format-Size $script:Prog.DoneBytes), $began, $ended, [Math]::Floor($took.TotalHours), $took.Minutes, $took.Seconds) 'Green'

        # Programs themselves cannot be copied, so send a page of download links.
        try { Send-AppList $root } catch { Say "Could not send the app list: $($_.Exception.Message)" 'Yellow' }
        if ($withSettings) {
            Say 'Browser passwords are a separate step: run SETTINGS on both laptops after this.' 'Yellow'
            try { Send-Settings $root } catch { Say "Could not send settings: $($_.Exception.Message)" 'Yellow' }
        }

        if ($pending -gt 0) {
            Say "$pending items could not be copied, usually because a program has them open." 'Yellow'
            Say "Details are in $LogDir" 'Yellow'
            Send-Report -Note "$pending items could not be copied"
            if (-not (Ask-YesNo 'Finish anyway? (n = stop here, close programs, run START again)')) {
                Send-Report -State 'stopped' -Note 'Stopped with items missing'
                return
            }
        }
        @{ Missing = $pending } | ConvertTo-Json | Set-Content -LiteralPath "$root\_done.json" -Encoding UTF8
        if ($pending -eq 0) { Say 'DONE. Every selected file is on the new laptop.' 'Green' }
        Send-Report -State 'done' -Note 'All folders sent'
        Say 'Now go to the new laptop and follow its prompt.' 'Green'
    } finally {
        Get-SmbMapping -ErrorAction SilentlyContinue | Where-Object { $_.RemotePath -like "*\$ShareName" } |
            Remove-SmbMapping -Force -ErrorAction SilentlyContinue
    }
}

# ---------- NEW laptop: receive ----------

function Open-Receiver([string]$Code) {
    $secure = ConvertTo-SecureString (ConvertTo-TransferPassword $Code) -AsPlainText -Force
    $expires = (Get-Date).AddDays(3)
    if (Get-LocalUser -Name $TempUser -ErrorAction SilentlyContinue) { Remove-LocalUser -Name $TempUser }
    [void](New-LocalUser -Name $TempUser -Password $secure -AccountExpires $expires -Description 'Temporary laptop transfer account')

    [void](New-Item -ItemType Directory -Force -Path $Staging)
    $me = Get-MySid
    & icacls.exe $Staging /inheritance:r /grant:r "*S-1-5-32-544:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" "*${me}:(OI)(CI)F" "${TempUser}:(OI)(CI)M" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not set permissions on $Staging" }

    if ((Get-Service LanmanServer).Status -ne 'Running') { Start-Service LanmanServer }
    Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue | Remove-SmbShare -Force
    [void](New-SmbShare -Name $ShareName -Path $Staging -FullAccess "$env:COMPUTERNAME\$TempUser" -EncryptData $true)

    Remove-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue
    [void](New-NetFirewallRule -Name $RuleName -DisplayName 'Laptop transfer (temporary)' -Direction Inbound -Action Allow `
        -Protocol TCP -LocalPort 445 -RemoteAddress LocalSubnet -Profile Any)
}

function Close-Receiver {
    # Each step on its own, so one failure never leaves the rest behind.
    Close-Beacon
    try { Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue | Remove-SmbShare -Force } catch { Say "Could not remove the share: $_" 'Yellow' }
    try { Remove-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue } catch { Say "Could not remove the firewall rule: $_" 'Yellow' }
    try {
        if (Get-LocalUser -Name $TempUser -ErrorAction SilentlyContinue) {
            & icacls.exe $Staging /remove:g $TempUser | Out-Null
            Remove-LocalUser -Name $TempUser
        }
    } catch { Say "Could not remove the temporary account: $_" 'Yellow' }
}

function Write-Info {
    $drive = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$env:SystemDrive'"
    $script:Prog.FreeBytes = [int64]$drive.FreeSpace
    @{ FreeBytes = [int64]$drive.FreeSpace } | ConvertTo-Json | Set-Content -LiteralPath "$Staging\_info.json" -Encoding UTF8
}

function Merge-Folder([string]$From, [string]$To) {
    if (-not (Test-Path -LiteralPath $From)) { return }
    Say "Moving into $To" 'Cyan'
    Send-Report -State 'moving' -Note "Moving into $To"
    # /XC /XN /XO: never overwrite a file that already exists on the new laptop.
    & robocopy.exe $From $To /E /MOV /COPY:DAT /DCOPY:DAT /XJ /XC /XN /XO /R:1 /W:1 /MT:8 /NP /NFL /NDL /NJH /NJS | Out-Host
    if ($LASTEXITCODE -ge 8) { Say "  Some files could not be moved; they are still in $From" 'Yellow' }

    # Whatever is left already exists at the destination. Drop only byte-identical copies.
    foreach ($f in @(Get-ChildItem -LiteralPath $From -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        try {
            $target = Get-Item -LiteralPath ($To.TrimEnd('\') + $f.FullName.Substring($From.Length)) -Force
            if ($target.Length -ne $f.Length) { continue }
            if ($target.Attributes -band [System.IO.FileAttributes]::Offline) { continue }
            if ((Get-FileHash -LiteralPath $target.FullName).Hash -eq (Get-FileHash -LiteralPath $f.FullName).Hash) {
                Remove-Item -LiteralPath $f.FullName -Force
            }
        } catch { }
    }
    # Directory.Delete with $false only ever removes empty folders.
    $dirs = @(Get-ChildItem -LiteralPath $From -Recurse -Directory -Force -ErrorAction SilentlyContinue |
        Sort-Object { $_.FullName.Length } -Descending | ForEach-Object { $_.FullName })
    foreach ($d in ($dirs + $From)) { try { [System.IO.Directory]::Delete($d, $false) } catch { } }
}

function Publish-AppList {
    if (-not (Test-Path -LiteralPath "$Staging\$AppListName")) { return }
    $page = Join-Path (Get-KnownFolders)['Desktop'] $AppListName
    Copy-Item -LiteralPath "$Staging\$AppListName" -Destination $page -Force -ErrorAction Stop
    Say "App list saved on your Desktop: $AppListName" 'Green'
    Start-Process explorer.exe "`"$page`""
}

function Invoke-NewLaptop {
    Say 'NEW laptop: this one RECEIVES.' 'Green'
    Connect-Dashboard 'new'
    if ($AppsOnly -or $SettingsOnly) {
        Remove-Item -LiteralPath "$Staging\_done.json" -Force -ErrorAction SilentlyContinue
        # Left behind only if this window was closed by force last time.
        Remove-PrivateFolder "$Staging\Passwords"
        Remove-PrivateFolder "$Staging\Settings\WiFi"
    }
    elseif (Test-Path -LiteralPath "$Staging\_done.json") {
        Say "A finished transfer is already waiting in $Staging."
        if (Ask-YesNo 'Move those files into place now? (n = receive from the old laptop again)') {
            Complete-Transfer
            return
        }
        Remove-Item -LiteralPath "$Staging\_done.json" -Force
    }
    Say 'While this window is open it uses a temporary account, shared folder and firewall rule'
    Say '(local network only). All three are removed automatically at the end.'
    if (-not (Ask-YesNo 'Set that up now?')) { return }

    $code = New-PairingCode
    $secret = New-PairingSecret
    Start-Pairing $code $secret

    $done = $null
    try {
        Open-Receiver $secret
        Open-Beacon
        Write-Info
        $ips = @(Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway } | ForEach-Object { $_.IPv4Address.IPAddress })
        Say ''
        Say "  PAIRING CODE:  $code" 'Green'
        Say "  Computer name: $env:COMPUTERNAME" 'Green'
        Say "  IP address:    $($ips -join ', ')" 'Green'
        Say ''
        $launcher = 'START'
        if ($AppsOnly) { $launcher = 'APPS' }
        if ($SettingsOnly) { $launcher = 'SETTINGS' }
        Say "Now run $launcher on the old laptop. Leave this window open, the lid open and the charger in."
        Say 'Waiting for the old laptop to finish...'
        Send-Report -State 'waiting'
        $tick = 0
        while (-not (Test-Path -LiteralPath "$Staging\_done.json")) {
            foreach ($n in 1..10) { Send-FindAnswers; Start-Sleep -Milliseconds 500 }
            $tick++
            if ($tick % 12 -eq 0) { try { Write-Info } catch { } }
            Send-Report
        }
        Start-Sleep -Seconds 2
        $done = Get-Content -LiteralPath "$Staging\_done.json" -Raw | ConvertFrom-Json
    } finally {
        Close-Receiver
        Say 'Temporary network access closed.'
    }
    Send-Report -State 'arrived'

    Publish-AppList
    if ($AppsOnly -or $SettingsOnly) {
        try { Install-Settings } finally { Import-BrowserPasswords }
        Remove-Item -LiteralPath "$Staging\_done.json", "$Staging\_info.json", "$Staging\$AppListName" -Force -ErrorAction SilentlyContinue
        try { [System.IO.Directory]::Delete($Staging, $false) } catch { }
        Send-Report -State 'done'
        return
    }

    Say ''
    Say 'All files have arrived.' 'Green'
    if ($done.Missing -gt 0) { Say "The old laptop reported $($done.Missing) items it could not copy." 'Yellow' }
    Say "They are in $Staging. Next step: move them into your own Desktop, Documents, etc."
    Say 'Existing files on this laptop are never overwritten.'
    if (-not (Ask-YesNo 'Move them into place now?')) {
        Say "OK, everything stays in $Staging. Run START here again to do this later."
        return
    }
    Complete-Transfer
}

function Complete-Transfer {
    $known = Get-KnownFolders
    foreach ($n in $KnownNames) { Merge-Folder "$Staging\Known\$n" $known[$n] }
    $od = Get-OneDriveRoot
    if ($od) { Merge-Folder "$Staging\OneDrive" $od }
    elseif (Test-Path -LiteralPath "$Staging\OneDrive") { Say "OneDrive is not set up here, so its files stay in $Staging\OneDrive" 'Yellow' }
    Merge-Folder "$Staging\Profile" $env:USERPROFILE.TrimEnd('\')
    try { [System.IO.Directory]::Delete("$Staging\Known", $false) } catch { }
    Install-Settings
    Remove-Item -LiteralPath "$Staging\_done.json", "$Staging\_info.json" -Force -ErrorAction SilentlyContinue

    Say ''
    Say 'FINISHED.' 'Green'
    Send-Report -State 'done' -Note 'Files are in place'
    Say "Look in $Staging for what was left there on purpose:"
    Say '  Known, Profile, OneDrive = files whose name already exists here, or that could not be moved'
    Say '  Other                    = folders from outside your user folder'
    Say '  Apps from old laptop     = download links (also on your Desktop)'
    Say 'Check your files before you erase the old laptop.' 'Yellow'
    Start-Process explorer.exe $Staging
}

# ---------- start ----------

$principal = New-Object System.Security.Principal.WindowsPrincipal([System.Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Say 'Asking Windows for administrator permission...'
    try {
        $extra = ''
        if ($AppsOnly) { $extra = ' -AppsOnly' }
        if ($SettingsOnly) { $extra = ' -SettingsOnly' }
        Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -UserProfilePath `"$env:USERPROFILE`"$extra"
        exit 0
    } catch { Say 'Administrator permission is needed. Run START again and choose Yes.' 'Red'; exit 1 }
}

try {
    if ($UserProfilePath.TrimEnd('\') -ne $env:USERPROFILE.TrimEnd('\')) {
        throw "Administrator permission came from a different account ($env:USERNAME). Sign in to Windows with the account whose files you are moving, make it an administrator, and run START again."
    }
    Set-KeepAwake $true
    Say '=== Laptop transfer ===' 'Cyan'
    Say 'Tip: clicking inside this window can freeze it. Press Enter to continue.'
    Say ''
    if ((Get-Role) -eq 'new') { Invoke-NewLaptop }
    elseif ($AppsOnly -or $SettingsOnly) { Invoke-OldLaptopExtra }
    else { Invoke-OldLaptop }
} catch {
    Say ''
    Say "STOPPED: $($_.Exception.Message)" 'Red'
    Say "(line $($_.InvocationInfo.ScriptLineNumber))"
    Send-Report -State 'failed' -Note $_.Exception.Message
} finally {
    if (@('done', 'stopped', 'failed') -notcontains $script:Dash.State) { Send-Report -State 'closed' }
    try { Set-KeepAwake $false } catch { }
    [void](Read-Host 'Press Enter to close')
}
