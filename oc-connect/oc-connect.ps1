#Requires -Version 5.1
<#
.SYNOPSIS
  OC-Connect - переключатель канала связи между двумя устройствами с OpenCode.

.DESCRIPTION
  Меняет URL MCP-моста (device-bridge) в конфиге OpenCode и при необходимости
  ужесточает правила firewall для портов OpenCode API и RDP.
  Режимы, адреса и имена правил берутся из oc-connect.config.json
  (образец: oc-connect.config.example.json).

.PARAMETER Mode    Режим: lan | private | hamachi | open (ключи из конфига)
.PARAMETER Config  Путь к конфигу (по умолчанию oc-connect.config.json рядом со скриптом)
.PARAMETER Test    Только проверить доступность, ничего не менять
.PARAMETER Auto    Автовыбор по профилю физической сети (Public -> open, иначе lan)
.PARAMETER HardenRdp  Также ужесточить правила RDP (3389) по allowedRemoteAddresses
.PARAMETER Status  Показать текущий режим и доступность

.EXAMPLE
  .\oc-connect.ps1 -Mode open

.EXAMPLE
  .\oc-connect.ps1 -Status
#>
param(
  [string]$Mode,
  [string]$Config = (Join-Path $PSScriptRoot 'oc-connect.config.json'),
  [switch]$Test,
  [switch]$Auto,
  [switch]$HardenRdp,
  [switch]$Status
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

if (-not (Test-Path $Config)) {
  throw "Конфиг не найден: $Config. Скопируйте oc-connect.config.example.json в oc-connect.config.json и заполните адреса."
}
$cfg = Get-Content $Config -Raw -Encoding UTF8 | ConvertFrom-Json
if (-not $cfg.opencodeConfigPath) { throw 'В конфиге не задан opencodeConfigPath' }
$ConfigPath = [Environment]::ExpandEnvironmentVariables($cfg.opencodeConfigPath)

$Peer = [ordered]@{}
foreach ($p in $cfg.modes.PSObject.Properties) { $Peer[$p.Name] = [string]$p.Value }
$Rdp = [ordered]@{}
if ($cfg.rdp) { foreach ($p in $cfg.rdp.PSObject.Properties) { $Rdp[$p.Name] = [string]$p.Value } }
$AllowedRanges = ($cfg.allowedRemoteAddresses -join ',')
$VpnRanges = if ($cfg.vpnRemoteAddresses) { ($cfg.vpnRemoteAddresses -join ',') } else { '' }

# защита от конфига, открывающего firewall всему миру
foreach ($range in (($AllowedRanges -split ',') + ($VpnRanges -split ','))) {
  $rg = "$range".Trim()
  if (-not $rg) { continue }
  if ($rg -in @('*', 'Any', 'LocalSubnet')) { throw "Небезопасный диапазон в конфиге: $rg" }
  if ($rg -match '^[^/]+/(\d+)$') {
    $pfx = [int]$Matches[1]
    if ($pfx -eq 0) { throw "Небезопасный диапазон в конфиге: $rg (открывает доступ всему миру)" }
    if ($rg.Contains(':')) { if ($pfx -lt 64) { Write-Warning "Широкий IPv6-диапазон $rg" } }
    elseif ($pfx -lt 24) { Write-Warning "Широкий диапазон $rg - по возможности сузьте до /24 или /32" }
  } elseif ($rg -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { Write-Warning "Нераспознанный диапазон: $rg" }
}
$ApiRule = $cfg.firewall.apiRuleName
$RdpRule = $cfg.firewall.rdpRuleName
$RdpGroup = $cfg.firewall.rdpGroup

function Write-Info($m) { Write-Host "[i] $m" -ForegroundColor Cyan }
function Write-Ok($m) { Write-Host "[+] $m" -ForegroundColor Green }
function Write-WarnMsg($m) { Write-Host "[!] $m" -ForegroundColor Yellow }

function Get-ConfigText {
  if (-not (Test-Path $ConfigPath)) { throw "Не найден конфиг OpenCode: $ConfigPath (проверьте opencodeConfigPath)" }
  Get-Content $ConfigPath -Raw -Encoding UTF8
}

function Get-CurrentUrl {
  $m = [regex]::Match((Get-ConfigText), '"REMOTE_OPENCODE_URL"\s*:\s*"([^"]*)"')
  if ($m.Success) { $m.Groups[1].Value } else { $null }
}

function Get-Password {
  $m = [regex]::Match((Get-ConfigText), '"REMOTE_OPENCODE_PASSWORD"\s*:\s*"([^"]*)"')
  if (-not $m.Success) { return $null }
  $v = $m.Groups[1].Value
  # поддержка штатной подстановки OpenCode {env:ИМЯ}
  $e = [regex]::Match($v, '^\{env:([A-Za-z_][A-Za-z0-9_]*)\}$')
  if ($e.Success) {
    $name = $e.Groups[1].Value
    $val = [Environment]::GetEnvironmentVariable($name)
    if (-not $val) { $val = [Environment]::GetEnvironmentVariable($name, 'User') }
    if (-not $val) { $val = [Environment]::GetEnvironmentVariable($name, 'Machine') }
    return $val
  }
  return $v
}

# Рекомендация режима по профилю активной физической сети:
# публичная (чужая) сеть -> open, доверенная домашняя -> lan.
function Get-RecommendedMode {
  $physical = Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' }
  if (-not $physical) { return 'open' }   # нет данных - безопасный выбор
  $known = $false
  foreach ($a in $physical) {
    $netProfile = Get-NetConnectionProfile -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue
    if (-not $netProfile) { continue }
    $known = $true
    if ($netProfile.NetworkCategory -eq 'Public') { return 'open' }
  }
  if (-not $known) { return 'open' }      # профиль неизвестен - безопасный выбор
  return 'lan'
}

function Set-CurrentUrl($url) {
  if ($url -notmatch '^https?://[^"\s\\]+$') { throw "Некорректный URL (кавычки/пробелы/бэкслеши недопустимы): $url" }
  $t = Get-ConfigText
  $count = ([regex]::Matches($t, '"REMOTE_OPENCODE_URL"')).Count
  if ($count -eq 0) {
    Write-WarnMsg 'REMOTE_OPENCODE_URL не найден в конфиге - ничего не изменено.'
    return $false
  }
  if ($count -gt 1) {
    throw "В конфиге $count MCP-серверов с REMOTE_OPENCODE_URL - не знаю, какой менять. Укажите URL вручную."
  }
  $new = [regex]::Replace($t, '("REMOTE_OPENCODE_URL"\s*:\s*")[^"]*(")', { param($m) $m.Groups[1].Value + $url + $m.Groups[2].Value })
  if ($new -ne $t) {
    Copy-Item $ConfigPath "$ConfigPath.bak" -Force
    [IO.File]::WriteAllText($ConfigPath, $new, (New-Object Text.UTF8Encoding $false))
  }
  return $true
}

function Test-Peer($url, $pw) {
  try {
    $auth = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("opencode:$pw"))
    $r = Invoke-WebRequest -Uri "$($url.TrimEnd('/'))/api/info" -Headers @{ Authorization = $auth } -UseBasicParsing -TimeoutSec 20
    $j = $r.Content | ConvertFrom-Json
    Write-Ok "API доступен: host=$($j.hostname)  version=$($j.version)  (HTTP $($r.StatusCode))"
    return $true
  } catch {
    Write-WarnMsg "API недоступен по $url : $($_.Exception.Message)"
    return $false
  }
}

function Show-ChannelSecurity($mode) {
  switch ($mode) {
    'lan' { Write-Info 'Канал LAN: прямой HTTP к адресу из конфига. Без шифрования - только доверенная локальная сеть.' }
    'private' { Write-Info 'Приватный VPN-канал (Radmin VPN и т.п.): трафик шифруется VPN-клиентом.' }
    'hamachi' { Write-Info 'Канал Hamachi: P2P VPN с шифрованием трафика.' }
    'open' { Write-Info 'Канал OpenTunnel: HTTPS через публичный релей, E2E-шифрование + пароль сервера. Для открытых сетей.' }
    default { Write-Info "Канал: $mode (пользовательский режим из конфига)" }
  }
}

function Invoke-Hardening {
  $admin = (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
  if (-not $admin) { Write-WarnMsg 'Нет прав администратора - правила firewall не изменены. Запустите от администратора для усиления защиты.'; return }
  if (-not $ApiRule) { Write-WarnMsg 'firewall.apiRuleName не задан в конфиге - правило API не трогаю.' }
  elseif ($Mode -eq 'open') {
    if (Get-NetFirewallRule -DisplayName $ApiRule -ErrorAction SilentlyContinue) {
      Disable-NetFirewallRule -DisplayName $ApiRule
      Write-Ok "Firewall '${ApiRule}': входящий порт закрыт (режим open работает исходящим соединением через туннель)"
    }
  } elseif (-not $AllowedRanges) {
    Write-WarnMsg 'allowedRemoteAddresses не задан в конфиге - firewall не ограничиваю.'
  } else {
    $r = Get-NetFirewallRule -DisplayName $ApiRule -ErrorAction SilentlyContinue
    if ($r) {
      if ($Mode -eq 'lan') {
        Enable-NetFirewallRule -DisplayName $ApiRule
        Set-NetFirewallRule -DisplayName $ApiRule -Profile Private -RemoteAddress ($AllowedRanges -split ',')
        Write-Ok "Firewall '${ApiRule}': профиль Private, разрешено $AllowedRanges"
      } else {
        if (-not $VpnRanges) { Write-WarnMsg 'vpnRemoteAddresses не задан - firewall для VPN-режима не меняю.' }
        else {
          Enable-NetFirewallRule -DisplayName $ApiRule
          Set-NetFirewallRule -DisplayName $ApiRule -Profile Any -RemoteAddress ($VpnRanges -split ',')
          Write-Ok "Firewall '${ApiRule}': только VPN-диапазоны $VpnRanges (Radmin/Hamachi имеют профиль Public)"
        }
      }
    } else {
      Write-WarnMsg "Правило firewall '${ApiRule}' не найдено - пропущено."
    }
  }
  if ($HardenRdp) {
    if (-not $AllowedRanges) { Write-WarnMsg 'allowedRemoteAddresses пуст - RDP-правила не меняю.' }
    else {
    $n = 0
    if ($RdpRule) {
      $rules = Get-NetFirewallRule -DisplayName $RdpRule -ErrorAction SilentlyContinue
      if ($rules) { $rules | Set-NetFirewallRule -Profile Any -RemoteAddress ($AllowedRanges -split ','); $n += @($rules).Count }
    }
    if ($RdpGroup) {
      $rules = Get-NetFirewallRule -Group $RdpGroup -ErrorAction SilentlyContinue
      if ($rules) { $rules | Set-NetFirewallRule -Profile Any -RemoteAddress ($AllowedRanges -split ','); $n += @($rules).Count }
    }
    if ($n -gt 0) { Write-Ok "RDP: ужесточено правил: $n" } else { Write-WarnMsg 'RDP-правила не найдены - ничего не изменено.' }
    }
  } else {
    Write-Info 'RDP-правила не менялись (для их ужесточения запустите с -HardenRdp).'
  }
}

function Show-Menu {
  Write-Host 'OC-Connect - переключение канала связи OpenCode'
  Write-Host '  1) LAN        2) Private VPN     3) Hamachi      4) OpenTunnel'
  Write-Host '  5) Статус     6) Проверить текущий канал           q) Выход'
  Write-Host "Рекомендуемый режим сейчас: $(Get-RecommendedMode)" -ForegroundColor DarkGray
}

# ---------------- main ----------------
if ($Status) {
  $cur = Get-CurrentUrl
  Write-Info "Текущий URL моста: $cur"
  $modeName = ($Peer.GetEnumerator() | Where-Object { $_.Value.TrimEnd('/') -eq ([string]$cur).TrimEnd('/') } | Select-Object -First 1).Key
  if ($modeName) { Write-Info "Режим: $modeName" }
  Write-Info "Рекомендация по текущей сети: $(Get-RecommendedMode)"
  $pw = Get-Password
  if (-not $cur) { Write-WarnMsg 'REMOTE_OPENCODE_URL не задан в конфиге.'; exit 1 }
  if (-not $pw) { Write-WarnMsg 'Пароль не найден - проверка API не выполнена.'; exit 1 }
  if (-not (Test-Peer $cur $pw)) { exit 1 }
  exit
}

if ($Auto) {
  $Mode = Get-RecommendedMode
  Write-Info "Автовыбор по профилю сети: $Mode"
}
if ($Mode) { $Mode = $Mode.ToLower() }

if (-not $Mode) {
  Show-Menu
  $choice = Read-Host 'Выбор'
  switch ($choice) {
    '1' { $Mode = 'lan' } '2' { $Mode = 'private' } '3' { $Mode = 'hamachi' } '4' { $Mode = 'open' }
    '5' { & $PSCommandPath -Status -Config $Config; exit }
    '6' {
      $cur = Get-CurrentUrl
      $pw = Get-Password
      if (-not $cur -or -not $pw) { Write-WarnMsg 'URL или пароль не заданы.'; exit 1 }
      if (-not (Test-Peer $cur $pw)) { exit 1 }
      exit
    }
    default { Write-Info 'Отменено.'; exit }
  }
}

if (-not $Peer.Contains($Mode)) { throw "Режим '$Mode' отсутствует в конфиге ($Config)." }
$url = $Peer[$Mode]
Show-ChannelSecurity $Mode
if ($Mode -ne 'open' -and $Rdp[$Mode]) { Write-Info "RDP к пиру: mstsc /v:$($Rdp[$Mode])" }

$pw = Get-Password
if ($Test) {
  if (-not $pw) { Write-WarnMsg 'Для -Test нужен пароль (REMOTE_OPENCODE_PASSWORD).'; exit 1 }
  if (-not (Test-Peer $url $pw)) { exit 1 }
  exit
}
if (-not $pw) { Write-WarnMsg 'Пароль не найден (REMOTE_OPENCODE_PASSWORD в opencode.json) - переключаю канал без проверки API.' }
elseif ($pw.Length -lt 16) { Write-WarnMsg 'Пароль короче 16 символов - смените его на длинный случайный.' }

$oldUrl = Get-CurrentUrl
if (Set-CurrentUrl $url) {
  Invoke-Hardening
  if ($oldUrl -ne $url) { Write-Info 'Конфиг MCP обновлён (OpenCode подхватывает изменения конфига на лету; если нет - перезапустите клиент).' }
  else { Write-Info "URL уже был $url - конфиг не изменён." }
  if ($pw) { [void](Test-Peer $url $pw) } else { Write-Info 'Проверка API пропущена: нет пароля.' }
} else {
  exit 1
}
