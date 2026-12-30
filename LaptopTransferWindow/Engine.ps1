# The working parts of the transfer: copying, sharing, settings, app list. No questions are asked here.
# Loaded by Window.ps1. The screens are in Screens.ps1 and window.html.

$ShareName = 'LaptopTransfer$'
$TempUser  = 'laptopxfer'
$RuleName  = 'LaptopTransfer-SMB-In'
$Staging   = Join-Path $env:SystemDrive 'FromOldLaptop'
$LogDir    = Join-Path $env:TEMP 'LaptopTransfer'
$ExportFolder = Join-Path $env:SystemDrive 'PasswordExport'
$AppListName = 'Apps from old laptop.html'
$script:NewName = ''
$FastLink = 30MB          # per second: a cable or very good Wi-Fi
$SlowLink = 10MB          # per second: below this, say so before starting
$LargeFile = [int64]64MB
$script:LinkRate = [double]0      # 0 = not measured
$script:LinkResume = $false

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

function Say([string]$Text, [string]$Color = 'Gray') {
    Write-Host $Text -ForegroundColor $Color
    if ($Text.Trim()) { Add-UiLog $Text.Trim() $Color }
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

function Remove-PrivateFolder([string]$Folder) {
    Remove-Item -LiteralPath $Folder -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $Folder) { Say "Delete this folder yourself, it holds readable passwords: $Folder" 'Red' }
}

# ---------- live progress and the optional dashboard ----------

$script:Dash = @{ Urls = @(); Token = ''; Online = $false; LastId = $null; Next = [DateTime]::MinValue; Role = ''; Mode = ''
                  Session = ''; Update = $null; UpdateError = ''; State = 'setup'; Command = ''; Specs = $null; Events = (New-Object System.Collections.ArrayList)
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
        if ($Role -eq 'old') {
            $script:Dash.Session = [guid]::NewGuid().ToString('N')
            if ($script:Resume -and $script:Resume.Session) { $script:Dash.Session = [string]$script:Resume.Session }
        }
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
    $d.Update = $Reply.Update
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
               Progress = $script:Prog; Specs = $d.Specs; Events = @($d.Events); Kit = $script:KitVersion; UpdateError = $d.UpdateError }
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

function Receive-Command {
    # Pause, resume or stop, from this window or from the dashboard.
    Send-Report
    $c = Read-UiCommand
    if ($c -and @('pause', 'resume', 'stop') -contains $c.do) { return [string]$c.do }
    $d = $script:Dash.Command
    $script:Dash.Command = ''
    return $d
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
                Show-CopyProgress
                $command = Receive-Command
                if ($command -eq 'pause' -or $command -eq 'stop') { break }
            }
        } finally {
            # Also reached on Ctrl+C, so robocopy never keeps running unseen.
            if (-not $proc.HasExited) { try { $proc.Kill(); $proc.WaitForExit() } catch { } }
            if ($reader) { $reader.Dispose() }
        }
        if ($command -ne 'pause' -and $command -ne 'stop') { $at++; continue }
        $script:Prog.Rate = [double]0
        $Meter.Points.Clear()
        if ($command -eq 'stop') { return $false }
        Say 'Paused.' 'Yellow'
        Send-Report -State 'paused'
        Show-CopyProgress 'paused'
        while ($command -ne 'resume') {
            Start-Sleep -Milliseconds 500
            $command = Receive-Command
            Send-Progress 'paused'
            if ($command -eq 'stop') { return $false }
        }
        Say 'Resuming...' 'Green'
        Send-Report -State 'copying'
        Show-CopyProgress 'copying'
        try { Set-JobPending $Job (Measure-Pending ($base + '/XA:O')) } catch { }
        Update-Totals $AllJobs
    }
    $Job.DoneBytes = $Job.Bytes
    $Job.DoneFiles = $Job.Files
    Update-Totals $AllJobs
    return $true
}

# ---------- OLD laptop: send ----------

function Get-SendArgs($Job, $AllJobs, [string]$Dest) {
    $xd = @()
    $prefix = $Job.Src.TrimEnd('\').ToLower() + '\'
    # Every listed folder is left out of the others, chosen or not. Otherwise an unticked folder
    # would still be copied as part of the user folder around it.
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

function Connect-Share([string]$Address, [string]$Password) {
    $root = "\\$Address\$ShareName"
    Get-SmbMapping -ErrorAction SilentlyContinue | Where-Object { $_.RemotePath -eq $root } |
        Remove-SmbMapping -Force -ErrorAction SilentlyContinue
    [void](New-SmbMapping -RemotePath $root -UserName "$NewName\$TempUser" -Password $Password -Persistent $false)
    if (-not (Test-Path -LiteralPath "$root\_info.json")) { throw 'Connected, but the transfer folder is not readable.' }
    return $root
}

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

function Test-SettingKey([string]$Key) { return (Test-Path -LiteralPath "HKCU:\$Key") }

function Export-SettingKeys([string]$Folder, [string[]]$Names) {
    [void](New-Item -ItemType Directory -Force -Path $Folder)
    foreach ($n in $Names) {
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

function Send-Settings([string]$Root, [string[]]$Keys, [bool]$Wallpaper, [bool]$Preferences) {
    $dest = "$Root\Settings"
    [void](New-Item -ItemType Directory -Force -Path $dest)
    Say 'Sending Windows settings...' 'Cyan'
    # Start clean, so that something unticked since an earlier try is not applied.
    Remove-Item -LiteralPath "$dest\Windows", "$dest\AppData" -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -Path "$dest\wallpaper.*" -Force -ErrorAction SilentlyContinue
    try { if ($Keys.Count) { Export-SettingKeys "$dest\Windows" $Keys } } catch { Say "  Windows settings: $($_.Exception.Message)" 'Yellow' }
    try {
        $w = $null
        if ($Wallpaper) { $w = Get-WallpaperFile }
        if ($w) {
            $ext = [System.IO.Path]::GetExtension($w)
            if (-not $ext) { $ext = '.jpg' }
            Copy-Item -LiteralPath $w -Destination "$dest\wallpaper$ext" -Force
        }
    } catch { Say "  Wallpaper: $($_.Exception.Message)" 'Yellow' }

    if (-not $Preferences) { return }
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
}

function Send-Wifi([string]$Root) {
    $dest = "$Root\Settings"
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

function Install-Settings {
    $from = "$Staging\Settings"
    $keep = Join-Path $env:LOCALAPPDATA 'LaptopTransfer'
    $backup = Join-Path $keep ('settings-backup-{0:yyyyMMdd-HHmmss}' -f (Get-Date))

    $regs = @(Get-ChildItem -LiteralPath "$from\Windows" -Filter '*.reg' -ErrorAction SilentlyContinue)
    if ($regs.Count -gt 0) {
        Export-SettingKeys $backup @($SettingKeys.Keys)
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
    if ($regs.Count -gt 0) { Say "To undo the Windows settings, double-click the files in $backup" }
}

function Install-Wifi {
    $from = "$Staging\Settings"
    try {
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
    } finally {
        # Readable Wi-Fi passwords must not be left on disk, whatever happened above.
        Remove-PrivateFolder "$from\WiFi"
    }
}
