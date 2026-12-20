# Barotrauma Hosting NetFix (Pterodactyl) — v2.0.2

Серверный сетевой фикс для хостинга **Barotrauma** (`v1.15.40.0+`, `LuaCsForBarotrauma`) на панели **Pterodactyl**. Состоит из нативного **C# Harmony-плагина** (глубокая работа с движком, Lidgren, `ServerEntityEventManager` и диагностическим логированием) и лёгкого **Lua-компаньона**. Автоматически устанавливается в `LocalMods/HostingNetFix` и прописывается в `config_player.xml`.

## Что исправляет и добавляет v2.0.2

### Диагностическое логирование (`HostingNetFixPlugin.cs`)
- **Два постоянных файла логов** (потокобезопасная запись в UTC, защита от сбоев диска):
  - `ServerLogs/hosting_netfix.log` (автоматическая ротация при `>= 5 МБ` в `ServerLogs/hosting_netfix.prev.log`).
  - `LocalMods/HostingNetFix/Logs/netfix_YYYY-MM-DD.log`.
- **Кольцевой буфер на `250` строк** в памяти для мгновенного просмотра в консоли.
- **Автоматические события в логе**:
  - `[BOOT]`, `[SETTINGS]`, `[PACKAGES]` — версия игры, активные Harmony-патчи, Lidgren MTU/таймауты/сокеты, пороги `ServerSettings` и полный пронумерованный аудит загруженных контент-пакетов (`Name`, `ModVersion`, `UgcId`, `Hash`, `Synced`, `Path`).
  - `[CONN]`, `[JOIN]`, `[LEAVE]` — входящие соединения Lidgren (endpoint и зафиксированный MTU), вход/выход игроков (`SessionId`, `AccountId`, `RTT`).
  - `[ROUND]`, `[FINALIZE]` — режим, сид уровня, загруженные подлодки/аванпосты, число сущностей и событий в очереди, ожидание/повторы `REQUEST_STARTGAMEFINALIZE` и время перехода клиента в `InGame=true`.
  - `[RESCUE]`, `[LAG]`, `[SYNC]` — каждое повышение застрявшего пакета до `Reliable` (с ID события, сущности, префабом и модом), фризы главного потока (`deltaTime > 0.5s`) и расширение таймаутов `InitClientMidRoundSync`.
  - `[CLIENT_ERROR]`, `[KICK]`, `[DISCONNECT]`, `[EVENT_DUMP]` — observer-перехват `GameServer.HandleClientError`, `KickClient`, `DisconnectClient` с мгновенным дампом среза очереди `ServerEntityEventManager.Events` в окне `[ack - 3 .. ack + 12]` (`EventID`, `EntityID`, `Prefab.Identifier`, `ContentPackage.Name`).
- **Консольные команды `netfix`**:
  - `netfix` / `netfix status` — статус патчей, Lidgren, настроек, очереди, путей к логам и метрик клиентов.
  - `netfix tail [N]` — последние `N` (по умолчанию `30`, до `150`) строк из диагностического буфера.
  - `netfix packages` — пронумерованный список загруженных контент-пакетов сервера.
  - `netfix verbose [on|off]` — включение/выключение подробной трассировки пакетов без рестарта сервера.

### Сетевая стабилизация (`Zero-Interference Hardening`)
1. **Транспорт Lidgren и UDP-сокет (`SafeLidgrenMtu = 1280`)**:
   - `1280` байт payload + `28` байт IPv4/UDP = `1308` байт на проводе (ниже PPPoE/WireGuard/ТСПУ, полный запас над лимитом событий `1024` байта в `UPDATE_INGAME`).
   - `m_pingInterval = 1.5s`, `m_connectionTimeout = 45.0s`, `m_resendHandshakeInterval = 3.0s`, `m_maximumHandshakeAttempts = 15`, буферы UDP-сокета `2 МБ` (fallback `512 КБ`), `FileSender.chunkLen <= 900`.
2. **Консервативная работа `ServerEntityEventManager`**:
   - **Catch-up accelerator** (`+2` пакета: `4 -> 6`) включается только в режиме `NeedsMidRoundSync` либо после `8с` от старта раунда при отставании `> 200` событий и живых ACK (`ConsecutiveHeadResends == 0`), не мешая ванильной синхронизации старта раунда.
   - **Reliable rescue-пакет**: повышение нативного `UPDATE_INGAME` до `DeliveryMethod.Reliable` при `ConsecutiveHeadResends >= 5` и кулдауне `> 2.0с` с записью в лог.
   - **Бережный RTT-pacing**: задержка `EntityEventLastSent` применяется только при повторных отправках (`ConsecutiveHeadResends >= 1`) или высоком пинге (`RTT > 90мс`).
3. **Устойчивость порогов `ServerSettings` и `DoSProtection`**:
   - Гарантированные минимумы: `TimeoutThresholdInGame >= 60`, `TimeoutThresholdNotInGame >= 180`, `RoundStartSyncDuration >= 240`, `EventRemovalTime >= 120`, `OldReceivedEventKickTime >= 120`, `OldEventKickTime >= 180`, `MinimumMidRoundSyncTimeout >= 180`, `MaxPacketAmount >= 12000`.
   - Защита персонажа от `ClientDisconnected = true`, сброс `KickAFKTimer` (`240с`) и щит `DoSProtection` (`45с` или пока `!InGame` / `NeedsMidRoundSync`).
4. **Lua-компаньон (`hosting_netfix.lua`)**:
   - Не обрезает ключи `contentpackage` в `Steamworks.SteamServer.SetKey` (в `Barotrauma 1.15.40.0` ванильный лимит уже `MaxPackagesToList = 10`); скрывает только избыточные чанки описания `message1+`.
   - При активном C# плагине пропускает MoonSharp-хуки Lidgren и таймеры досылки лобби.
5. **Установщик (`install.sh`)**:
   - Cache-buster `?v=2.0.2` при загрузке `.cs`/`.lua` с GitHub raw CDN.
   - Дедупликация `LuaCsForBarotrauma`, включение `DisableLuaSandbox="true"` и `CsRunPolicy="Enabled"`, очистка `LuaCs.Temp` при смене хэша, создание каталогов `LocalMods/HostingNetFix/Logs` и `ServerLogs`.

> **Важно:** В `LocalMods/HostingNetFix/filelist.xml` нет клиентских контент-тегов (`HasMultiplayerSyncedContent = false`), поэтому **обычным игрокам из Steam НЕ нужно скачивать этот мод**.

---

## Подключение к Egg в Pterodactyl

```bash
if [ "${ENABLE_NETFIX:-1}" != "1" ]; then rm -rf LocalMods/HostingNetFix && [ -f config_player.xml ] && sed -i '/HostingNetFix/d' config_player.xml || true; fi && bash run.sh && if [ "${ENABLE_NETFIX:-1}" = "1" ]; then (curl -fsSL https://raw.githubusercontent.com/VORON2272/barotrauma-netfix/main/install.sh | tr -d '\r' | bash || true); fi && export LD_LIBRARY_PATH="$LD_LIBRARY_PATH:$PWD/linux64" && port={{SERVER_PORT}} && ./DedicatedServer -port $port -queryport $(( $port + 1 ))
```
