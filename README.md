# Barotrauma Hosting NetFix (Pterodactyl) — v2.0.0

Серверный сетевой фикс для хостинга **Barotrauma** (`v1.15.40.0+`, `LuaCsForBarotrauma`) на панели **Pterodactyl**. Состоит из нативного **C# Harmony-плагина** (глубокая работа с движком, Lidgren и `ServerEntityEventManager`) и лёгкого **Lua-компаньона**. Автоматически устанавливается в `LocalMods/HostingNetFix` и прописывается в `config_player.xml`.

## Что исправляет v2.0.0

### C# Harmony-плагин (`HostingNetFixPlugin.cs`)
1. **Транспорт Lidgren и UDP-сокет (`LidgrenServerPeer`, `NetPeer`, `NetPeerConfiguration`)**:
   - `NetConfig.UseLenientHandshake = true`.
   - `m_pingInterval = 2.0s`, `m_connectionTimeout = 120.0s`, `m_resendHandshakeInterval = 3.0s`, `m_maximumHandshakeAttempts = 15`.
   - Безопасный `MTU = 1120` байт (`m_autoExpandMTU = false`, нативный перехват `NetPeer.GetMTU` и `HandleConnection`) без фрагментации IP на PPPoE/VPN/WireGuard/ТСПУ.
   - Увеличение буферов UDP-сокета до `2 МБ` (`ReceiveBufferSize` / `SendBufferSize`, fallback `512 КБ`) и `FileSender.chunkLen <= 900`.
2. **Устойчивость порогов `ServerSettings`**:
   - Гарантированные минимумы (без понижения более высоких настроек админа): `TimeoutThresholdInGame >= 60`, `TimeoutThresholdNotInGame >= 180`, `RoundStartSyncDuration >= 240`, `EventRemovalTime >= 120`, `OldReceivedEventKickTime >= 120`, `OldEventKickTime >= 180`, `MinimumMidRoundSyncTimeout >= 180`, `MaxPacketAmount >= 12000` (если включён).
3. **Рукопожатие старта раунда (`REQUEST_STARTGAMEFINALIZE`)**:
   - Вместо отбрасывания ранних запросов `REQUEST_STARTGAMEFINALIZE` (когда клиент загрузился раньше сервера) они ставятся в очередь и автоматически отправляются сразу при переходе `GameStarted: false -> true`, с повторами каждые `1.5с` (до `4` раз).
   - Сброс `ResetTimeout` для всех соединений и `ResetCreateTime()` для очереди событий при старте раунда и при фризах главного потока (`deltaTime > 0.5s`).
   - Защита персонажа от пометки `ClientDisconnected = true` и сброс `KickAFKTimer` в течение первых `240с` загрузки раунда.
4. **Глубокая стабилизация `ServerEntityEventManager`**:
   - Адаптивный интервал повтора по реальному RTT (`0.12–0.60с` вместо ванильного шторма `44мс`).
   - **Reliable rescue-пакет**: если клиент застрял на одном и том же ID события `>= 3` раза, отправляется один надёжный пакет (`DeliveryMethod.Reliable`), пробивающий потерю UDP.
   - **Catch-up accelerator**: при отставании `> 200` событий и живых ACK дополнительно отправляется до `4` свежих пакетов за тик.
   - Защита очереди `events` от ранней очистки (`events.Count < 12000`) и увеличенный таймаут `InitClientMidRoundSync` (`max(180с, 60с + count * 0.06с)`).
5. **Щит `DoSProtection` при старте раунда**:
   - Сброс таймера обработки медленных пакетов во время загрузки раунда (`< 45с`) и для игроков в состоянии `!InGame` / `NeedsMidRoundSync`.
6. **Диагностическая команда консоли `netfix`** (`netfix status`).

### Lua-компаньон (`hosting_netfix.lua`)
- Автоопределение C# плагина (отключение тяжёлых MoonSharp-хуков на Lidgren при активном Harmony).
- Применение настроек панели из `Lua/panel_settings.lua`, защита `ServerSettings.get_MissionTypes`, сжатие `A2S_RULES` (`Steamworks.SteamServer.SetKey`) и очистка имени сервера.
- Точечная досылка лобби только при `client.LastRecvLobbyUpdate == 0` без глобального инкремента `LastUpdateID`.

### Установщик (`install.sh`)
- Дедупликация копий `LuaCsForBarotrauma` (`LocalMods/2559634234` vs `LocalMods/LuaCsForBarotrauma`).
- Автоматическое включение `DisableLuaSandbox="true"` и `CsRunPolicy="Enabled"`.
- Очистка `LuaCs.Temp` при обновлении `HostingNetFixPlugin.cs`.
- Автоматическое повышение минимальных порогов в `serversettings.xml`.

> **Важно:** В `LocalMods/HostingNetFix/filelist.xml` нет клиентских контент-тегов (`HasMultiplayerSyncedContent = false`), поэтому **обычным игрокам из Steam НЕ нужно скачивать этот мод**.

---

## Подключение к Egg в Pterodactyl

```bash
if [ "${ENABLE_NETFIX:-1}" != "1" ]; then rm -rf LocalMods/HostingNetFix && [ -f config_player.xml ] && sed -i '/HostingNetFix/d' config_player.xml || true; fi && bash run.sh && if [ "${ENABLE_NETFIX:-1}" = "1" ]; then (curl -fsSL https://raw.githubusercontent.com/VORON2272/barotrauma-netfix/main/install.sh | tr -d '\r' | bash || true); fi && export LD_LIBRARY_PATH="$LD_LIBRARY_PATH:$PWD/linux64" && port={{SERVER_PORT}} && ./DedicatedServer -port $port -queryport $(( $port + 1 ))
```
