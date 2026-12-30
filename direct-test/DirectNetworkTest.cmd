<# :
@echo off
title Direct network test
set "SELF=%~f0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& ([scriptblock]::Create((Get-Content -LiteralPath $env:SELF -Raw)))"
echo.
pause
exit /b
#>
# Direct network test. Run this on the NEW laptop (double-click it).
#
# It measures how fast the old laptop can send data to this one, first over the home network and then
# over a direct Wi-Fi network created by this laptop (Windows Mobile Hotspot). The old laptop needs
# nothing installed: it only opens a web page. Your files are not touched. Everything is undone at the end.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Port = 8799
$RuleName = 'DirectNetworkTest-Temporary'
$GB500 = 500GB

$ServerCode = @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public class SpeedTest {
    public string Id;
    public string Kind;
    public long Bytes;
    public volatile bool Done;
    public Stopwatch Clock = Stopwatch.StartNew();
    public long LastMs;
    public double Seconds { get { return Clock.Elapsed.TotalSeconds; } }
    public double Rate { get { return Seconds > 0 ? Interlocked.Read(ref Bytes) / Seconds : 0; } }
    public double IdleSeconds { get { return (Clock.ElapsedMilliseconds - Interlocked.Read(ref LastMs)) / 1000.0; } }
    public void Add(int n) { Interlocked.Add(ref Bytes, n); Interlocked.Exchange(ref LastMs, Clock.ElapsedMilliseconds); }
}

public class ReceivedFile { public string Name; public long Bytes; public double Seconds; }

public class DirectTestServer {
    readonly TcpListener listener;
    readonly string code, page, saveDir;
    readonly object fileLock = new object();
    public volatile SpeedTest Current;
    public volatile string DirectIp = "";
    public ConcurrentQueue<ReceivedFile> Files = new ConcurrentQueue<ReceivedFile>();

    [DllImport("kernel32.dll")] static extern uint SetThreadExecutionState(uint flags);
    public static void KeepAwake(bool on) { SetThreadExecutionState(on ? 0x80000001u : 0x80000000u); }

    public DirectTestServer(int port, string code, string page, string saveDir) {
        this.code = code; this.page = page; this.saveDir = saveDir;
        listener = new TcpListener(IPAddress.Any, port);
        listener.Start();
        Thread t = new Thread(AcceptLoop); t.IsBackground = true; t.Start();
    }

    volatile bool stopping;
    public void Stop() { stopping = true; }

    void AcceptLoop() {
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

    // Which network did this connection use? Judged by the visitor's address, so that opening the home address
    // while joined to the direct network is not mistaken for the home network.
    string KindOf(TcpClient c) {
        string direct = DirectIp;
        if (direct == "") return "home";
        string prefix = direct.Substring(0, direct.LastIndexOf('.') + 1);
        string remote = ((IPEndPoint)c.Client.RemoteEndPoint).Address.ToString();
        return remote.StartsWith(prefix) ? "direct" : "home";
    }

    void Serve(TcpClient c) {
        try {
            using (c) {
                c.NoDelay = true;
                c.ReceiveTimeout = 60000; c.SendTimeout = 30000;
                string kind = KindOf(c);
                NetworkStream o = c.GetStream();                       // replies
                BufferedStream s = new BufferedStream(o, 65536);       // requests
                byte[] buf = new byte[262144];
                while (Handle(s, o, kind, buf)) { }
            }
        }
        catch (Exception) { }      // one bad connection must never end the test
    }

    // Reads a small unwanted request to its end, so that the browser gets the reply instead of a dropped connection.
    static void Drain(Stream s, byte[] buf, long length) {
        if (length > 8000000) return;
        while (length > 0) {
            int n = s.Read(buf, 0, (int)Math.Min(buf.Length, length));
            if (n <= 0) return;
            length -= n;
        }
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

    static void Reply(Stream s, int status, string type, string text) {
        byte[] body = Encoding.UTF8.GetBytes(text);
        string head = "HTTP/1.1 " + status + " " + (status == 200 ? "OK" : "Error") + "\r\nContent-Type: " + type +
            "; charset=utf-8\r\nContent-Length: " + body.Length + "\r\nCache-Control: no-store\r\n" +
            "X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n" +
            (status == 200 ? "" : "Connection: close\r\n") + "\r\n";
        byte[] h = Encoding.ASCII.GetBytes(head);
        s.Write(h, 0, h.Length); s.Write(body, 0, body.Length); s.Flush();
    }

    static string Query(string query, string name) {
        foreach (string part in query.Split('&'))
            if (part.StartsWith(name + "=")) return Uri.UnescapeDataString(part.Substring(name.Length + 1));
        return "";
    }

    // Returns true if the connection can be used again.
    bool Handle(Stream s, Stream o, string kind, byte[] buf) {
        int budget = 16384;
        string line = ReadLine(s, ref budget);
        if (line == null) return false;
        string[] parts = line.Split(' ');
        if (parts.Length < 3) { Reply(o, 400, "text/plain", "Bad request"); return false; }
        long length = 0;
        while (true) {
            string h = ReadLine(s, ref budget);
            if (h == null) return false;
            if (h == "") break;
            if (h.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase) &&
                (!long.TryParse(h.Substring(15).Trim(), out length) || length < 0)) return false;
        }
        string path = parts[1], query = "";
        int q = path.IndexOf('?');
        if (q >= 0) { query = path.Substring(q + 1); path = path.Substring(0, q); }
        if (path != "/" + code && !path.StartsWith("/" + code + "/")) {
            Reply(o, 404, "text/plain", "Not found. Check the address shown on the new laptop."); return false;
        }
        string action = path.Substring(code.Length + 1).Trim('/');
        if (parts[0] == "GET" && action == "") {
            Reply(o, 200, "text/html", page.Replace("{{KIND}}", kind).Replace("{{BASE}}", "/" + code));
            return true;
        }
        if (parts[0] != "POST") { Reply(o, 404, "text/plain", "Not found"); return false; }

        if (action == "file") return Save(s, o, kind, buf, length, Query(query, "name"));

        SpeedTest t = Current;
        if (action == "data" && (t == null || t.Done || t.Id != Query(query, "id"))) {
            Drain(s, buf, length); Reply(o, 409, "text/plain", "Another test was started"); return false;
        }
        while (length > 0) {
            int n = s.Read(buf, 0, (int)Math.Min(buf.Length, length));
            if (n <= 0) return false;
            length -= n;
            if (action == "data") t.Add(n);
        }
        if (action == "data") { Reply(o, 200, "text/plain", "ok"); return true; }
        if (action == "begin") {
            t = new SpeedTest(); t.Id = Guid.NewGuid().ToString("N"); t.Kind = kind;
            Current = t;
            Reply(o, 200, "text/plain", t.Id); return true;
        }
        if (action == "end" && t != null && t.Id == Query(query, "id")) {
            t.Clock.Stop(); t.Done = true;
            Reply(o, 200, "text/plain", t.Rate.ToString("F0", System.Globalization.CultureInfo.InvariantCulture));
            return true;
        }
        Reply(o, 404, "text/plain", "Not found"); return false;
    }

    bool Save(Stream s, Stream o, string kind, byte[] buf, long length, string name) {
        if (kind != "direct") { Drain(s, buf, length); Reply(o, 409, "text/plain", "Join the direct network first"); return false; }
        StringBuilder clean = new StringBuilder();
        foreach (char ch in name) clean.Append(ch < 32 || "\\/:*?\"<>|".IndexOf(ch) >= 0 ? '_' : ch);
        name = clean.ToString().Trim().TrimEnd('.');
        if (name.Length > 150) name = name.Substring(name.Length - 150);
        if (name == "") name = "file";
        string part = Path.Combine(saveDir, Guid.NewGuid().ToString("N") + ".part");
        Stopwatch w = Stopwatch.StartNew();
        long left = length;
        try {
            Directory.CreateDirectory(saveDir);
            using (FileStream f = new FileStream(part, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 20)) {
                while (left > 0) {
                    int n = s.Read(buf, 0, (int)Math.Min(buf.Length, left));
                    if (n <= 0) break;
                    f.Write(buf, 0, n); left -= n;
                }
            }
            if (left > 0) return false;
            lock (fileLock) {
                string target = Path.Combine(saveDir, name);
                for (int i = 2; File.Exists(target); i++)
                    target = Path.Combine(saveDir, Path.GetFileNameWithoutExtension(name) + " (" + i + ")" + Path.GetExtension(name));
                File.Move(part, target);
                name = Path.GetFileName(target);
            }
        }
        catch (UnauthorizedAccessException) { Reply(o, 500, "text/plain", "The new laptop could not save the file"); return false; }
        finally { try { File.Delete(part); } catch (IOException) { } catch (UnauthorizedAccessException) { } }
        ReceivedFile r = new ReceivedFile(); r.Name = name; r.Bytes = length; r.Seconds = w.Elapsed.TotalSeconds;
        Files.Enqueue(r);
        Reply(o, 200, "text/plain", "ok");
        return true;
    }
}
'@

$Page = @'
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Direct network test</title><style>
body{font:16px/1.5 "Segoe UI",system-ui,sans-serif;max-width:560px;margin:48px auto;padding:0 20px;color:#1d2430;background:#f6f7f9}
section{background:#fff;border:1px solid #dde1e7;border-radius:10px;padding:20px;margin:16px 0}
h1{font-size:24px;margin:0}h2{font-size:17px;margin:0 0 8px}p{margin:8px 0}
button{font:inherit;font-weight:600;color:#fff;background:#1f5fbf;border:0;border-radius:7px;padding:10px 18px;cursor:pointer}
button:disabled{background:#8b95a3;cursor:default}#rate{font-size:34px;font-weight:600}
</style></head><body data-kind="{{KIND}}">
<h1>Direct network test</h1><p id="where"></p>
<section><h2>Speed test</h2><p>Sends made-up data to the new laptop for about 20 seconds. None of your files are used.</p>
<button id="go">Start speed test</button><p id="rate" aria-live="polite"></p><p id="msg" role="status"></p></section>
<section id="real" hidden><h2>Optional: send a real file</h2>
<p>Pick a file to copy. The original stays on this laptop.</p>
<input type="file" id="files" multiple aria-label="Files to send"><p id="fmsg" role="status"></p></section>
<script>
const base='{{BASE}}',direct=document.body.dataset.kind==='direct',$=id=>document.getElementById(id);
$('where').textContent=direct?'Connected through the direct network.':'Connected through the home network.';
$('real').hidden=!direct;
const mb=b=>(b/1048576).toFixed(1)+' MB/s';
async function post(path,body){
  const c=new AbortController(),t=setTimeout(()=>c.abort(),60000);
  try{const r=await fetch(base+path,{method:'POST',body,signal:c.signal});const x=await r.text();if(!r.ok)throw new Error(x);return x}
  finally{clearTimeout(t)}
}
const chunk=new Uint8Array(4e6);for(let i=0;i<chunk.length;i+=65536)crypto.getRandomValues(chunk.subarray(i,i+65536));
$('go').onclick=async()=>{
  $('go').disabled=$('files').disabled=true;$('msg').textContent='Testing. Keep this page open.';$('rate').textContent='';
  try{
    const id=await post('/begin',''),start=performance.now();let sent=0;
    const lane=async()=>{while(performance.now()-start<20000){await post('/data?id='+id,new Blob([chunk]));sent+=chunk.length;
      $('rate').textContent=mb(sent/((performance.now()-start)/1000))}};
    await Promise.all([lane(),lane(),lane(),lane()]);
    $('rate').textContent=mb(+await post('/end?id='+id,''));
    $('msg').textContent=direct?'Done. The comparison is on the new laptop.':'Done. Now follow the next step on the new laptop.';
  }catch(e){$('rate').textContent='';$('msg').textContent='The test stopped: '+(e.message||'connection lost')+'. Check the Wi-Fi connection and try again.'}
  $('go').disabled=$('files').disabled=false;
};
$('files').onchange=async()=>{
  const list=[...$('files').files];if(!list.length)return;
  $('go').disabled=$('files').disabled=true;let ok=0;
  for(const f of list){
    const good=await new Promise(done=>{const x=new XMLHttpRequest();x.open('POST',base+'/file?name='+encodeURIComponent(f.name));
      x.upload.onprogress=e=>$('fmsg').textContent='Sending '+f.name+': '+Math.floor(100*e.loaded/(e.total||1))+'%';
      x.onload=()=>done(x.status===200);x.onerror=()=>done(false);x.send(f)});
    if(!good){$('fmsg').textContent='Could not send '+f.name+'. '+ok+' of '+list.length+' sent.';break}
    ok++;$('fmsg').textContent=ok+' of '+list.length+' sent. Look in "Direct Test Files" on the new laptop\'s desktop.';
  }
  $('files').value='';$('go').disabled=$('files').disabled=false;
};
</script></body></html>
'@

function Say([string]$Text, [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }
function Step([string]$Text) { Write-Host ''; Write-Host $Text -ForegroundColor Cyan }

function Format-Rate([double]$Bytes) { return ('{0:N1} MB/s' -f ($Bytes / 1MB)) }

function Format-Estimate([double]$Bytes) {
    if ($Bytes -le 0) { return 'unknown' }
    $h = $GB500 / $Bytes / 3600
    if ($h -lt 1) { return ('{0:N0} minutes' -f ($h * 60)) }
    return ('{0:N1} hours' -f $h)
}

function Test-Admin {
    $me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
    return $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Read-Key {
    # Returns the key pressed since the last call, or nothing.
    if ([Console]::KeyAvailable) { return [Console]::ReadKey($true).Key.ToString() }
}

function Get-HomeAddress {
    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
    if (-not $route) { return $null }
    return (Get-NetIPAddress -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4 | Select-Object -First 1).IPAddress
}

function Get-Addresses { return @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $_.IPAddress }) }

function Get-CardInfo {
    return @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' } |
        ForEach-Object { "$($_.InterfaceDescription), $($_.LinkSpeed)" })
}

# ---------- Windows Mobile Hotspot ----------

function Wait-WinRt($Operation, [Type]$ResultType) {
    $kind = if ($ResultType) { 'IAsyncOperation`1' } else { 'IAsyncAction' }
    $method = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq $kind
    } | Select-Object -First 1
    if ($ResultType) { $method = $method.MakeGenericMethod($ResultType) }
    $task = $method.Invoke($null, @($Operation))
    if (-not $task.Wait(45000)) { throw 'Windows did not answer in time.' }
    if ($ResultType) { return $task.Result }
}

function Get-HotspotManager {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    [void][Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime]
    [void][Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager, Windows.Networking.NetworkOperators, ContentType = WindowsRuntime]
    $net = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
    if (-not $net) { throw 'This laptop needs to be connected to your home network first.' }
    return [Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager]::CreateFromConnectionProfile($net)
}

function Test-HotspotOn($Manager) { return $Manager.TetheringOperationalState.ToString() -eq 'On' }

function Set-HotspotBand($Manager, [string]$Band) {
    $config = $Manager.GetCurrentAccessPointConfiguration()
    if ($config.Band.ToString() -eq $Band) { return }
    $config.Band = $Band
    Wait-WinRt $Manager.ConfigureAccessPointAsync($config) $null
}

function Start-Hotspot($Manager) {
    $r = Wait-WinRt $Manager.StartTetheringAsync() ([Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult])
    if ($r.Status.ToString() -ne 'Success') { throw "Windows said: $($r.Status) $($r.AdditionalErrorMessage)" }
}

function Stop-Hotspot($Manager) {
    [void](Wait-WinRt $Manager.StopTetheringAsync() ([Windows.Networking.NetworkOperators.NetworkOperatorTetheringOperationResult]))
}

function Start-BestHotspot($Manager, [string]$OriginalBand) {
    # 5 GHz first because it is much faster. Not every card or country allows it.
    foreach ($band in @('FiveGigahertz', $OriginalBand, 'TwoPointFourGigahertz') | Where-Object { $_ } | Select-Object -Unique) {
        try {
            Set-HotspotBand $Manager $band
            Start-Hotspot $Manager
            return $band
        } catch { Say "  $band did not start: $($_.Exception.Message)" 'DarkGray' }
    }
    return $null
}

function Find-DirectAddress([string[]]$Before) {
    # The hotspot's address is normally 192.168.137.1. Otherwise take the address that just appeared.
    foreach ($try in 1..20) {
        $now = Get-Addresses
        if ($now -contains '192.168.137.1') { return '192.168.137.1' }
        $new = @($now | Where-Object { $Before -notcontains $_ -and $_ -notlike '169.254.*' })
        if ($new.Count) { return $new[0] }
        Start-Sleep -Milliseconds 500
    }
    return $null
}

# ---------- the test ----------

function Wait-SpeedTest($Server, [string]$Kind, [scriptblock]$OnTick) {
    # Waits for a finished test over the wanted network. Returns nothing if the person presses S to skip.
    $seen = ''; $warned = ''
    if ($Server.Current) { $warned = $Server.Current.Id }      # finished in an earlier step
    while ($true) {
        if ((Read-Key) -eq 'S') { Write-Host ''; return $null }
        if ($OnTick) { & $OnTick }
        $t = $Server.Current
        if ($t -and $t.Id -ne $warned) {
            if ($t.Kind -ne $Kind) {
                $warned = $t.Id
                Say "  That test used the $($t.Kind) network, so it was not counted. Check the Wi-Fi network and address above." 'Yellow'
            } elseif ($t.Done) {
                if ($t.Id -ne $seen) { Write-Host '' }
                Write-Host ("`r  Finished: {0}                    " -f (Format-Rate $t.Rate)) -ForegroundColor Green
                return $t
            } elseif ($t.IdleSeconds -gt 20) {
                $warned = $t.Id
                Write-Host ''
                Say '  The test stopped partway. Check the old laptop''s Wi-Fi, then press Start speed test again.' 'Yellow'
            } else {
                if ($t.Id -ne $seen) { $seen = $t.Id; Write-Host '' }
                Write-Host ("`r  Receiving: {0}        " -f (Format-Rate $t.Rate)) -NoNewline
            }
        }
        Start-Sleep -Milliseconds 300
    }
}

function Get-Verdict($HomeRate, $DirectRate) {
    if (-not $DirectRate) { return 'No direct result, so there is nothing to compare.' }
    if (-not $HomeRate) { return 'The direct network works. There is no home network result to compare it with.' }
    $times = $DirectRate / $HomeRate
    $text = 'Direct was {0:N1} times the speed of the home network. ' -f $times
    if ($times -ge 2) { return $text + 'Direct mode looks worth building.' }
    if ($times -ge 1.2) { return $text + 'That is a modest gain; a network cable would likely help more.' }
    return $text + 'Direct mode is not worth it here. Stay on the home network or use a cable.'
}

function Invoke-DirectTest {
    Write-Host ''
    Write-Host 'DIRECT NETWORK TEST' -ForegroundColor White
    Say 'Run this on the NEW laptop. Keep both laptops plugged in and in the same room.'
    Say 'Press Enter when told to finish. Closing the window early can leave the hotspot on.'

    $desktop = [Environment]::GetFolderPath('Desktop')
    $saveDir = Join-Path $desktop 'Direct Test Files'
    $report = Join-Path $desktop 'Direct network test results.txt'
    $server = $null; $manager = $null; $started = $false; $originalBand = ''; $ruleAdded = $false
    $homeRate = 0; $directRate = 0; $band = 'not started'; $files = @()

    try {
        $manager = Get-HotspotManager
        if (-not $manager) { throw 'Windows could not open Mobile Hotspot on this laptop.' }
        if (Test-HotspotOn $manager) { throw 'Mobile Hotspot is already on. Turn it off in Settings, then run this again.' }
        try { $originalBand = $manager.GetCurrentAccessPointConfiguration().Band.ToString() } catch { }

        $homeIp = Get-HomeAddress
        if (-not $homeIp) { throw 'This laptop needs to be connected to your home network first.' }
        $cards = Get-CardInfo

        Add-Type -TypeDefinition $ServerCode
        $code = (Get-Random -Minimum 100000 -Maximum 1000000).ToString()
        $server = New-Object DirectTestServer $Port, $code, $Page, $saveDir
        [DirectTestServer]::KeepAwake($true)
        Remove-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue
        [void](New-NetFirewallRule -Name $RuleName -DisplayName 'Direct network test (temporary)' -Direction Inbound `
            -Action Allow -Protocol TCP -LocalPort $Port -RemoteAddress LocalSubnet -Profile Any)
        $ruleAdded = $true

        Step 'STEP 1 of 2: home network speed'
        Say '  On the OLD laptop, stay on your home Wi-Fi. Open this address in Edge or Chrome:'
        Write-Host "      http://${homeIp}:$Port/$code" -ForegroundColor White
        Say '  Then press Start speed test. (Press S here to skip this step.)'
        $t = Wait-SpeedTest $server 'home' $null
        if ($t) { $homeRate = $t.Rate }

        Step 'STEP 2 of 2: direct network speed'
        Say '  Starting the direct network...'
        $before = Get-Addresses
        $started = $true
        $got = Start-BestHotspot $manager $originalBand
        if ($got) {
            $band = @{ FiveGigahertz = '5 GHz'; TwoPointFourGigahertz = '2.4 GHz'; Auto = 'chosen by Windows' }[$got]
            if (-not $band) { $band = $got }
        } else {
            Say '  Windows would not start it from here. In the Settings window that opens, turn Mobile hotspot on.' 'Yellow'
            Start-Process 'ms-settings:network-mobilehotspot'
            Say '  Waiting for it to turn on. (Press S to give up.)'
            while (-not (Test-HotspotOn $manager)) {
                if ((Read-Key) -eq 'S') { throw 'The direct network did not start on this laptop.' }
                Start-Sleep -Milliseconds 500
            }
            $band = 'set in Windows Settings'
        }
        $directIp = Find-DirectAddress $before
        if (-not $directIp) { throw 'The direct network started, but Windows gave it no address.' }
        $server.DirectIp = $directIp
        $config = $manager.GetCurrentAccessPointConfiguration()

        Say "  The direct network is on. Band: $band" 'Green'
        Say '  On the OLD laptop, join this Wi-Fi network:'
        Write-Host "      Network:  $($config.Ssid)" -ForegroundColor White
        Write-Host "      Password: $($config.Passphrase)" -ForegroundColor White
        Say '  Then open this address and press Start speed test:'
        Write-Host "      http://${directIp}:$Port/$code" -ForegroundColor White
        Say '  (Press S here to skip.)'

        $watch = @{ Clients = 0; Next = [DateTime]::MinValue }
        $tick = {
            if ([DateTime]::Now -lt $watch.Next) { return }
            $watch.Next = [DateTime]::Now.AddSeconds(3)
            try {
                # Windows turns an unused hotspot off after a few minutes.
                if ($manager.TetheringOperationalState.ToString() -eq 'Off') {
                    Say '  The direct network turned itself off. Turning it back on...' 'Yellow'
                    Start-Hotspot $manager
                }
                if ($manager.ClientCount -gt $watch.Clients) { Say '  A device joined the direct network.' 'Green' }
                $watch.Clients = $manager.ClientCount
            } catch { Say "  $($_.Exception.Message)" 'DarkGray'; $watch.Next = [DateTime]::Now.AddSeconds(15) }
        }
        $t = Wait-SpeedTest $server 'direct' $tick
        if ($t) {
            $directRate = $t.Rate
            $cards = @($cards) + @(Get-CardInfo | Where-Object { $_ -match 'Direct' })
            Write-Host ''
            Say '  Optional: on the old laptop''s page, you can now send a real file too.'
            Say '  Press Enter here to finish.' 'White'
            while ($true) {
                $f = $null
                while ($server.Files.TryDequeue([ref]$f)) {
                    $line = '{0}: {1:N1} MB at {2}' -f $f.Name, ($f.Bytes / 1MB), (Format-Rate ($f.Bytes / [Math]::Max($f.Seconds, 0.001)))
                    $files += $line
                    Say "  Received $line" 'Green'
                }
                if ((Read-Key) -eq 'Enter') { break }
                & $tick
                Start-Sleep -Milliseconds 300
            }
        }
    } catch {
        Write-Host ''
        Say "Stopped: $($_.Exception.Message)" 'Red'
    } finally {
        Write-Host ''
        Say 'Cleaning up...'
        if ($server) { $server.Stop(); try { [DirectTestServer]::KeepAwake($false) } catch { } }
        if ($started) {
            try { if (Test-HotspotOn $manager) { Stop-Hotspot $manager } }
            catch { Say 'Could not turn the hotspot off. Turn it off in Settings > Network & internet > Mobile hotspot.' 'Yellow' }
            try { if ($originalBand) { Set-HotspotBand $manager $originalBand } }
            catch { Say 'Could not restore the hotspot''s band setting. You can change it in the same place.' 'Yellow' }
        }
        if ($ruleAdded) {
            try { Remove-NetFirewallRule -Name $RuleName }
            catch { Say "Could not remove the temporary firewall rule. Running this again will clear it." 'Yellow' }
        }
    }

    if ($homeRate -or $directRate) {
        $lines = @('Direct network test, ' + (Get-Date -Format 'yyyy-MM-dd HH:mm'), '')
        foreach ($row in @(, @('Home network  ', $homeRate)) + @(, @('Direct network', $directRate))) {
            if ($row[1]) { $lines += '{0}  {1,12}   500 GB would take about {2}' -f $row[0], (Format-Rate $row[1]), (Format-Estimate $row[1]) }
            else { $lines += '{0}  not measured' -f $row[0] }
        }
        $lines += @('', (Get-Verdict $homeRate $directRate), '', "Direct network band: $band", 'Network cards on this laptop:')
        $lines += @($cards | ForEach-Object { "  $_" })
        if ($files.Count) { $lines += @('Real files received:') + @($files | ForEach-Object { "  $_" }) }
        $lines += @('', 'These are network speeds. Copying many small files will be slower on either network.')
        Step 'RESULTS'
        $lines | ForEach-Object { Say "  $_" 'White' }
        $lines | Set-Content -LiteralPath $report -Encoding UTF8
        Write-Host ''
        Say "Saved on the desktop: $(Split-Path $report -Leaf)"
    }
    if ($started) { Say 'On the old laptop, switch back to your home Wi-Fi.' 'Yellow' }
}

if (-not (Test-Admin)) {
    Say 'Asking for administrator approval...'
    try { Start-Process -FilePath $env:SELF -Verb RunAs; Say 'Continue in the new window. You can close this one.' }
    catch { Say 'Administrator approval is needed to run this test.' 'Red' }
    return
}
Invoke-DirectTest
