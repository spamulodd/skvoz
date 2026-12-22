param(
    [int]$Port = 8765
)

$ErrorActionPreference = "Continue"
$Router = "192.168.1.1"
$RuleName = "Skvoz temporary client diagnostics"

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Administrator)) {
    $args = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Port $Port"
    Start-Process powershell.exe -Verb RunAs -ArgumentList $args
    exit
}

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$report = New-Object Text.StringBuilder

function Add-Line([string]$Text = "") {
    [void]$report.AppendLine($Text)
    Write-Host $Text
}

function Add-Command([string]$Title, [scriptblock]$Command) {
    Add-Line ""
    Add-Line "=== $Title ==="
    try {
        $value = & $Command 2>&1 | Out-String -Width 240
        Add-Line $value.TrimEnd()
    }
    catch {
        Add-Line ("ERROR: " + $_.Exception.Message)
    }
}

function Resolve-Test([string]$HostName, [string]$Server = "") {
    try {
        $params = @{
            Name        = $HostName
            Type        = "A"
            ErrorAction = "Stop"
        }
        if ($Server) { $params.Server = $Server }
        $ips = @(Resolve-DnsName @params |
            Where-Object IPAddress |
            Select-Object -ExpandProperty IPAddress -Unique)
        if ($ips.Count) { return ($ips -join ",") }
        return "NO_A"
    }
    catch {
        return "ERROR:$($_.Exception.Message)"
    }
}

function Curl-Test([string]$Name, [string]$Url) {
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if (-not $curl) {
        return "$Name|NO_CURL"
    }
    $format = "$Name|http=%{http_code}|time=%{time_total}|remote=%{remote_ip}|error=%{errormsg}"
    $result = & curl.exe -sS -L -o NUL -w $format `
        --connect-timeout 5 --max-time 15 $Url 2>&1
    return ($result -join " ")
}

Add-Line "SKVOZ CLIENT DIAGNOSTICS"
Add-Line ("generated=" + (Get-Date -Format o))
Add-Line ("computer=" + $env:COMPUTERNAME)
Add-Line ("user=" + $env:USERNAME)
Add-Line ("windows=" + [Environment]::OSVersion.VersionString)

Add-Command "ACTIVE ADAPTERS" {
    Get-NetAdapter |
        Where-Object Status -eq "Up" |
        Select-Object Name, InterfaceDescription, Status, LinkSpeed, MacAddress |
        Format-Table -AutoSize
}

Add-Command "IP / MTU" {
    Get-NetIPConfiguration |
        Where-Object IPv4Address |
        Select-Object InterfaceAlias,
            @{n = "IPv4"; e = { $_.IPv4Address.IPAddress }},
            @{n = "Gateway"; e = { $_.IPv4DefaultGateway.NextHop }},
            @{n = "DNS"; e = { $_.DNSServer.ServerAddresses -join "," }} |
        Format-Table -AutoSize
    Get-NetIPInterface -AddressFamily IPv4 |
        Where-Object ConnectionState -eq "Connected" |
        Select-Object InterfaceAlias, NlMtu, InterfaceMetric, Dhcp |
        Format-Table -AutoSize
}

Add-Command "DEFAULT ROUTES" {
    Get-NetRoute -DestinationPrefix "0.0.0.0/0" |
        Sort-Object RouteMetric |
        Select-Object InterfaceAlias, NextHop, RouteMetric, State |
        Format-Table -AutoSize
}

Add-Command "PROXY / DOH" {
    netsh winhttp show proxy
    Get-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings" |
        Select-Object ProxyEnable, ProxyServer, AutoConfigURL |
        Format-List
    Get-DnsClientDohServerAddress -ErrorAction SilentlyContinue |
        Format-Table ServerAddress, AllowFallbackToUdp, AutoUpgrade, DohTemplate -AutoSize
}

Add-Command "BROWSER QUIC POLICIES" {
    foreach ($path in @(
        "HKLM:\SOFTWARE\Policies\Google\Chrome",
        "HKCU:\SOFTWARE\Policies\Google\Chrome",
        "HKLM:\SOFTWARE\Policies\Microsoft\Edge",
        "HKCU:\SOFTWARE\Policies\Microsoft\Edge"
    )) {
        if (Test-Path $path) {
            Get-ItemProperty $path |
                Select-Object PSPath, QuicAllowed, DnsOverHttpsMode |
                Format-List
        }
    }
    Get-CimInstance Win32_Process |
        Where-Object Name -match "chrome|msedge|firefox" |
        Select-Object Name, ProcessId, CommandLine |
        Format-List
}

$hosts = @(
    "www.youtube.com",
    "youtubei.googleapis.com",
    "yt3.googleusercontent.com",
    "i.ytimg.com",
    "redirector.googlevideo.com",
    "www.twitch.tv",
    "gql.twitch.tv",
    "usher.ttvnw.net",
    "live-video.net",
    "api.telegram.org",
    "sponsor.ajay.app"
)

Add-Line ""
Add-Line "=== DNS COMPARISON ==="
Add-Line "host|system|router"
foreach ($hostName in $hosts) {
    Add-Line "$hostName|$(Resolve-Test $hostName)|$(Resolve-Test $hostName $Router)"
}

Add-Command "ROUTER REACHABILITY" {
    Test-NetConnection $Router -Port 53 -InformationLevel Detailed
    Test-NetConnection $Router -Port 81 -InformationLevel Detailed
}

Add-Line ""
Add-Line "=== HTTPS TESTS ==="
$tests = @(
    @("youtube", "https://www.youtube.com/generate_204"),
    @("youtube_api", "https://youtubei.googleapis.com/"),
    @("youtube_avatar", "https://yt3.googleusercontent.com/"),
    @("youtube_img", "https://i.ytimg.com/"),
    @("twitch", "https://www.twitch.tv/"),
    @("twitch_gql", "https://gql.twitch.tv/gql"),
    @("twitch_usher", "https://usher.ttvnw.net/"),
    @("telegram", "https://api.telegram.org/"),
    @("sponsorblock", "https://sponsor.ajay.app/api/status")
)
foreach ($test in $tests) {
    Add-Line (Curl-Test $test[0] $test[1])
}

Add-Command "CURL FEATURES" {
    curl.exe --version
}

Add-Command "DNS CACHE (MEDIA)" {
    Get-DnsClientCache |
        Where-Object Entry -match "youtube|googlevideo|ytimg|twitch|ttvnw|telegram|ajay" |
        Select-Object Entry, Type, Data, Status |
        Format-Table -AutoSize
}

$lanIp = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object {
        $_.IPAddress -like "192.168.1.*" -and
        $_.IPAddress -ne $Router
    } |
    Select-Object -First 1 -ExpandProperty IPAddress

if (-not $lanIp) {
    Add-Line "ERROR: no 192.168.1.x address; report saved locally only."
    $path = Join-Path $env:TEMP "skvoz-client-diag.txt"
    [IO.File]::WriteAllText($path, $report.ToString(), [Text.Encoding]::UTF8)
    Write-Host "Report: $path"
    Read-Host "Press Enter to close"
    exit 1
}

$path = Join-Path $env:TEMP "skvoz-client-diag.txt"
[IO.File]::WriteAllText($path, $report.ToString(), [Text.Encoding]::UTF8)

try {
    Remove-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName $RuleName -Direction Inbound -Action Allow `
        -Protocol TCP -LocalPort $Port -RemoteAddress "192.168.1.0/24" `
        -Profile Any | Out-Null

    $listener = [Net.Sockets.TcpListener]::new(
        [Net.IPAddress]::Parse($lanIp), $Port)
    $listener.Start()
    Write-Host ""
    Write-Host "READY: http://${lanIp}:$Port/"
    Write-Host "Tell this address to the person diagnosing the router."
    Write-Host "Leave this window open. Press Ctrl+C when finished."

    while ($true) {
        $client = $listener.AcceptTcpClient()
        try {
            $stream = $client.GetStream()
            $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::ASCII)
            [void]$reader.ReadLine()
            while ($reader.ReadLine()) { }

            $body = [Text.Encoding]::UTF8.GetBytes($report.ToString())
            $header = "HTTP/1.1 200 OK`r`n" +
                "Content-Type: text/plain; charset=utf-8`r`n" +
                "Content-Length: $($body.Length)`r`n" +
                "Cache-Control: no-store`r`n" +
                "Connection: close`r`n`r`n"
            $head = [Text.Encoding]::ASCII.GetBytes($header)
            $stream.Write($head, 0, $head.Length)
            $stream.Write($body, 0, $body.Length)
        }
        finally {
            $client.Close()
        }
    }
}
finally {
    if ($listener) { $listener.Stop() }
    Remove-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue
}
