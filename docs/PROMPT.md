# Промт для установки и настройки (скопируйте агенту)

Замените значения в `<...>` перед запуском. Промт рассчитан на агента OpenCode с доступом
к терминалу на обоих устройствах (или выполняйте шаги на каждом устройстве отдельно).

Аннотации для агента:
- Всё, что в `<...>`, подставляйте из окружения задачи; пароль берите из `$env:OC_PW`.
- Критерий успеха: `opencode mcp list` показывает `device-bridge connected` и вызов
  `remote_sessions` на клиенте возвращает сессии сервера.
- Если шаг не удался: остановитесь, покажите команду и полный текст ошибки, ничего не «обходя».

```text
Задача: установить и настроить OpenCode Device Bridge между двумя устройствами.

Контекст:
- Устройство-СЕРВЕР: <HOST или IP, напр. 192.168.1.10> (на нём работают все сессии OpenCode)
- Устройство-КЛИЕНТ: <это устройство, где ты сейчас>
- Пароль сервера OpenCode: пользователь заранее задал его в переменной окружения OC_PW.
  Не запрашивай пароль у пользователя и не печатай его; в командах используй $env:OC_PW.
  Если $env:OC_PW пуст - остановись и попроси пользователя задать переменную.
- Репозиторий проекта: <путь к папке opencode-device-bridge>

Шаги:
1. На СЕРВЕРЕ: `opencode service set hostname 0.0.0.0` (смена hostname останавливает сервис),
   `opencode service set password $env:OC_PW`, `opencode service start`, `opencode service status`
   (запомни порт: Windows-сервис 28894, macOS/Linux/WSL 49374, `opencode serve` 4096 по умолчанию).
2. На СЕРВЕРЕ (от администратора): разреши порт TCP только для доверенных подсетей:
   New-NetFirewallRule -DisplayName "OpenCode API <порт>" -Direction Inbound -Protocol TCP `
     -LocalPort <порт> -Action Allow -Profile Private -RemoteAddress "192.168.1.0/24","10.0.0.0/8"
   (замени подсети на свои; если сервер должен принимать из VPN с профилем Public -
   добавь диапазоны VPN и укажи -Profile Any)
3. На КЛИЕНТЕ: `cd <репозиторий>\mcp-bridge; npm install`
   (Windows: если политика блокирует скрипты - вызывай `npm.cmd`, а ps1 запускай через
   `powershell -ExecutionPolicy Bypass -File`; `node` должен быть в PATH.)
4. На КЛИЕНТЕ: сохрани пароль в переменную окружения ОС и зарегистрируй MCP-мост:
   [Environment]::SetEnvironmentVariable('REMOTE_OPENCODE_PASSWORD',$env:OC_PW,'User')
   opencode mcp add device-bridge --global `
     --env REMOTE_OPENCODE_URL=http://<СЕРВЕР>:<порт> `
     --env REMOTE_OPENCODE_PASSWORD="{env:REMOTE_OPENCODE_PASSWORD}" `
     -- node <абсолютный путь>\mcp-bridge\server.mjs
   Затем `opencode service restart` (или `opencode service set env REMOTE_OPENCODE_PASSWORD "$env:OC_PW"` -
   учтите, второй вариант сохраняет пароль в открытом виде в service.json):
   фоновый сервис не видит новые переменные окружения до перезапуска.
5. На КЛИЕНТЕ проверь: `opencode mcp list` -> device-bridge должен быть connected.
   Если ошибка про protocol - добавь "protocol": "legacy" (или оставь auto) в mcp.servers.device-bridge.
6. Проверь API вручную: curl.exe -u "opencode:$env:OC_PW" http://<СЕРВЕР>:<порт>/api/info (ожидается 200 и JSON).
7. (Опционально, Windows) Настрой oc-connect: скопируй oc-connect.config.example.json в
   oc-connect.config.json, впиши адреса режимов (LAN/VPN/Tunnel) и выполни `.\oc-connect.ps1 -Status`.
8. В сессии на КЛИЕНТЕ вызови MCP-инструмент remote_sessions({limit: 3}) и убедись, что видны
   сессии сервера. Затем remote_send({prompt: "Ответь одной строкой: мост работает", timeout_sec: 120}).
   Учти: задачи выполняются на СЕРВЕРЕ с правами его агента; если там включены запросы разрешений,
   вызов может ждать подтверждения в интерфейсе на сервере.

Требования безопасности:
- Не выводи пароль в чат и логи.
- Не открывай порт всему интернету: firewall - только для нужных подсетей.
- В недоверенных сетях используй VPN или HTTPS-туннель, а не прямой HTTP.

Отчёт в конце: порт, статус MCP, код /api/info, ответ тестовой задачи.
```
