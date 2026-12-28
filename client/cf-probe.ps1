# WIRED VPN 0.2.7 — какие адреса Cloudflare открываются из вашей сети (Windows; для Linux и macOS — cf-probe.sh)
#
#   powershell -ExecutionPolicy Bypass -File cf-probe.ps1 --domain notes.example.com --path /секретный-путь
#   powershell -ExecutionPolicy Bypass -File cf-probe.ps1 --write-clash clash.yaml       домен и путь возьмёт из профиля
#
# Для XHTTP и gRPC путь не нужен: проверяется, открывается ли через этот адрес сайт домена.
#
# Запускайте на своём компьютере с выключенным VPN. Сервер эту проверку не заменит: он в другой сети,
# а провайдеры закрывают разные адреса. Ничего, кроме файла из --write-clash, скрипт не меняет.
# Хватает встроенного PowerShell 5.1. Файл хранится в UTF-8 с BOM: без него 5.1 испортит русские буквы.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Те же списки, что в server.sh. Сети: https://www.cloudflare.com/ips-v4
$Seeds = "104.21.29.85 172.67.148.165 188.114.96.0 188.114.97.0 104.21.32.1 172.67.160.1"
$Nets = "173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22"
$TimeoutMs = 3000 # на один адрес
$Jobs = 32        # проверок одновременно
$Keep = 8         # столько адресов попадёт в профиль

$Usage = @'
Проверяет ответ сайта или Upgrade WebSocket через Cloudflare. Передачу данных VLESS не проверяет.
Запускайте с выключенным VPN.

  --domain ДОМЕН        домен VLESS
  --path /ПУТЬ          секретный путь WebSocket: в ссылке vless:// это path (%2F — это /).
                        Для XHTTP и gRPC не нужен: без него проверяется, открывается ли сайт домена
  --write-clash ФАЙЛ    оставить в профиле Clash только рабочие адреса, прежний файл сохранить как ФАЙЛ.bak.
                        --domain и --path тогда не нужны, они есть в профиле
  --force               менять профиль, даже если похоже, что VPN включён

Печатает рабочие адреса и задержку, быстрые сверху. Код выхода: 0 — есть рабочие, 1 — нет, 2 — ошибка.
'@

function Write-Note([string]$Text) { Write-Host $Text } # на экран, а не в вывод: там только адреса

function Invoke-Parallel([string]$Code, [object[]]$Items) { # один и тот же код для каждого набора параметров
    $pool = [runspacefactory]::CreateRunspacePool(1, $Jobs)
    $pool.Open()
    try {
        $tasks = foreach ($i in $Items) {
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            $null = $ps.AddScript($Code)
            foreach ($a in $i) { $null = $ps.AddArgument($a) }
            [pscustomobject]@{ Ps = $ps; Wait = $ps.BeginInvoke() }
        }
        foreach ($t in $tasks) { try { $t.Ps.EndInvoke($t.Wait) } catch { } finally { $t.Ps.Dispose() } }
    } finally { $pool.Close() }
}

# ---------- откуда берутся адреса ----------
# У 9.9.9.9 спрашиваем обычным DNS: по HTTPS он понимает только HTTP/2, а PowerShell 5.1 его не умеет.
# Подмены ответа провайдером бояться не надо: чужой адрес не пройдёт проверку сертификата
$DnsCode = {
    param($Kind, $Domain)
    if ($Kind -like 'https*') {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072 # TLS 1.2
        $r = [Net.HttpWebRequest]::Create("${Kind}?name=$Domain&type=A")
        $r.Proxy = $null; $r.Timeout = 4000; $r.Accept = 'application/dns-json'
        $a = $r.GetResponse()
        try { $text = (New-Object IO.StreamReader($a.GetResponseStream())).ReadToEnd() } finally { $a.Close() }
        [regex]::Matches($text, '"data": *"([0-9.]+)"') | ForEach-Object { $_.Groups[1].Value }
        return
    }
    if (-not (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue)) { return }
    function Ask($Name, $Type, $Server) { Resolve-DnsName -Name $Name -Type $Type -Server $Server -DnsOnly -QuickTimeout -ErrorAction SilentlyContinue }
    if ($Kind -eq 'quad9') { Ask $Domain A 9.9.9.9 | Where-Object IPAddress | ForEach-Object { $_.IPAddress }; return }
    # DNS-серверы самой зоны
    $z = $Domain; $ns = @()
    while (-not $ns -and $z.Contains('.')) {
        $ns = @(Ask $z NS 1.1.1.1 | Where-Object { $_.NameHost -like '*.cloudflare.com' } | Select-Object -First 2)
        $z = $z.Substring($z.IndexOf('.') + 1)
    }
    foreach ($s in $ns) { Ask $Domain A $s.NameHost | Where-Object IPAddress | ForEach-Object { $_.IPAddress } }
}

function ConvertTo-Number([string]$Ip) { $a = $Ip.Split('.'); (([long]$a[0] * 256 + [long]$a[1]) * 256 + [long]$a[2]) * 256 + [long]$a[3] }

function Get-Sample { # случайные адреса из сетей Cloudflare: больше из тех, где чаще отвечают сайты клиентов
    $rnd = New-Object Random
    foreach ($net in $Nets.Split(' ')) {
        $start, $len = $net.Split('/')
        $count = if ($net -match '^(104|172)') { 12 } elseif ($net -match '^(103\.21|162|188|190|198)') { 5 } else { 1 }
        for ($i = 0; $i -lt $count; $i++) {
            $v = (ConvertTo-Number $start) + [long][Math]::Floor($rnd.NextDouble() * [Math]::Pow(2, 32 - $len))
            '{0}.{1}.{2}.{3}' -f ($v -shr 24), (($v -shr 16) -band 255), (($v -shr 8) -band 255), ($v -band 255)
        }
    }
}

# Только сети Cloudflare. Без оранжевого облака домен указывает на сам сервер, а его IP здесь не нужен
function Test-Cloudflare([string]$Ip) {
    if ($Ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { return $false }
    $n = ConvertTo-Number $Ip
    foreach ($net in $Nets.Split(' ')) {
        $start, $len = $net.Split('/')
        if (($n -shr (32 - $len)) -eq ((ConvertTo-Number $start) -shr (32 - $len))) { return $true }
    }
    return $false
}

function Get-Candidate([string]$Domain, [string]$Text) { # $Text — профиль: что в нём уже есть
    $sources = 'https://1.1.1.1/dns-query', 'https://8.8.8.8/resolve', 'quad9', 'zone' | ForEach-Object { , @($_, $Domain) }
    $all = @(Invoke-Parallel $DnsCode $sources)
    $all += [regex]::Matches($Text, '(?m)^ +server: *["'']?([0-9.]+)["'']? *\r?$') | ForEach-Object { $_.Groups[1].Value }
    $all += $Seeds.Split(' ')
    $all += Get-Sample
    $all | Where-Object { Test-Cloudflare $_ } | Select-Object -Unique
}

# ---------- проверка ----------
# 101 — открылись и TLS с нашим доменом (сертификат проверяется), и WebSocket. Путь «/» — просто сайт.
# Соединение прямое, мимо системного прокси
$ProbeCode = {
    param($Ip, $Domain, $Path, $Ms)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $left = { [int][Math]::Max(1, $Ms - $clock.ElapsedMilliseconds) }
    $code = 0
    $tcp = New-Object Net.Sockets.TcpClient
    try {
        if ($tcp.ConnectAsync($Ip, 443).Wait($Ms)) {
            $tls = New-Object Net.Security.SslStream($tcp.GetStream(), $false)
            if ($tls.AuthenticateAsClientAsync($Domain).Wait((& $left))) {
                $ask = "GET $Path HTTP/1.1`r`nHost: $Domain`r`n"
                if ($Path -eq '/') { $ask += "Connection: close`r`n`r`n" }
                else { $ask += "Connection: Upgrade`r`nUpgrade: websocket`r`nSec-WebSocket-Version: 13`r`nSec-WebSocket-Key: d2lyZWQtdnBuLWNoZWNrIQ==`r`n`r`n" }
                $bytes = [Text.Encoding]::ASCII.GetBytes($ask)
                $tls.Write($bytes, 0, $bytes.Length)
                $buf = New-Object byte[] 64
                # Строка статуса может прийти несколькими чтениями.
                $offset = 0
                while ($offset -lt 12 -and $clock.ElapsedMilliseconds -lt $Ms) {
                    $got = $tls.ReadAsync($buf, $offset, $buf.Length - $offset)
                    if (-not $got.Wait((& $left)) -or $got.Result -eq 0) { break }
                    $offset += $got.Result
                }
                if ([Text.Encoding]::ASCII.GetString($buf, 0, $offset) -match '^HTTP/1\.1 (\d{3})') { $code = [int]$Matches[1] }
            }
        }
    } catch { } finally { $tcp.Close() }
    [pscustomobject]@{ Ip = $Ip; Code = $code; Ms = [int]$clock.ElapsedMilliseconds }
}

function Test-Address([string[]]$Ips, [string]$Domain, [string]$Path) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
    Invoke-Parallel $ProbeCode ($Ips | ForEach-Object { , @($_, $Domain, $Path, $TimeoutMs) })
}

function Get-Tunnel([string]$Domain) { # чем занят путь к Cloudflare, если это VPN. Иначе пусто
    if (Get-Command Find-NetRoute -ErrorAction SilentlyContinue) {
        try {
            $i = (Find-NetRoute -RemoteIPAddress 104.21.32.1 | Select-Object -First 1).InterfaceIndex
            $name = (Get-NetAdapter -InterfaceIndex $i).InterfaceDescription
            if ($name -match '\b(TUN|TAP)\b|TAP-|Tunnel|Wintun|WireGuard|Meta|VPN|WARP') { return $name }
        } catch { } # у модемных подключений адаптера нет, это не VPN
    }
    # Clash и sing-box подставляют вместо настоящих адресов 198.18.0.0/15
    try { if ([Net.Dns]::GetHostAddresses($Domain) -match '^198\.1[89]\.') { return 'fake-ip' } } catch { }
}

# ---------- профиль Clash ----------
$CfName = '["'']?vless-cf-\d+["'']?'

function Get-ProfileValue([string]$Text, [string]$Key) { # servername|network|path — значение у первого узла vless-cf-*
    $on = $false
    foreach ($line in $Text -split '\r?\n') {
        if ($line -match '^ *- name:') { if ($on) { return }; $on = $line -match "^ *- name: *$CfName *$"; continue }
        if ($on -and $line -match "^ *${Key}: *(.*?) *$") { return $Matches[1] -replace '["'']', '' }
    }
}

# Не размножать, например, отпечаток первого узла на весь список.
function Test-UniformNodes([string]$Text) {
    $nodes = [Collections.Generic.List[string]]::new()
    $node = $false
    foreach ($line in $Text -split '\r?\n') {
        $indent = $line.Length - $line.TrimStart(' ').Length
        if ($node -and (-not $line.Trim() -or $indent -le $depth)) { $node = $false }
        if ($line -match "^ *- name: *$CfName *$") {
            $depth = $indent
            $node = $true
            $nodes.Add('')
        } elseif ($node -and $line -notmatch '^ +server:') {
            $nodes[$nodes.Count - 1] += $line + "`n"
        }
    }
    foreach ($body in $nodes) { if ($body -cne $nodes[0]) { return $false } }
    return $true
}

# Узлы vless-cf-* заменяем копиями первого из них, меняются только имя и адрес. Так же списки в группах
function Update-Profile([string]$Text, [string[]]$Ips) {
    $nl = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $names = 1..$Ips.Count | ForEach-Object { "vless-cf-$_" }
    $out = New-Object Collections.Generic.List[string]
    $tpl = New-Object Collections.Generic.List[string]
    $node = $false; $done = $false; $listed = $false; $depth = 0
    $flush = {
        if (-not $done) {
            for ($i = 0; $i -lt $Ips.Count; $i++) {
                $out.Add(($tpl[0] -replace 'name:.*', "name: vless-cf-$($i + 1)"))
                for ($j = 1; $j -lt $tpl.Count; $j++) { $out.Add(($tpl[$j] -replace '^( +server:).*', "`$1 $($Ips[$i])")) }
            }
        }
    }
    foreach ($line in $Text -split '\r?\n') {
        $indent = $line.Length - $line.TrimStart(' ').Length
        if ($node) { # узел кончается там, где отступ не больше, чем у его «- name»
            if ($line.Trim() -and $indent -gt $depth) { if (-not $done) { $tpl.Add($line) }; continue }
            . $flush; $node = $false; $done = $true
        }
        if ($line -match "^ *- name: *$CfName *$") { $depth = $indent; $node = $true; if (-not $done) { $tpl.Add($line) }; continue }
        if ($line -match "^ *- *$CfName *$") {
            if (-not $listed) { foreach ($n in $names) { $out.Add((' ' * $indent) + "- $n") }; $listed = $true }
            continue
        }
        $listed = $false
        if ($line -match "^ *proxies: *\[.*$CfName" -and $line -match '^( *proxies: *\[)(.*)\]') {
            $head = $Matches[1]; $put = $false
            $items = foreach ($x in $Matches[2].Split(',')) {
                $x = $x.Trim()
                if ($x -notmatch "^$CfName$") { $x } elseif (-not $put) { $put = $true; $names }
            }
            $out.Add($head + ($items -join ', ') + ']')
            continue
        }
        $out.Add($line)
    }
    if ($node) { . $flush }
    $out -join $nl
}

function Select-Best([object[]]$Alive) { # до $Keep быстрых. Сначала не больше двух из одной сети: провайдер закрывает сетями
    $seen = @{}
    $pick = @($Alive | Where-Object { $n = $_.Ip -replace '\.\d+\.\d+$', ''; $seen[$n] = 1 + $seen[$n]; $seen[$n] -le 2 } | Select-Object -First $Keep)
    $pick += @($Alive | Where-Object { $pick -notcontains $_ } | Select-Object -First ($Keep - $pick.Count))
    $Alive | Where-Object { $pick -contains $_ } | ForEach-Object { $_.Ip }
}

# ---------- запуск ----------
function Invoke-Main([string[]]$Argv) {
    $script:Rc = 2
    $domain = ''; $path = ''; $file = ''; $text = ''; $force = $false
    for ($i = 0; $i -lt $Argv.Count; $i++) {
        $name = $Argv[$i] -replace '^-+', ''
        if ($name -eq 'force') { $force = $true; continue }
        if ($name -in 'help', 'h', '?') { Write-Note $Usage; $script:Rc = 0; return }
        if ($Argv[$i] -notlike '-*' -or $name -notin 'domain', 'path', 'write-clash') { throw "неизвестный параметр «$($Argv[$i])». Справка: --help" }
        if (++$i -ge $Argv.Count) { throw "после --$name нужно значение" }
        switch ($name) { 'domain' { $domain = $Argv[$i] } 'path' { $path = $Argv[$i] } 'write-clash' { $file = $Argv[$i] } }
    }
    if ($file) {
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "нет файла $file" }
        $file = (Resolve-Path -LiteralPath $file).ProviderPath
        $text = [IO.File]::ReadAllText($file)
        $d = Get-ProfileValue $text 'servername'; $p = Get-ProfileValue $text 'path'
        if ((Get-ProfileValue $text 'network') -in 'xhttp', 'grpc') { $p = '/' }
        if (-not $d -or -not $p) { throw "в $file нет узлов vless-cf-1, vless-cf-2… Возьмите свежий clash.yaml с сервера" }
        if (-not (Test-UniformNodes $text)) { throw 'профиль не изменён: настройки узлов vless-cf-* различаются. Для проверки без записи используйте --domain' }
        if (-not $domain) { $domain = $d }
        if (-not $path) { $path = $p }
    }
    if (-not $domain) { throw 'нужен --domain или --write-clash. Справка: --help' }
    $domain = $domain.ToLowerInvariant()
    $path = '/' + ($path -replace '^/', '')
    if ($domain -notmatch '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z0-9-]*[a-z0-9]$') { throw "это не домен: $domain" }
    if ($path -notmatch '^/[A-Za-z0-9/._~%-]*$') { throw "неправильный путь: $path" }
    # Какой код значит «работает». Сайт домена — это страница или переадресация
    if ($path -eq '/') { $good = 200, 302; $check = 'сайт домена, не сам VPN' } else { $good = @(101); $check = 'WebSocket' }
    if ($file -and ($d -cne $domain -or $p -cne $path)) { throw "в $file другой домен или путь. Уберите --domain и --path, они есть в профиле" }

    $vpn = Get-Tunnel $domain
    if ($vpn) {
        Write-Note "Похоже, включён VPN ($vpn). Тогда проверяется сеть VPN, а не вашего провайдера. Выключите его и повторите."
        if ($file -and -not $force) { throw 'профиль не изменён. Если это не VPN, добавьте --force' }
    }

    Write-Note "Собираю адреса для $domain"
    $list = @(Get-Candidate $domain $text)
    Write-Note "Проверяю адреса ($($list.Count)), это около 10 секунд. Что проверяется: $check"
    $results = @(Test-Address $list $domain $path)
    $alive = @($results | Where-Object { $_.Code -in $good } | Sort-Object Ms)

    if (-not $alive.Count) {
        $script:Rc = 1
        # Ответ есть, но не тот — дело не в провайдере
        $code = $results | Where-Object { $_.Code } | Group-Object Code | Sort-Object Count -Descending | Select-Object -First 1
        if ($code) { Write-Note "Cloudflare отвечает, но кодом $($code.Name) вместо $($good[0]). Проверьте --domain и --path, а на сервере: wired-vpn status" }
        else { Write-Note 'Ни один адрес не ответил. Запустите ещё раз: часть адресов каждый раз случайная. Если не поможет, нужен mieru' }
        if ($file) { Write-Note 'Профиль не изменён' }
        return
    }
    Write-Note "Ответили ($($alive.Count)). Передача данных VLESS не проверялась."
    $alive | ForEach-Object { '{0,-15} {1,5} мс' -f $_.Ip, $_.Ms }
    if (-not $file) { $script:Rc = 0; return }

    $best = @(Select-Best $alive)
    $new = Update-Profile $text $best
    if ([regex]::Matches($new, '(?m)^ *- name: vless-cf-\d+\r?$').Count -ne $best.Count -or
        $new -notmatch "(?m)^ *(proxies: \[.*|- )vless-cf-$($best.Count)([^0-9]|$)") {
        throw 'профиль не изменён: не узнаю его формат. Возьмите свежий clash.yaml с сервера'
    }
    Copy-Item -LiteralPath $file -Destination "$file.bak" -Force
    [IO.File]::WriteAllText($file, $new, (New-Object Text.UTF8Encoding($false)))
    $script:Rc = 0
    Write-Note "Адреса в профиле ($($best.Count)): $($best -join ' ')"
    Write-Note "Прежний файл: $file.bak. Внутри пароли, никому не показывайте"
}

if ($MyInvocation.InvocationName -ne '.') { # через точку файл подключают тесты
    try { Invoke-Main $args } catch { Write-Note "Ошибка: $($_.Exception.Message)"; $Rc = 2 }
    exit $Rc
}
