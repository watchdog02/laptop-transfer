# What each screen of the window does. Loaded by Window.ps1, after Engine.ps1.
#
# The window is a page (window.html) served to this laptop only, at 127.0.0.1. This script publishes what the
# page should show, and the page sends back what was clicked.

$ServerCode = @'
using System;
using System.Collections.Concurrent;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public class WindowServer {
    readonly TcpListener listener;
    readonly string token, page;
    public string Token { get { return token; } }
    volatile bool stopping;
    public volatile string State = "{}";
    public ConcurrentQueue<string> Commands = new ConcurrentQueue<string>();
    public readonly int Port;

    [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int id);
    [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr h, out uint mode);
    [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr h, uint mode);
    // With QuickEdit on, one click inside the black window freezes everything running in it.
    public static void DisableQuickEdit() {
        IntPtr h = GetStdHandle(-10); uint mode;
        if (GetConsoleMode(h, out mode)) SetConsoleMode(h, (mode & ~0x40u) | 0x80u);
    }

    public WindowServer(string token, string page, int port) {
        this.token = token; this.page = page;
        listener = new TcpListener(IPAddress.Loopback, port);
        listener.Start();
        Port = ((IPEndPoint)listener.LocalEndpoint).Port;
        Thread t = new Thread(Loop); t.IsBackground = true; t.Start();
    }

    public void Stop() { stopping = true; }

    void Loop() {
        while (!stopping) {
            TcpClient c;
            try {
                if (!listener.Pending()) { Thread.Sleep(20); continue; }
                c = listener.AcceptTcpClient();
            }
            catch (SocketException) { continue; }
            Thread t = new Thread(delegate() { Serve(c); }); t.IsBackground = true; t.Start();
        }
        listener.Stop();
    }

    void Serve(TcpClient c) {
        try {
            using (c) {
                c.NoDelay = true; c.ReceiveTimeout = 15000; c.SendTimeout = 15000;
                NetworkStream o = c.GetStream();
                Handle(new BufferedStream(o, 16384), o);
            }
        }
        catch (Exception) { }      // one bad connection must never end the transfer
    }

    static string ReadLine(Stream s, ref int budget) {
        StringBuilder b = new StringBuilder();
        while (true) {
            int ch = s.ReadByte();
            if (ch < 0 || --budget < 0) return null;
            if (ch == '\n') return b.ToString().TrimEnd('\r');
            b.Append((char)ch);
        }
    }

    static void Reply(Stream o, string status, string type, string text) {
        byte[] body = Encoding.UTF8.GetBytes(text);
        byte[] head = Encoding.ASCII.GetBytes("HTTP/1.1 " + status + "\r\nContent-Type: " + type + "; charset=utf-8\r\nContent-Length: " +
            body.Length + "\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\n" +
            "Referrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; " +
            "connect-src 'self'; img-src data:; base-uri 'none'; form-action 'none'\r\n\r\n");
        o.Write(head, 0, head.Length); o.Write(body, 0, body.Length); o.Flush();
    }

    void Handle(Stream s, Stream o) {
        int budget = 16384, length = 0;
        bool ours = false; string host = "";
        string line = ReadLine(s, ref budget);
        if (line == null) return;
        string[] parts = line.Split(' ');
        while (true) {
            string h = ReadLine(s, ref budget);
            if (h == null) return;
            if (h == "") break;
            int i = h.IndexOf(':'); if (i < 1) continue;
            string name = h.Substring(0, i).ToLowerInvariant(), value = h.Substring(i + 1).Trim();
            if (name == "host") host = value;
            else if (name == "x-window") ours = value == "1";
            else if (name == "content-length" && (!int.TryParse(value, out length) || length < 0 || length > 65536)) return;
        }
        byte[] body = new byte[length];
        for (int n = 0; n < length; ) { int r = s.Read(body, n, length - n); if (r <= 0) return; n += r; }
        // Only this window may talk to us: it must know the secret address, and other web sites cannot send the header.
        if (parts.Length < 3 || host != "127.0.0.1:" + Port || !parts[1].StartsWith("/" + token + "/")) { Reply(o, "404 Not Found", "text/plain", "Not found"); return; }
        string path = parts[1].Substring(token.Length + 2);
        if (parts[0] == "GET" && path == "") Reply(o, "200 OK", "text/html", page);
        else if (!ours) Reply(o, "403 Forbidden", "text/plain", "Forbidden");
        else if (parts[0] == "GET" && path == "state") Reply(o, "200 OK", "application/json", State);
        else if (parts[0] == "POST" && path == "do") {
            if (Commands.Count < 50) Commands.Enqueue(Encoding.UTF8.GetString(body));
            Reply(o, "200 OK", "application/json", "{}");
        }
        else Reply(o, "404 Not Found", "text/plain", "Not found");
    }
}
'@

$BrowserInfo = @(
    [pscustomobject]@{ id = 'chrome'; label = 'Chrome'; exe = 'chrome.exe'; address = 'chrome://password-manager/settings'
        export = 'Choose Download file next to Export passwords.'; import = 'Choose Import passwords, then Select file.' }
    [pscustomobject]@{ id = 'edge'; label = 'Edge'; exe = 'msedge.exe'; address = 'edge://wallet/passwords'
        export = 'Open the three-dot menu and choose Export passwords.'; import = 'Open the three-dot menu and choose Import passwords.' }
    [pscustomobject]@{ id = 'firefox'; label = 'Firefox'; exe = 'firefox.exe'; address = 'about:logins'
        export = 'Open the three-dot menu and choose Export passwords.'; import = 'Open the three-dot menu and choose Import from a File.' }
)
# How the choices on the Windows settings page map to $SettingKeys.
$SettingGroups = [ordered]@{
    colors        = @('Light or dark mode', 'Accent color')
    taskbar       = @('File Explorer and taskbar')
    input         = @('Mouse', 'Cursors', 'Keyboard')
    accessibility = @('Accessibility')
    region        = @('Region formats')
}

# ---------- talking to the page ----------

$script:Server = $null
$script:Ui = @{ role = ''; screen = 'loading'; error = ''; computer = $env:COMPUTERNAME; log = @() }
$script:Beat = 0
$script:NextProgress = [DateTime]::MinValue
$script:Link = $null
$script:NewChecks = @()

function Publish-Ui { if ($script:Server) { $script:Server.State = ConvertTo-Json $script:Ui -Depth 6 -Compress } }

function Add-UiLog([string]$Text, [string]$Color) {
    $script:Ui.log = @(@($script:Ui.log) + @{ t = (Get-Date).ToString('HH:mm'); m = $Text; warn = (@('Yellow', 'Red') -contains $Color) } | Select-Object -Last 60)
    Publish-Ui
}

function Show-Screen([string]$Screen, [hashtable]$Data = @{}) {
    $script:Ui.screen = $Screen
    $script:Ui.error = ''
    foreach ($k in $Data.Keys) { $script:Ui[$k] = $Data[$k] }
    Publish-Ui
}

function Show-Problem([string]$Text) { $script:Ui.error = $Text; Publish-Ui }

function Read-UiCommand {
    # The next click that belongs to the screen now showing. A late click on an earlier screen is dropped.
    try { if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable -and [Console]::ReadKey($true).Key -eq 'O') { Open-Window } } catch { }
    $raw = $null
    while ($script:Server.Commands.TryDequeue([ref]$raw)) {
        try { $c = ConvertFrom-Json $raw } catch { continue }
        if ($c -and $c.screen -eq $script:Ui.screen) { return $c }
    }
    return $null
}

function Wait-Ui([string[]]$Names, [scriptblock]$Tick) {
    while ($true) {
        $c = Read-UiCommand
        if ($c -and $Names -contains $c.do) { return $c }
        if ($Tick) { $r = & $Tick; if ($r) { return $r } }
        Send-Report
        Invoke-PendingUpdate
        Start-Sleep -Milliseconds 250
    }
}

function Set-Phase([string]$Key, [string]$Status, [string]$Note = '') {
    foreach ($p in $script:Ui.phases) { if ($p.k -eq $Key) { $p.status = $Status; $p.note = $Note } }
    Publish-Ui
    Send-Progress ''
}

function Send-Progress([string]$State, [bool]$Now = $false) {
    # Lets the new laptop's window follow along, through a small file in the shared folder.
    if ($State) { $script:Ui.copy = $State }
    if (-not $script:Link -or (-not $Now -and [DateTime]::UtcNow -lt $script:NextProgress)) { return }
    $script:Beat++
    try {
        @{ Beat = $script:Beat; State = [string]$script:Ui.copy; Prog = $script:Prog; Phases = @($script:Ui.phases)
           Busy = ($script:Ui.screen -eq 'choose' -and ($script:Ui.busy -or @($script:Items | Where-Object { -not $_.Measured }).Count -gt 0)) } | ConvertTo-Json -Depth 5 -Compress |
            Set-Content -LiteralPath "$($script:Link.Root)\_progress.json" -Encoding UTF8
        $script:NextProgress = [DateTime]::UtcNow.AddSeconds(3)
    } catch { $script:NextProgress = [DateTime]::UtcNow.AddSeconds(20) }
}

function Show-CopyProgress([string]$State = 'copying') {
    $script:Ui.prog = $script:Prog
    $changed = $script:Ui.copy -ne $State
    $script:Ui.copy = $State
    Publish-Ui
    Send-Progress $State $changed
}

function Open-Window {
    # Edge's app mode gives a plain window without tabs. Any browser works too.
    $url = $script:WindowUrl
    foreach ($root in @(${env:ProgramFiles(x86)}, $env:ProgramFiles)) {
        $edge = "$root\Microsoft\Edge\Application\msedge.exe"
        if ($root -and (Test-Path -LiteralPath $edge)) {
            try { Start-Process -FilePath $edge -ArgumentList "--app=$url", '--window-size=980,820'; return } catch { }
        }
    }
    try { Start-Process explorer.exe "`"$url`"" } catch { }
}

# ---------- OLD laptop ----------

function Find-Address([string]$Name) {
    $seen = $script:Nearby[$Name.ToUpper()]
    if ($seen -and (Test-Smb $seen.Address)) { return $seen.Address }
    foreach ($n in @($Name, "$Name.local")) {
        try {
            foreach ($ip in [System.Net.Dns]::GetHostAddresses($n)) {
                if ($ip.AddressFamily -eq 'InterNetwork' -and (Test-Smb $ip.ToString())) { return $ip.ToString() }
            }
        } catch { }
    }
    $a = Find-ByName $Name
    if ($a -and (Test-Smb $a)) { return $a }
    return $null
}

function Update-Nearby {
    # The laptops found so far, for the connect screen.
    Search-Nearby
    $list = @($script:Nearby.Values | Sort-Object { $_.Name } | ForEach-Object { @{ name = $_.Name; address = $_.Address; kind = $_.Kind } })
    $key = ($list | ForEach-Object { "$($_.name) $($_.address) $($_.kind)" }) -join '|'
    if ($key -ne $script:NearbyShown) { $script:NearbyShown = $key; $script:Ui.nearby = $list; Publish-Ui }
}

function Connect-FromWindow {
    $script:NearbyShown = ''
    try { Read-Connection } finally { Close-Finder }
}

function Read-Connection {
    Show-Screen 'connect' @{ name = $script:NewName; askAddress = $false; busy = $false; nearby = @() }
    while ($true) {
        $c = Wait-Ui @('connect') { [void](Update-Nearby) }
        $name = ([string]$c.name).Trim()
        $typed = ([string]$c.address).Trim()
        if ($name -notmatch '^[A-Za-z0-9-]{1,63}$') { Show-Problem 'Type the computer name exactly as the new laptop shows it.'; continue }
        if ($name -eq $env:COMPUTERNAME) { Show-Problem 'That is this laptop''s name. Type the name shown on the new laptop.'; continue }
        $code = [string]$c.code -replace '\s', ''
        if ($code -notmatch '\A[0-9]{4}\z') { Show-Problem 'The pairing code is the 4 numbers on the new laptop''s screen.'; continue }
        $script:NewName = $name
        $script:Ui.name = $name; $script:Ui.busy = $true; $script:Ui.error = ''; Publish-Ui
        $address = $null
        if ($typed) { if ($typed -match '^\d{1,3}(\.\d{1,3}){3}$' -and (Test-Smb $typed)) { $address = $typed } }
        else { $address = Find-Address $name }
        if (-not $address) {
            $script:Ui.busy = $false
            $script:Ui.askAddress = $true
            Show-Problem (Get-ConnectAdvice $name $typed)
            continue
        }
        $pair = Invoke-Pairing $address $name $code
        $script:Ui.busy = $false
        if ($pair.Why) { Show-Problem (Get-PairAdvice $pair); continue }
        $password = ConvertTo-TransferPassword $pair.Secret
        try {
            $root = Connect-Share $address $password
            $script:Link = @{ Root = $root; Password = $password; Address = $address }
            return
        } catch {
            Say "Could not connect: $($_.Exception.Message)" 'Yellow'
            Show-Problem 'The code was right, but the new laptop did not accept the connection. Look at the results of its own check, then try again.'
        }
    }
}

function Restore-Link {
    # After a dropped connection. Returns whether the new laptop is back.
    foreach ($try in 1..6) {
        $a = Find-Address $script:NewName
        if (-not $a -and (Test-Smb $script:Link.Address)) { $a = $script:Link.Address }
        if ($a) {
            try { $script:Link.Root = Connect-Share $a $script:Link.Password; $script:Link.Address = $a; return $true }
            catch { Say "Could not reconnect: $($_.Exception.Message)" 'Yellow' }
        }
        Start-Sleep -Seconds 5
    }
    return $false
}

function New-CopyItem([string]$Src, [string]$Dest, [string]$Label, [bool]$Chosen, [bool]$IsRoot = $false) {
    # The same folder always gets the same id, so ticks survive an update.
    $hash = [System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Src.ToLower()))
    $id = ([BitConverter]::ToString($hash, 0, 6) -replace '-', '').ToLower()
    return [pscustomobject]@{ Id = $id; Src = $Src; Dest = $Dest; Label = $Label; Chosen = $Chosen; IsRoot = $IsRoot
        Measured = $false; Found = [int64]-1; Already = [int64]0; Cloud = [int64]0; Bytes = [int64]0; Files = [int64]0; DoneBytes = [int64]0; DoneFiles = [int64]0 }
}

function Get-CopyItems {
    $items = New-Object System.Collections.ArrayList
    $seen = @{}
    $add = {
        param($Src, $Dest, $Label, $Chosen, $IsRoot)
        if (-not $Src -or -not (Test-Path -LiteralPath $Src)) { return }
        $key = $Src.TrimEnd('\').ToLower()
        if ($seen.ContainsKey($key)) { return }
        $seen[$key] = $true
        [void]$items.Add((New-CopyItem $Src $Dest $Label $Chosen ([bool]$IsRoot)))
    }
    $known = Get-KnownFolders
    foreach ($n in $known.Keys) { & $add $known[$n] "Known\$n" $n $true }
    & $add (Get-OneDriveRoot) 'OneDrive' 'OneDrive files stored on this laptop' $true
    foreach ($d in @(Get-ChildItem -LiteralPath $env:USERPROFILE -Directory -Force -Filter 'OneDrive - *' -ErrorAction SilentlyContinue)) {
        & $add $d.FullName ('Other\' + $d.Name) $d.Name $true
    }
    & $add $env:USERPROFILE 'Profile' 'Everything else in your user folder' $true
    $skip = @('Windows', 'Windows.old', 'Program Files', 'Program Files (x86)', 'ProgramData', 'Users', 'PerfLogs',
              'Recovery', 'System Volume Information', 'Documents and Settings', 'Config.Msi', 'MSOCache',
              'Intel', 'AMD', 'NVIDIA', 'Drivers', 'SWSetup', 'OneDriveTemp', 'inetpub', 'PasswordExport')
    foreach ($d in @(Get-ChildItem -LiteralPath "$env:SystemDrive\" -Directory -ErrorAction SilentlyContinue)) {
        if ($skip -contains $d.Name -or $d.Name.StartsWith('$') -or $d.Name -like 'FromOldLaptop*') { continue }
        & $add $d.FullName ('Other\C\' + $d.Name) $d.FullName $false
    }
    foreach ($disk in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3')) {
        if ($disk.DeviceID -eq $env:SystemDrive -or -not $disk.Size) { continue }
        & $add ($disk.DeviceID + '\') ('Other\' + $disk.DeviceID.Substring(0, 1)) "Drive $($disk.DeviceID) $($disk.VolumeName)".Trim() $false $true
    }
    return $items.ToArray()
}

function Update-ItemList {
    $script:Ui.items = @($script:Items | ForEach-Object { @{ id = $_.Id; label = $_.Label; path = $_.Src; bytes = $_.Bytes; files = $_.Files; found = $_.Found; already = $_.Already; cloud = $_.Cloud; measured = $_.Measured; chosen = $_.Chosen } })
    Publish-Ui
}

function Measure-Item($Item) {
    $m = Measure-Folder $Item $script:Items "$($script:Link.Root)\$($Item.Dest)"
    $Item.Found = $m.Found; $Item.Already = $m.Already; $Item.Cloud = $m.Cloud
    Send-Report -Note "Checked $($Item.Src): $(Format-Counts $m)"
    $Item.Bytes = $m.Bytes; $Item.Files = $m.Files; $Item.DoneBytes = [int64]0; $Item.DoneFiles = [int64]0; $Item.Measured = $true
}

function Get-InstalledBrowsers {
    $found = @()
    foreach ($b in $BrowserInfo) {
        foreach ($hive in 'HKLM:', 'HKCU:') {
            if (Test-Path -LiteralPath "$hive\Software\Microsoft\Windows\CurrentVersion\App Paths\$($b.exe)") { $found += $b; break }
        }
    }
    return $found
}

function Get-Choices {
    # The Choose screen. Folder sizes fill in while it is showing.
    Remove-Item -LiteralPath "$($script:Link.Root)\_done.json" -Force -ErrorAction SilentlyContinue
    $script:Items = @(Get-CopyItems)
    $free = [int64](Get-Content -LiteralPath "$($script:Link.Root)\_info.json" -Raw | ConvertFrom-Json).FreeBytes
    $script:Ui.phases = @()
    Show-Screen 'choose' @{ free = $free; busy = $false; rate = [double]$script:LinkRate; slow = [double]$SlowLink
        browsers = @(Get-InstalledBrowsers | ForEach-Object { @{ id = $_.id; label = $_.label } }) }
    Update-ItemList
    Send-Progress 'choosing' $true
    Send-Report -State 'measuring'
    while ($true) {
        # Folders ticked from the start are measured first.
        $todo = @($script:Items | Where-Object { -not $_.Measured })
        $next = @(@($todo | Where-Object { $_.Chosen }) + @($todo | Where-Object { -not $_.Chosen }))[0]
        $c = Read-UiCommand
        if (-not $c) {
            if ($next) {
                try { Measure-Item $next } catch { $next.Measured = $true; Say "Could not measure $($next.Src): $($_.Exception.Message)" 'Yellow' }
                Update-ItemList
            } else { Start-Sleep -Milliseconds 250 }
            Send-Report
            Send-Progress 'choosing'
            if (-not $next) { Invoke-PendingUpdate }
            continue
        }
        if ($c.do -ne 'start') { continue }
        $ids = @($c.files)
        $chosen = @($script:Items | Where-Object { $ids -contains $_.Id })
        $what = [pscustomobject]@{ Items = $chosen; Settings = @($c.settings); Browsers = @($BrowserInfo | Where-Object { @($c.browsers) -contains $_.id }); Wifi = [bool]$c.wifi }
        if (-not ($chosen.Count -or $what.Settings.Count -or $what.Browsers.Count -or $what.Wifi)) { Show-Problem 'Choose at least one thing to move.'; continue }
        $script:Ui.busy = $true; $script:Ui.error = ''; Publish-Ui
        # The new laptop may have restarted for an update since this screen opened.
        if (-not (Test-Path -LiteralPath "$($script:Link.Root)\_info.json") -and -not (Restore-Link)) {
            $script:Ui.busy = $false
            Show-Problem 'The new laptop is not answering. Check that its window is open, then press Start transfer again.'
            continue
        }
        $total = [int64]0
        $files = [int64]0
        foreach ($i in $chosen) { if (-not $i.Measured) { Measure-Item $i }; $total += $i.Bytes; $files += $i.Files }
        Update-ItemList
        $script:Ui.busy = $false
        if ($total + 10GB -gt $free) { Show-Problem "The new laptop has $(Format-Size $free) free and 10 GB is kept spare. Untick some folders."; continue }
        # Folders that were not chosen must not count toward the total.
        foreach ($i in $script:Items) { if ($chosen -notcontains $i) { $i.Bytes = [int64]0; $i.Files = [int64]0; $i.Measured = $false }; $i.Chosen = $chosen -contains $i }
        $p = $script:Prog
        $p.DoneBytes = [int64]0; $p.DoneFiles = [int64]0; $p.TotalBytes = $total; $p.TotalFiles = $files; $p.Rate = [double]0; $p.Folder = ''; $p.Pass = 0
        return $what
    }
}

function Send-Files($What) {
    # Returns 'ok' or 'stopped'. Leaves the number of missing items in $script:Missing.
    [void](New-Item -ItemType Directory -Force -Path $LogDir)
    $script:LogStamp = 'copy-{0:yyyyMMdd-HHmmss}' -f (Get-Date)
    $script:LogNumber = 0
    $meter = @{ Nic = (Get-SendingInterface $script:Link.Address); Points = (New-Object System.Collections.ArrayList) }
    $cloud = [int64]0
    foreach ($i in $What.Items) { $cloud += $i.Cloud }
    if ($cloud -gt 0) { Say "$cloud files exist only in the cloud (OneDrive etc.) and are skipped. Sign in on the new laptop to get them." 'Yellow' }

    if ($script:LinkRate -gt 0) { Send-Report -Note "Speed measured before copying: $(Format-Size $script:LinkRate)/s. Large files can resume: $(if ($script:LinkResume) { 'yes' } else { 'no' })" }

    while ($true) {
        # Up to 3 passes: robocopy only re-sends what is missing, so Wi-Fi drops are recovered.
        $pending = [int64]0
        foreach ($pass in 1..3) {
            $script:Prog.Pass = $pass
            if ($pass -gt 1) {
                Say "Pass $pass of 3: sending what is still missing." 'Yellow'
                Start-Sleep -Seconds $script:RetryDelay
                if (-not (Restore-Link)) { $pending = -1; continue }
            }
            Send-Report -State 'copying'
            Show-CopyProgress 'copying'
            foreach ($i in $What.Items) {
                Say "Copying $($i.Src)" 'Cyan'
                Send-Report -Note "Copying $($i.Src)"
                if (-not (Invoke-MonitoredCopy $i $script:Items "$($script:Link.Root)\$($i.Dest)" $meter)) { return 'stopped' }
            }
            $script:Prog.Rate = [double]0
            $script:Prog.Folder = ''
            Send-Report -State 'verifying'
            Show-CopyProgress 'verifying'
            $pending = [int64]0
            try {
                foreach ($i in $What.Items) {
                    $m = Measure-Pending ((Get-SendArgs $i $script:Items "$($script:Link.Root)\$($i.Dest)") + '/XA:O')
                    $pending += $m.Files + $m.DirsFailed
                    Set-JobPending $i $m
                }
                Update-Totals $script:Items
            } catch { Say "Checking was interrupted: $($_.Exception.Message)" 'Yellow'; $pending = -1 }
            if ($pending -eq 0) { $script:Missing = [int64]0; return 'ok' }
        }
        if ($pending -lt 0) { Show-Screen 'trouble' @{ trouble = 'lost' } }
        else { Show-Screen 'trouble' @{ trouble = 'missing'; missing = $pending; logs = $LogDir } }
        Send-Progress 'attention' $true
        $c = Wait-Ui @('retry', 'finish', 'stop')
        Show-Screen 'copy'
        if ($c.do -eq 'finish' -and $pending -gt 0) { $script:Missing = $pending; return 'ok' }
        if ($c.do -eq 'stop') { return 'stopped' }
        if ($pending -lt 0) { [void](Restore-Link) }
    }
}

function Send-Passwords($Browsers) {
    # The browser's own export, done by the person. The readable files are deleted here in every case.
    # Returns how many files were sent.
    if (Test-Path -LiteralPath $ExportFolder) { throw "$ExportFolder already exists. Check what is in it and remove it, then move the passwords again." }
    try {
        [void](New-Item -ItemType Directory -Path $ExportFolder)
        $me = Get-MySid
        & icacls.exe $ExportFolder /inheritance:r /grant:r "*S-1-5-32-544:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F" "*${me}:(OI)(CI)F" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not protect $ExportFolder" }
        Show-Screen 'export' @{ folder = "$ExportFolder\"; found = @()
            guide = @($Browsers | ForEach-Object { @{ label = $_.label; address = $_.address; how = $_.export; file = "$($_.id).csv" } }) }
        Send-Progress 'attention' $true
        $c = Wait-Ui @('send', 'skip') {
            $now = @(Get-ChildItem -LiteralPath $ExportFolder -Filter '*.csv' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
            if (($now -join '|') -ne (@($script:Ui.found) -join '|')) { $script:Ui.found = $now; Publish-Ui }
            Send-Progress 'attention'
        }
        $files = @(Get-ChildItem -LiteralPath $ExportFolder -Filter '*.csv' -File)
        if ($c.do -eq 'skip' -or $files.Count -eq 0) { return 0 }
        [void](New-Item -ItemType Directory -Force -Path "$($script:Link.Root)\Passwords")
        foreach ($f in $files) { Copy-Item -LiteralPath $f.FullName -Destination "$($script:Link.Root)\Passwords" -Force }
        return $files.Count
    } finally {
        Remove-PrivateFolder $ExportFolder
        Show-Screen 'copy'
    }
}

function Send-Everything($What) {
    $set = $What.Settings
    $script:Missing = [int64]0
    $script:Ui.phases = @(
        if ($What.Items.Count) { @{ k = 'files'; label = 'Files'; status = 'wait'; note = '' } }
        if (@($set | Where-Object { $_ -ne 'apps' }).Count) { @{ k = 'settings'; label = 'Windows settings'; status = 'wait'; note = '' } }
        if ($set -contains 'apps') { @{ k = 'apps'; label = 'App list'; status = 'wait'; note = '' } }
        if ($What.Wifi) { @{ k = 'wifi'; label = 'Wi-Fi passwords'; status = 'wait'; note = '' } }
        if ($What.Browsers.Count) { @{ k = 'passwords'; label = 'Browser passwords'; status = 'wait'; note = 'Needs you at the end' } }
    )
    Show-Screen 'copy' @{ prog = $script:Prog; copy = 'copying'; started = (Get-Date).ToString('t') }

    if ($What.Items.Count) {
        Set-Phase 'files' 'now'
        if ((Send-Files $What) -eq 'stopped') {
            Say 'Stopped. Files already copied stay on the new laptop.' 'Yellow'
            Send-Report -State 'stopped' -Note 'Stopped by you'
            Send-Progress 'stopped' $true
            Show-Screen 'stopped'
            return $false
        }
        if ($script:Missing) { Set-Phase 'files' 'problem' "$($script:Missing) items were not copied" } else { Set-Phase 'files' 'done' (Format-Size $script:Prog.TotalBytes) }
    }
    $script:Ui.copy = 'extras'
    Send-Report -State 'sending'
    # A problem in one step must not lose the others.
    $step = {
        param($Key, [scriptblock]$Do)
        if (-not ($script:Ui.phases | Where-Object { $_.k -eq $Key })) { return }
        Set-Phase $Key 'now'
        try { $note = & $Do; Set-Phase $Key 'done' ([string]($note | Select-Object -Last 1)) }
        catch { Say $_.Exception.Message 'Yellow'; Set-Phase $Key 'problem' $_.Exception.Message }
    }
    & $step 'settings' {
        $keys = @($SettingGroups.Keys | Where-Object { $set -contains $_ } | ForEach-Object { $SettingGroups[$_] })
        Send-Settings $script:Link.Root $keys ($set -contains 'wallpaper') ($set -contains 'preferences') | Out-Null
    }
    & $step 'apps' { Send-AppList $script:Link.Root | Out-Null }
    & $step 'wifi' { Send-Wifi $script:Link.Root | Out-Null }
    & $step 'passwords' {
        $n = Send-Passwords $What.Browsers | Select-Object -Last 1
        if ($n -eq 1) { '1 file sent' } elseif ($n) { "$n files sent" } else { 'Skipped' }
    }
    @{ Missing = $script:Missing } | ConvertTo-Json | Set-Content -LiteralPath "$($script:Link.Root)\_done.json" -Encoding UTF8
    Send-Progress 'done' $true
    Send-Report -State 'done' -Note 'Everything chosen was sent'
    Say 'Everything chosen was sent.' 'Green'
    Show-Screen 'sent'
    return $true
}

function Invoke-OldFlow {
    Connect-Dashboard 'old'
    try {
        $r = $script:Resume
        $script:Resume = $null
        $linked = $false
        if ($r -and $r.Link) {
            $script:Link = @{ Root = [string]$r.Link.Root; Password = [string]$r.Link.Password; Address = [string]$r.Link.Address }
            $linked = Restore-Link
            if (-not $linked) { $script:Link = $null; Say 'Could not reconnect after the update. Type the pairing code again.' 'Yellow' }
        }
        if (-not $linked) {
            if (-not $r -or @('connect', 'linkcheck', 'choose', 'stopped') -notcontains $r.Screen) { Confirm-Checks (Join-Checks $ChecksForBoth $ChecksForOld) 'old' 'check' }
            Connect-FromWindow
        }
        Send-Progress 'choosing' $true
        if (-not $linked -or $r.Screen -eq 'linkcheck') { Confirm-Checks $ChecksForLink 'old' 'linkcheck' }
        while ($true) {
            $what = Get-Choices
            if (Send-Everything $what) { break }
            [void](Wait-Ui @('again'))
            if (-not (Restore-Link)) { throw 'The new laptop is not answering. Check that its window is still open, then try again.' }
        }
    } finally {
        $script:Link = $null
        Get-SmbMapping -ErrorAction SilentlyContinue | Where-Object { $_.RemotePath -like "*\$ShareName" } |
            Remove-SmbMapping -Force -ErrorAction SilentlyContinue
    }
}

# ---------- NEW laptop ----------

function Clear-Secrets {
    Remove-PrivateFolder "$Staging\Passwords"
    Remove-PrivateFolder "$Staging\Settings\WiFi"
}

function Receive-Everything([string]$Code, [string]$Secret) {
    Clear-Secrets          # left behind only if this window was closed by force last time
    Remove-Item -LiteralPath "$Staging\_done.json", "$Staging\_progress.json" -Force -ErrorAction SilentlyContinue
    # Before 4-number codes the code itself was the password. An old laptop paired that way stays connected.
    if ($Code -and $Code -notmatch '\A[0-9]{4}\z') { $Secret = $Code; $Code = '' }
    if (-not $Code) { $Code = New-PairingCode }
    if (-not $Secret) { $Secret = New-PairingSecret }
    Start-Pairing $Code $Secret
    try {
        Open-Receiver $Secret
        Open-Beacon
        Write-Info
        ConvertTo-Json @($script:NewChecks) -Depth 4 | Set-Content -LiteralPath "$Staging\_checks.json" -Encoding UTF8
        $ips = @(Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway } | ForEach-Object { $_.IPv4Address.IPAddress })
        Show-Screen 'waiting' @{ code = $script:PairState.Code; codeOff = $false; codeNew = $false; ip = ($ips -join ', '); free = $script:Prog.FreeBytes; remote = $null; quiet = $false; seekers = @() }
        Send-Report -State 'waiting'
        $beat = -1
        $heard = Get-Date
        $info = (Get-Date).AddMinutes(1)
        while (-not (Test-Path -LiteralPath "$Staging\_done.json")) {
            try {
                if (Test-Path -LiteralPath "$Staging\_progress.json") {
                    $r = Get-Content -LiteralPath "$Staging\_progress.json" -Raw -Encoding UTF8 | ConvertFrom-Json
                    if ($r -and $r.Beat -ne $beat) { $beat = $r.Beat; $heard = Get-Date; $script:Ui.remote = $r }
                }
            } catch { }       # half-written; the next look will get it
            $script:Ui.quiet = ($beat -ge 0 -and ((Get-Date) - $heard).TotalSeconds -gt 90)
            if ((Get-Date) -gt $info) { try { Write-Info; $script:Ui.free = $script:Prog.FreeBytes } catch { }; $info = (Get-Date).AddMinutes(1) }
            Publish-Ui
            Send-FindAnswers
            $script:Ui.seekers = @($script:Seekers.Keys | Sort-Object)
            $script:Ui.code = $script:PairState.Code; $script:Ui.codeOff = $script:PairState.Off; $script:Ui.codeNew = $script:PairState.Rounds -gt 0
            [void](Read-UiCommand)
            Send-Report
            Invoke-PendingUpdate
            Start-Sleep -Milliseconds 1000
        }
        Start-Sleep -Seconds 1
    } finally {
        Close-Receiver
        Say 'Temporary network access closed.'
    }
    Send-Report -State 'arrived'
}

function Get-Arrived {
    $done = $null
    try { $done = Get-Content -LiteralPath "$Staging\_done.json" -Raw | ConvertFrom-Json } catch { }
    $has = { param($p) [bool](Get-ChildItem -LiteralPath $p -Recurse -File -Force -ErrorAction SilentlyContinue | Select-Object -First 1) }
    return @{
        files = ((& $has "$Staging\Known") -or (& $has "$Staging\Profile") -or (& $has "$Staging\OneDrive"))
        other = (& $has "$Staging\Other")
        settings = ((& $has "$Staging\Settings\Windows") -or (& $has "$Staging\Settings\AppData") -or [bool](Get-ChildItem -Path "$Staging\Settings\wallpaper.*" -ErrorAction SilentlyContinue))
        wifi = (& $has "$Staging\Settings\WiFi")
        passwords = (& $has "$Staging\Passwords")
        apps = (Test-Path -LiteralPath "$Staging\$AppListName")
        missing = [int64]$done.Missing
    }
}

function Import-Passwords {
    try {
        $files = @(Get-ChildItem -LiteralPath "$Staging\Passwords" -Filter '*.csv' | ForEach-Object { $_.FullName })
        Show-Screen 'import' @{ found = $files; guide = @($BrowserInfo | ForEach-Object { @{ label = $_.label; address = $_.address; how = $_.import } }) }
        [void](Wait-Ui @('imported'))
    } finally { Remove-PrivateFolder "$Staging\Passwords" }
}

function Move-FilesIntoPlace {
    $known = Get-KnownFolders
    foreach ($n in $KnownNames) { Merge-Folder "$Staging\Known\$n" $known[$n] }
    $od = Get-OneDriveRoot
    if ($od) { Merge-Folder "$Staging\OneDrive" $od }
    elseif (Test-Path -LiteralPath "$Staging\OneDrive") { Say "OneDrive is not set up here, so its files stay in $Staging\OneDrive" 'Yellow' }
    Merge-Folder "$Staging\Profile" $env:USERPROFILE.TrimEnd('\')
    try { [System.IO.Directory]::Delete("$Staging\Known", $false) } catch { }
}

function Complete-NewLaptop($Do, $Arrived) {
    # Passwords first: the person is at the laptop now, and the readable files should not wait around.
    if ($Arrived.passwords) { if ($Do.passwords) { Import-Passwords } else { Remove-PrivateFolder "$Staging\Passwords" } }
    $script:Ui.phases = @(
        if ($Do.files -and $Arrived.files) { @{ k = 'files'; label = 'Move files into place'; status = 'wait'; note = '' } }
        if ($Do.settings -and $Arrived.settings) { @{ k = 'settings'; label = 'Apply Windows settings'; status = 'wait'; note = '' } }
        if ($Do.wifi -and $Arrived.wifi) { @{ k = 'wifi'; label = 'Add Wi-Fi networks'; status = 'wait'; note = '' } }
    )
    Show-Screen 'placing'
    $steps = @{ files = { Move-FilesIntoPlace }; settings = { Install-Settings }; wifi = { Install-Wifi } }
    foreach ($p in @($script:Ui.phases)) {
        Set-Phase $p.k 'now'
        try { & $steps[$p.k] | Out-Null; Set-Phase $p.k 'done' }
        catch { Say $_.Exception.Message 'Yellow'; Set-Phase $p.k 'problem' $_.Exception.Message }
    }
    if (-not $Do.wifi) { Remove-PrivateFolder "$Staging\Settings\WiFi" }
    $page = ''
    if ($Arrived.apps) {
        try { $page = Join-Path (Get-KnownFolders)['Desktop'] $AppListName; Copy-Item -LiteralPath "$Staging\$AppListName" -Destination $page -Force }
        catch { $page = ''; Say "Could not put the app list on the Desktop: $($_.Exception.Message)" 'Yellow' }
    }
    # Keep the marker while files still wait to be moved, so that running START again offers it.
    if ($Do.files -or -not $Arrived.files) { Remove-Item -LiteralPath "$Staging\_done.json" -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath "$Staging\_info.json", "$Staging\_progress.json", "$Staging\_checks.json" -Force -ErrorAction SilentlyContinue
    $left = Get-Arrived
    Send-Report -State 'done' -Note 'Files are in place'
    Show-Screen 'finished' @{ left = $left; staging = $Staging; appPage = [bool]$page; settingsApplied = [bool]($Do.settings -and $Arrived.settings) }
    while ($true) {
        $c = Wait-Ui @('folder', 'apps', 'close')
        if ($c.do -eq 'close') { return }
        if ($c.do -eq 'folder' -and (Test-Path -LiteralPath $Staging)) { Start-Process explorer.exe "`"$Staging`"" }
        if ($c.do -eq 'apps' -and $page) { Start-Process explorer.exe "`"$page`"" }
    }
}

function Invoke-NewFlow {
    Connect-Dashboard 'new'
    $r = $script:Resume
    $script:Resume = $null
    $code = ''
    $secret = ''
    if ($r) { $code = [string]$r.Code; $secret = [string]$r.Secret }
    $waiting = -not $code -and (Test-Path -LiteralPath "$Staging\_done.json")
    while ($true) {
        if (-not $waiting) {
            $checks = Join-Checks $ChecksForBoth $ChecksForNew
            if ($r -and @('welcome', 'waiting') -contains $r.Screen) {
                # Straight back to where it was before the update. Nobody has to press Continue again.
                Show-Screen 'check' @{ checks = @(); checking = $true }
                Invoke-Checks $checks 'new'
            } else { Confirm-Checks $checks 'new' 'check' }
            $r = $null
            $script:NewChecks = @($script:Ui.checks)
            foreach ($k in @($script:NewChecks | Where-Object { $_.status -eq 'fail' -or $_.status -eq 'warn' })) { Say "$($k.label): $($k.note) $($k.fix)" 'Yellow' }
            if (-not $code) {
                Show-Screen 'welcome'
                [void](Wait-Ui @('receive'))
            }
            Show-Screen 'loading'
            Receive-Everything $code $secret
            $code = ''
            $secret = ''
        }
        $arrived = Get-Arrived
        Show-Screen 'arrived' @{ arrived = $arrived; earlier = $waiting }
        $c = Wait-Ui @('finish', 'receive')
        if ($c.do -eq 'finish') { Complete-NewLaptop $c $arrived; return }
        $waiting = $false
    }
}

# ---------- start ----------

function Invoke-Window([string]$Role) {
    $script:RetryDelay = 10
    $script:Ui.computer = $env:COMPUTERNAME
    $script:Ui.kit = $script:KitVersion
    while ($true) {
        try {
            if (-not $Role) {
                Show-Screen 'role'
                $Role = [string](Wait-Ui @('old', 'new')).do
            }
            $script:Ui.role = $Role
            Show-Screen 'loading'
            if ($Role -eq 'new') { Invoke-NewFlow; return }
            Invoke-OldFlow
            [void](Wait-Ui @('close'))
            return
        } catch {
            if ($script:Restart) { return }
            Say "Stopped: $($_.Exception.Message)" 'Red'
            Write-Host "(line $($_.InvocationInfo.ScriptLineNumber) of $($_.InvocationInfo.ScriptName))"
            Send-Report -State 'failed' -Note $_.Exception.Message
            Show-Screen 'failed' @{ reason = $_.Exception.Message }
            try { if ((Wait-Ui @('restart', 'close')).do -eq 'close') { return } }
            catch { if ($script:Restart) { return }; throw }
        }
    }
}
