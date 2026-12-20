# OpenCode Device Bridge

> **Для OpenCode** — проект рассчитан на работу с [OpenCode](https://opencode.ai) (v2).

> **Как ставить?**
> - **Если вы агент OpenCode**: откройте `docs/PROMPT.md` — там готовый пошаговый промт. Замените плейсхолдеры `<...>`, выполните шаги, в конце проверьте `/api/info` и тестовый вызов `remote_sessions`. Пароль берите из `$env:OC_PW` и не печатайте его.
> - **Если вы человек**: выполните раздел «Установка» ниже (сервер → MCP-мост → опционально oc-connect). Проверка: `opencode mcp list` → `device-bridge connected`.

Набор инструментов, чтобы связать два (или больше) устройства с OpenCode: обмен командами
и выводами между агентами, переключение канала связи и доступ к сессиям удалённого сервера.

## Состав

```
mcp-bridge/      MCP-сервер "device-bridge" - обёртка над HTTP API удалённого OpenCode
bridge/          opencode-bridge.ps1 - CLI-мост (список сессий, отправка задачи, чтение ответа)
oc-connect/      oc-connect.ps1 - переключатель канала (LAN / VPN / Tunnel) + hardening firewall
docs/PROMPT.md   готовый промт для агента: установка и настройка на новой паре устройств
```

## Архитектура

```
Устройство A (клиент)                          Устройство B (сервер OpenCode)
┌──────────────────────┐   HTTP API (basic)  ┌──────────────────────┐
│ OpenCode             │ ──────────────────► │ opencode serve :<порт>│
│  └ MCP device-bridge │   /api/session/...  │  └ сессии, агенты     │
└──────────────────────┘                     └──────────────────────┘
        ▲ канал: LAN | Radmin/Hamachi VPN | OpenTunnel (HTTPS, E2E)
```

Один сервер = одно хранилище сессий. Клиенты (несколько устройств) подключаются к нему и
видят одни и те же сессии. MCP-мост позволяет агенту на устройстве A вызывать агента на
устройстве B как инструмент: отправить задачу и получить ответ.

Важно: инструменты выполняются на удалённом сервере B от его имени (с его правами), а не
только читают ответы. Если на B включены запросы разрешений (`ask`), вызов может «зависнуть»
до `timeout_sec`, пока никто не подтвердит действие в интерфейсе на B.

## Требования

- OpenCode v2 на обоих устройствах ([установка OpenCode](https://opencode.ai/docs/))
- Node.js 20+ (проверено на Node 26)
- Windows для `oc-connect.ps1` и `opencode-bridge.ps1` (MCP-сервер кроссплатформенный)

## Установка

### 1. Сервер на устройстве B (то, к которому подключаемся)

```powershell
# слушать сеть, а не только localhost, и задать пароль
opencode service set hostname 0.0.0.0
opencode service set password "<длинный-случайный-пароль>"
opencode service start
opencode service status   # покажет URL и порт
```

Порты: у фонового сервиса на Windows по умолчанию **28894**, на macOS/Linux/WSL – **49374**;
у `opencode serve` – **4096**, если не указать иное.

Разрешите порт в firewall (от администратора) — **только для нужных подсетей**, не для всего интернета
(шаг для Windows; на macOS/Linux используйте `ufw`/`firewalld`):

```powershell
# вариант: доверенные подсети (LAN + VPN), профиль Private
New-NetFirewallRule -DisplayName "OpenCode API 28894" -Direction Inbound -Protocol TCP -LocalPort 28894 `
  -Action Allow -Profile Private -RemoteAddress "192.168.1.0/24","10.0.0.0/8"
```

Если нужно принимать подключения из VPN-сетей с профилем Public (Radmin/Hamachi), добавьте их диапазоны
в `-RemoteAddress` (например `"26.0.0.0/8","25.0.0.0/8"`) и укажите `-Profile Any` (или `Private,Public`) —
иначе правило с `-Profile Private` не пропустит VPN-трафик. `oc-connect.ps1`, запущенный на сервере,
применит `allowedRemoteAddresses` из конфига к правилу API; на клиенте правило API обычно отсутствует и шаг пропускается.

### 2. MCP-мост на устройстве A (клиент)

```powershell
cd mcp-bridge
npm install
```

Зарегистрируйте MCP-сервер в OpenCode. Пароль лучше передавать через переменную окружения
ОС и подстановку `{env:...}`, чтобы он не оказался в истории команд:

```powershell
# задайте переменную в системе (один раз) и перезапустите терминал
[Environment]::SetEnvironmentVariable('REMOTE_OPENCODE_PASSWORD','<пароль-сервера-B>','User')

opencode mcp add device-bridge --global `
  --env REMOTE_OPENCODE_URL=http://<IP-или-URL-сервера-B>:28894 `
  --env REMOTE_OPENCODE_PASSWORD="{env:REMOTE_OPENCODE_PASSWORD}" `
  -- node "<абсолютный путь к репозиторию>\mcp-bridge\server.mjs"
```

Примечание: `opencode mcp add` записывает env-значения в `opencode.json`; вариант с `{env:...}`
не хранит сам секрет в файле. Важно: подстановку `{env:...}` выполняет сам сервер OpenCode, и
фоновый сервис не наследует новые переменные окружения - после установки переменной выполните
`opencode service restart`. Альтернатива - `opencode service set env REMOTE_OPENCODE_PASSWORD "<пароль>"`,
но учтите: она сохраняет пароль в открытом виде в `service.json`. Если сервер жалуется на версию
протокола MCP, оставьте `"protocol": "auto"` (значение по умолчанию) или укажите `"legacy"` /
`"2026-07-28"` в зависимости от сообщения сервера.

Итоговый фрагмент в `opencode.json` выглядит так:

```json
"mcp": {
  "servers": {
    "device-bridge": {
      "type": "local",
      "command": ["node", "C:\\path\\to\\mcp-bridge\\server.mjs"],
      "environment": {
        "REMOTE_OPENCODE_URL": "http://192.168.1.10:28894",
        "REMOTE_OPENCODE_PASSWORD": "{env:REMOTE_OPENCODE_PASSWORD}"
      }
    }
  }
}
```

### 3. Переключатель каналов (опционально, Windows)

```powershell
cd oc-connect
Copy-Item oc-connect.config.example.json oc-connect.config.json
# отредактируйте адреса в oc-connect.config.json
.\oc-connect.ps1 -Status
```

`oc-connect.ps1` меняет URL MCP-моста в вашем `opencode.json` (по умолчанию
`%USERPROFILE%\.config\opencode\opencode.json`, задаётся `opencodeConfigPath` в конфиге; допускается `opencode.jsonc`).
Запускать его можно на любом устройстве: на клиенте он переключает, к какому серверу обращается мост,
а на сервере (с правами администратора) дополнительно ужесточает firewall-правила; правила RDP
трогаются только с флагом `-HardenRdp`. Параметры: `-Mode`, `-Config`, `-Test`, `-Auto`, `-HardenRdp`, `-Status`.
URL туннеля для режима `open` выдаёт `opencode pair --remote` на сервере
(или его можно увидеть в `opencode service status` → urls с `opentunnel.xyz`).

Поля `oc-connect.config.json`:

| Поле | Назначение |
|---|---|
| `opencodeConfigPath` | путь к `opencode.json` клиента |
| `modes` | адреса сервера по режимам (`lan`, `private`, `hamachi`, `open`) |
| `rdp` | адреса RDP по режимам (для подсказки `mstsc`) |
| `allowedRemoteAddresses` | подсети, которым разрешён доступ к API/RDP |
| `vpnRemoteAddresses` | подсети VPN-адаптеров (для режимов `private`/`hamachi`) |
| `firewall.apiRuleName` / `rdpRuleName` / `rdpGroup` | имена правил Windows Firewall |

Примечание: `oc-connect.ps1` использует модули NetSecurity/NetAdapter (Windows 8+/Server 2012+).
Для VPN-диапазонов по возможности указывайте точные адреса пиров (`/32`), а не целые `/8`.

## Использование

### MCP-инструменты (в сессии OpenCode устройства A)

Агент получает namespace `device-bridge` с инструментами:

- `remote_sessions({limit})` - последние сессии удалённого сервера
- `remote_send({prompt, session?, title?, wait?, timeout_sec?})` - отправить задачу агенту и вернуть ответ
- `remote_messages({session, tail?})` - последние сообщения сессии

Пример вызова из Code Mode агента:

```js
await tools["device-bridge"].remote_send({ prompt: "Собери проект и покажи ошибки", timeout_sec: 300 })
```

### CLI-мост

Пароль можно передать параметром или через переменную окружения `OPENCODE_PASSWORD`:

```powershell
$env:OPENCODE_PASSWORD = "<пароль>"
.\bridge\opencode-bridge.ps1 -Server http://192.168.1.10:28894 -List
.\bridge\opencode-bridge.ps1 -Server http://192.168.1.10:28894 -Send "Проверь логи"
.\bridge\opencode-bridge.ps1 -Server http://192.168.1.10:28894 -Send "Продолжи" -Session ses_...
.\bridge\opencode-bridge.ps1 -Server http://192.168.1.10:28894 -Session ses_... -Messages
```

### Переключатель каналов

```powershell
.\oc-connect\oc-connect.ps1 -Mode open          # переключить мост на канал open
.\oc-connect\oc-connect.ps1 -Mode open -Test    # только проверить
.\oc-connect\oc-connect.ps1 -Auto               # автовыбор: Public сеть -> open, иначе lan
.\oc-connect\oc-connect.ps1 -Mode lan -HardenRdp # + ужесточить RDP-правила
.\oc-connect\oc-connect.ps1 -Status
```

Если PowerShell блокирует запуск скриптов (политика `Restricted`):

```powershell
Set-ExecutionPolicy RemoteSigned -Scope CurrentUser
# или разово: powershell -ExecutionPolicy Bypass -File .\oc-connect.ps1 -Status
```

## Безопасность

- Доступ к API всегда защищён паролем сервера (basic-auth). Используйте длинный случайный пароль (16+).
- Basic-auth по HTTP не шифрует трафик: в недоверенной сети используйте VPN или HTTPS-туннель.
- Firewall ограничивайте подсетями (`-RemoteAddress`), не открывайте порт всему интернету.
- `oc-connect.ps1` при смене режима ограничивает firewall только указанными подсетями
  (`allowedRemoteAddresses`); правила RDP меняются только с `-HardenRdp`.
- Не публикуйте URL туннеля и пароли; меняйте пароль при подозрении на утечку.

## Ограничения

- Один сервер = одно хранилище сессий: переключение URL моста не «сливает» сессии двух серверов.
- Для обратного доступа по LAN сервер на принимающем устройстве должен слушать `0.0.0.0`
  (смена `hostname` останавливает сервис OpenCode — затем выполните `opencode service start`).
- `oc-connect.ps1` работает на Windows (PowerShell 5.1+).

## Диагностика

```powershell
Test-NetConnection <IP> -Port 28894                                        # порт доступен?
$env:OPENCODE_PASSWORD = "<пароль>"
curl.exe -u "opencode:$env:OPENCODE_PASSWORD" http://<IP>:28894/api/info  # 200 и JSON?
opencode mcp list                                                         # статус MCP-сервера
Get-NetFirewallRule -DisplayName "OpenCode API 28894" | Get-NetFirewallAddressFilter   # какие адреса разрешены
```

Параметры CLI-моста: `-Server`, `-Password` (или `$env:OPENCODE_PASSWORD`), `-List`, `-New "<заголовок>"`,
`-Send "<текст>"`, `-SendFile <путь>` (текст задачи из файла), `-Session <id>`, `-Messages`, `-Tail <N>`,
`-NoRun` (только поставить в очередь), `-TimeoutSec <сек>`.

- `401` - пароль неверный. `000`/timeout - канал/сеть/firewall.
- Сразу после `opencode service restart` команда `opencode mcp list` может временно показать
  `No MCP servers configured` - подождите пару секунд и повторите.
- Частые препятствия: `node` должен быть в PATH сервиса OpenCode; при политике `Restricted`
  блокируются `npm.ps1` и `opencode.ps1` - вызывайте `npm.cmd` / `opencode.cmd`; чистая установка зависимостей - `npm ci`.
  Проверено на OpenCode v2.x (эндпоинт `/api/experimental/.../wait` - экспериментальный, без гарантий).
- MCP `failed: ... protocol` - попробуйте `"protocol": "legacy"` в конфиге сервера.
- MCP `failed: ... нужны REMOTE_OPENCODE_URL и REMOTE_OPENCODE_PASSWORD` - пароль не дошёл до сервера:
  проверьте `opencode service set env REMOTE_OPENCODE_PASSWORD` или перезапустите сервис после смены переменной.

## Удаление и откат

- **MCP-мост**: удалите запись `mcp.servers.device-bridge` из `opencode.json` вручную (`opencode mcp` не имеет подкоманды удаления), затем перезапустите клиент.
- **Firewall**: `Remove-NetFirewallRule -DisplayName "OpenCode API 28894"` (и RDP-правила, если вы их меняли через `-HardenRdp`).
- **oc-connect** перед изменением URL создаёт `opencode.json.bak` — вернуть прежний конфиг можно копированием `.bak` поверх оригинала.
- **Пароль**: `opencode service set password "<новый>"`, затем обновите переменную окружения моста и перезапустите сервис.

Пароль для проверки API `oc-connect` берёт из значения `REMOTE_OPENCODE_PASSWORD` в конфиге моста (поддерживается `{env:...}` с поиском в process → User → Machine scope). Таймаут: `remote_send`/`-TimeoutSec` (макс. 3600 с) может вернуть частичный результат (последний ответ без завершения), задача на сервере при этом продолжает выполняться.

Учтите: логин basic-auth всегда `opencode` (фиксирован в коде) — в `curl -u` указывайте `opencode:<пароль>`. В режиме `open` входящее правило API на машине, где запущен скрипт, отключается (туннель работает исходящим соединением): LAN-доступ других устройств к этому серверу пропадёт, пока режим не сменить. `-Auto` применяет режим сразу (в Public-сети переключит на `open` и отключит правило) — используйте его, если такое поведение ожидаемо. Ручной `-Mode lan` в сети с профилем `Public` оставит правило API в профиле `Private` (входящий LAN-доступ из такой сети не откроется) — для чужих сетей выбирайте `open`.

## Лицензия

MIT - см. [LICENSE](LICENSE).
