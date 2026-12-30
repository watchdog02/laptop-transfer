# Finds the other laptop without typing its name. Loaded by Window.ps1, after Engine.ps1.

$FindKind = 'window'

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
