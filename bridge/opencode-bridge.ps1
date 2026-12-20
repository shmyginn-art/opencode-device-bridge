#Requires -Version 5.1
<#
.SYNOPSIS
  Мост к удалённому OpenCode-серверу по HTTP API (V2).

.DESCRIPTION
  Позволяет с ноутбука управлять агентом OpenCode на другом ПК:
  список сессий, отправка задачи, ожидание ответа, чтение сообщений.

.PARAMETER Server     URL сервера, напр. http://192.168.1.10:28894
.PARAMETER Password   Пароль сервера (или переменная окружения OPENCODE_PASSWORD)
.PARAMETER List       Показать сессии
.PARAMETER Session    ID сессии (ses_...)
.PARAMETER New        Создать сессию с заголовком
.PARAMETER Send       Текст задачи для агента
.PARAMETER SendFile   Файл с текстом задачи (UTF-8)
.PARAMETER NoRun      Только поставить в очередь (агент не запускается)
.PARAMETER Messages   Показать последние сообщения сессии
.PARAMETER Tail       Сколько сообщений показывать (по умолчанию 3)
.PARAMETER TimeoutSec Ожидание ответа агента (по умолчанию 300)

.EXAMPLE
  $env:OPENCODE_PASSWORD = "..."
  .\opencode-bridge.ps1 -Server http://192.168.1.10:28894 -List
  .\opencode-bridge.ps1 -Server http://192.168.1.10:28894 -Send "Собери проект и покажи ошибки"
  .\opencode-bridge.ps1 -Server http://192.168.1.10:28894 -Send "Продолжи" -Session ses_abc123
#>
param(
  [Parameter(Mandatory = $true)][string]$Server,
  [string]$Password = $env:OPENCODE_PASSWORD,
  [switch]$List,
  [string]$Session,
  [string]$New,
  [string]$Send,
  [string]$SendFile,
  [switch]$NoRun,
  [switch]$Messages,
  [ValidateRange(1, 100)][int]$Tail = 3,
  [ValidateRange(1, 3600)][int]$TimeoutSec = 300
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
if ($Server -notmatch '^https?://[^"\s\\]+$') { throw "Некорректный -Server URL: $Server" }
if ($Server -match '^http://' -and $Server -notmatch '^http://(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|2[56]\.)') { Write-Warning 'Basic-auth по HTTP на не-приватный адрес передаётся без шифрования' }
if (-not $Password) { throw 'Нужен -Password или переменная окружения OPENCODE_PASSWORD' }
$auth = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("opencode:$Password"))
$base = $Server.TrimEnd('/')

function Api([string]$Method, [string]$Path, $Body, [int]$Timeout = 60) {
  $p = @{ Method = $Method; Uri = "$base$Path"; Headers = @{ Authorization = $auth }; TimeoutSec = $Timeout; UseBasicParsing = $true }
  if ($null -ne $Body) {
    $json = $Body | ConvertTo-Json -Depth 10 -Compress
    $p.ContentType = 'application/json; charset=utf-8'
    $p.Body = [Text.Encoding]::UTF8.GetBytes($json)
  }
  try {
    $resp = Invoke-WebRequest @p
  } catch {
    $code = $null
    if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
    if ($code) {
      $hint = switch ($code) { 401 { ' (неверный пароль)' } 404 { ' (не найдено - проверьте ID)' } default { '' } }
      throw "HTTP $code$hint"
    }
    throw
  }
  $stream = $resp.RawContentStream
  if (-not $stream) { return $null }
  $stream.Position = 0
  $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)
  $text = $reader.ReadToEnd()
  $reader.Dispose()
  if ([string]::IsNullOrWhiteSpace($text)) { return $null }
  return ($text | ConvertFrom-Json)
}

function Get-Text($msg) {
  if ($msg.type -ne 'assistant') { return $null }
  $t = ($msg.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join "`n"
  if ([string]::IsNullOrWhiteSpace($t)) { return $null }
  return $t
}

function Show-Sessions {
  $resp = Api GET '/api/session?limit=15&order=desc'
  $resp.data | Sort-Object { if ($_.time) { $_.time.updated } else { 0 } } -Descending | Select-Object -First 15 id, title, @{n = 'updated'; e = { if ($_.time) { $_.time.updated } else { 0 } } } | Format-Table -AutoSize
}

function Show-Messages([string]$id) {
  if ($id -notmatch '^[A-Za-z0-9_-]+$') { throw "Некорректный ID сессии: $id" }
  $resp = Api GET "/api/session/$id/message?limit=$Tail&order=desc"
  $msgs = @($resp.data | Select-Object -First $Tail)
  [array]::Reverse($msgs)
  foreach ($m in $msgs) {
    if ($m.type -eq 'user') {
      $t = $m.text
      if (-not $t -and $m.content) { $t = ($m.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join "`n" }
      "--- user ---`n$t"
    }
    elseif ($m.type -eq 'assistant') {
      $t = Get-Text $m
      if ($t) { "--- assistant ---`n$t" }
    }
  }
}

$actions = @($List.IsPresent, $Messages.IsPresent, [bool]$Send, [bool]$New, [bool]$SendFile) | Where-Object { $_ }
if (@($actions).Count -gt 1) { throw 'Укажите что-то одно: -List, -Messages, -New, -Send или -SendFile' }

if ($List) { Show-Sessions; return }

if ($New) {
  $s = Api POST '/api/session' @{ title = $New }
  if (-not $s -or -not $s.data -or -not $s.data.id) { throw 'Сервер не вернул созданную сессию' }
  if ($s.data.id -notmatch '^[A-Za-z0-9_-]+$') { throw 'Некорректный ID сессии от сервера' }
  "Created: $($s.data.id)  $($s.data.title)"
  return
}

if ($Messages) {
  if (-not $Session) { throw 'Для -Messages нужен -Session <id>' }
  Show-Messages $Session
  return
}

if ($SendFile) {
  if (-not (Test-Path $SendFile)) { throw "Файл задачи не найден: $SendFile" }
  $Send = Get-Content $SendFile -Raw -Encoding UTF8
  if ([string]::IsNullOrWhiteSpace($Send)) { throw "Файл задачи пуст: $SendFile" }
}

if ($Send) {
  if ($Session -and $Session -notmatch '^[A-Za-z0-9_-]+$') { throw "Некорректный ID сессии: $Session" }
  if (-not $Session) {
    $title = if ($Send.Length -gt 60) { $Send.Substring(0, 60) } else { $Send }
    $s = Api POST '/api/session' @{ title = $title }
    if (-not $s -or -not $s.data -or -not $s.data.id) { throw 'Сервер не вернул созданную сессию' }
    if ($s.data.id -notmatch '^[A-Za-z0-9_-]+$') { throw 'Некорректный ID сессии от сервера' }
    $Session = $s.data.id
    "Session: $Session"
  }
  $beforeId = $null
  $b = Api GET "/api/session/$Session/message?limit=1&order=desc&type=assistant"
  if ($b -and $b.data) { $beforeId = $b.data[0].id }
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  $body = @{ text = $Send }
  if ($NoRun) { $body.resume = $false }
  Api POST "/api/session/$Session/prompt" $body | Out-Null
  if ($NoRun) { 'Queued (agent not started).'; return }
  'Waiting for agent...'
  $remain = [Math]::Max(5, [int]($deadline - (Get-Date)).TotalSeconds)
  try { Api POST "/api/experimental/session/$Session/wait" $null $remain | Out-Null }
  catch {
    if ($_.Exception.Message -match 'HTTP (401|403)') { throw }
    if ($_.Exception.Message -match 'HTTP 404') { Write-Warning 'wait недоступен (404) - опрашиваю сообщения' }
    else { Write-Warning "Ожидание прервано: $($_.Exception.Message). Проверьте: -Messages -Session $Session" }
  }
  # ждём НОВОГО финального assistant-сообщения (промежуточные шаги с tool-calls пропускаем)
  $finalMsg = $null
  $fallback = $null
  $pollErr = $null
  do {
    try {
      $remain = [Math]::Max(5, [int]($deadline - (Get-Date)).TotalSeconds)
      $resp = Api GET "/api/session/$Session/message?limit=10&order=desc&type=assistant" $null $remain
      $pollErr = $null
      foreach ($m in $resp.data) {
        if ($m.id -eq $beforeId) { break }
        if (-not $fallback -and (Get-Text $m)) { $fallback = $m }
        if ($m.finish -and $m.finish -ne 'tool-calls') { $finalMsg = $m; break }
      }
    } catch {
      if ($_.Exception.Message -match 'HTTP (401|403)') { throw }
      $pollErr = $_  # временная ошибка - повторяем до дедлайна, но запомним причину
    }
    if ($finalMsg -or (Get-Date) -ge $deadline) { break }
    Start-Sleep -Milliseconds 1500
  } while ($true)
  if (-not $finalMsg -and -not $fallback -and $pollErr) { Write-Warning "Опрос сообщений: $($pollErr.Exception.Message)" }
  $last = if ($finalMsg) { $finalMsg } else { $fallback }
  $text = if ($last) { Get-Text $last } else { $null }
  "=== reply ($Session) ==="
  if ($last -and $last.finish -eq 'error' -and $last.error) {
    $errText = (@($last.error) | ConvertTo-Json -Compress -Depth 3) -join ' '
    "(агент завершился с ошибкой: $errText)"
  } elseif ($text) { $text } else { '(нет текстового ответа - смотрите -Messages)' }
  return
}

Show-Sessions
