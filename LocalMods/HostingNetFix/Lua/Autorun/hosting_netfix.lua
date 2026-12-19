-- LocalMods/HostingNetFix/Lua/Autorun/hosting_netfix.lua (v2.0.1, Barotrauma v1.15.40.0+)
-- Серверный Lua-компаньон HostingNetFix v2.0.1:
-- 1. Автоопределение C# Harmony-плагина (через _G.__HostingNetFixCSActive или команду netfix):
--    если C# плагин активен, тяжёлые MoonSharp-хуки на Lidgren (GetMTU / ForwardToLidgren) пропускаются.
-- 2. Fallback-ограничение MTU в Lidgren (1240 байт), если C# скрипты отключены.
-- 3. Применение настроек из панели Pterodactyl (LocalMods/HostingNetFix/Lua/panel_settings.lua).
-- 4. Защита от падения ServerSettings.get_MissionTypes (ArgumentNullException).
-- 5. Сжатие A2S_RULES через Steamworks.SteamServer.SetKey (видимость сервера в РФ/ТСПУ).
-- 6. Очистка управляющих символов в имени сервера.
-- 7. Точечная досылка лобби (только когда C# плагин не активен и GameSession == nil) при InitialLobbyUpdateSent == false.

if not SERVER then return end
if _G.__HostingNetFixV2Loaded then return end
_G.__HostingNetFixV2Loaded = true

local modPath = ...
local SAFE_LIDGREN_MTU = 1240
local lidgrenFallbackActive = false
local hasDirectClientWriteLobby = false

-- 1. Регистрация необходимых типов в MoonSharp
pcall(function()
    local cDesc = LuaUserData.RegisterType("Barotrauma.Networking.Client")
    if cDesc then
        pcall(function() LuaUserData.MakeFieldAccessible(cDesc, "InitialLobbyUpdateSent") end)
    end
end)
pcall(function()
    local gsDesc = LuaUserData.RegisterType("Barotrauma.Networking.GameServer")
    if gsDesc then
        local okMethod = pcall(function()
            LuaUserData.MakeMethodAccessible(gsDesc, "ClientWriteLobby")
        end)
        hasDirectClientWriteLobby = okMethod
    end
end)
pcall(function() LuaUserData.RegisterType("Barotrauma.Networking.ServerSettings") end)
pcall(function() LuaUserData.RegisterType("Barotrauma.Networking.ServerPeer") end)
pcall(function() LuaUserData.RegisterType("Barotrauma.Networking.NetworkConnection") end)
pcall(function() LuaUserData.RegisterType("Barotrauma.DebugConsole") end)

local function isCSharpPluginActive()
    if _G.__HostingNetFixCSActive then
        return true
    end
    local detected = false
    pcall(function()
        local cmds = Game and Game.Commands
        if cmds then
            for cmd in cmds do
                if cmd and cmd.Names then
                    for nm in cmd.Names do
                        if tostring(nm):lower() == "netfix" then
                            detected = true
                            break
                        end
                    end
                end
                if detected then break end
            end
        end
    end)
    if detected then
        _G.__HostingNetFixCSActive = true
    end
    return detected
end

local csActive = isCSharpPluginActive()

-- 2. Fallback MTU-фикс только если C# Harmony-плагин не загружен
local function clampConnectionMTU(conn)
    if csActive or not conn then return end
    pcall(function()
        local netConn = conn.NetConnection
        if netConn and netConn.m_currentMTU and netConn.m_currentMTU > SAFE_LIDGREN_MTU then
            netConn.m_currentMTU = SAFE_LIDGREN_MTU
        end
    end)
end

if not csActive then
    pcall(function()
        local peerDesc = LuaUserData.RegisterType("Barotrauma.Networking.LidgrenServerPeer")
        if peerDesc then
            LuaUserData.MakeFieldAccessible(peerDesc, "netPeerConfiguration")
            LuaUserData.MakeFieldAccessible(peerDesc, "netServer")
        end
        local lcDesc = LuaUserData.RegisterType("Barotrauma.Networking.LidgrenConnection")
        if lcDesc then
            LuaUserData.MakeFieldAccessible(lcDesc, "NetConnection")
        end
        local npcDesc = LuaUserData.RegisterType("Lidgren.Network.NetPeerConfiguration")
        if npcDesc then
            LuaUserData.MakeFieldAccessible(npcDesc, "m_maximumTransmissionUnit")
        end
        local ncDesc = LuaUserData.RegisterType("Lidgren.Network.NetConnection")
        if ncDesc then
            LuaUserData.MakeFieldAccessible(ncDesc, "m_currentMTU")
        end
        LuaUserData.RegisterType("Lidgren.Network.NetPeer")
        LuaUserData.RegisterType("Lidgren.Network.NetServer")
    end)

    pcall(function()
        local peer = Game.Peer
        if peer and peer.netPeerConfiguration then
            peer.netPeerConfiguration.m_maximumTransmissionUnit = SAFE_LIDGREN_MTU
        end
        if Client and Client.ClientList then
            for _, c in pairs(Client.ClientList) do
                if c and c.Connection then
                    clampConnectionMTU(c.Connection)
                end
            end
        end
    end)

    local okGetMtu = pcall(function()
        Hook.Patch("Lidgren.Network.NetPeer", "GetMTU", function(instance, ptable)
            ptable.PreventExecution = true
            ptable.ReturnValue = SAFE_LIDGREN_MTU
            return SAFE_LIDGREN_MTU
        end, Hook.HookMethodType.Before)
    end)
    if okGetMtu then
        lidgrenFallbackActive = true
    end

    pcall(function()
        Hook.Patch("Barotrauma.Networking.LidgrenServerPeer", "ForwardToLidgren", function(instance, ptable)
            local conn = ptable["connection"]
            if conn then
                clampConnectionMTU(conn)
            end
        end, Hook.HookMethodType.Before)
    end)
end

-- 3. Применение настроек из панели Pterodactyl (LocalMods/HostingNetFix/Lua/panel_settings.lua)
local function applyPanelSettings()
    local ss = Game.ServerSettings or (Game.Server and Game.Server.ServerSettings)
    if not ss then return end

    pcall(function()
        if ss.AllowedRandomMissionTypes == nil then
            ss.MissionTypes = "All"
        end
    end)

    local ok, cfg = pcall(function()
        if modPath and File.Exists(modPath .. "/Lua/panel_settings.lua") then
            return dofile(modPath .. "/Lua/panel_settings.lua")
        elseif File.Exists("LocalMods/HostingNetFix/Lua/panel_settings.lua") then
            return dofile("LocalMods/HostingNetFix/Lua/panel_settings.lua")
        end
        return nil
    end)

    if ok and type(cfg) == "table" and next(cfg) ~= nil then
        pcall(function() if cfg.ServerName and cfg.ServerName ~= "" then ss.ServerName = cfg.ServerName end end)
        pcall(function() if cfg.ServerMessage and cfg.ServerMessage ~= "" then ss.ServerMessageText = cfg.ServerMessage end end)
        pcall(function() if cfg.MaxPlayers then ss.MaxPlayers = tonumber(cfg.MaxPlayers) or ss.MaxPlayers end end)
        pcall(function() if cfg.TickRate then ss.TickRate = math.max(1, math.min(60, tonumber(cfg.TickRate) or 60)) end end)
        pcall(function()
            if cfg.Language and cfg.Language ~= "" then
                ss.Language = LanguageIdentifier(cfg.Language)
            end
        end)
        pcall(function() if cfg.IsPublic ~= nil then ss.IsPublic = cfg.IsPublic end end)
        pcall(function() if cfg.AllowFriendlyFire ~= nil then ss.AllowFriendlyFire = cfg.AllowFriendlyFire end end)
        pcall(function() if cfg.AllowRewiring ~= nil then ss.AllowRewiring = cfg.AllowRewiring end end)
        pcall(function() if cfg.AllowSpectating ~= nil then ss.AllowSpectating = cfg.AllowSpectating end end)
        pcall(function() if cfg.RespawnInterval then ss.RespawnInterval = tonumber(cfg.RespawnInterval) or ss.RespawnInterval end end)
        pcall(function() if cfg.TraitorProbability then ss.TraitorProbability = tonumber(cfg.TraitorProbability) or ss.TraitorProbability end end)
        pcall(function()
            if cfg.BotCount then
                ss.BotCount = tonumber(cfg.BotCount) or 0
                if Game.NetLobbyScreen then Game.NetLobbyScreen.SetBotCount(ss.BotCount) end
            end
        end)
        pcall(function() if cfg.KarmaEnabled ~= nil then ss.KarmaEnabled = cfg.KarmaEnabled end end)
        pcall(function() if cfg.AutoRestart ~= nil then ss.AutoRestart = cfg.AutoRestart end end)
        pcall(function() if cfg.VoiceChatEnabled ~= nil then ss.VoiceChatEnabled = cfg.VoiceChatEnabled end end)
        pcall(function()
            if cfg.GameModeIdentifier and cfg.GameModeIdentifier ~= "" then
                ss.GameModeIdentifier = Identifier(cfg.GameModeIdentifier)
                if Game.NetLobbyScreen then Game.NetLobbyScreen.SelectedModeIdentifier = ss.GameModeIdentifier end
            end
        end)
        pcall(function() ss.ForcePropertyUpdate() end)
        pcall(function() ss.SaveSettings() end)
    end
end

applyPanelSettings()

-- 4. Защита геттера ServerSettings.get_MissionTypes от ArgumentNullException
pcall(function()
    Hook.Patch("Barotrauma.Networking.ServerSettings", "get_MissionTypes", function(instance, ptable)
        if instance.AllowedRandomMissionTypes == nil then
            ptable.PreventExecution = true
            ptable.ReturnValue = "All"
            return "All"
        end
    end, Hook.HookMethodType.Before)
end)

-- 5. Сжатие UDP-ответа A2S_RULES для стабильной видимости сервера в РФ (ТСПУ/MTU)
pcall(function()
    Hook.Patch("Steamworks.SteamServer", "SetKey", function(instance, ptable)
        local k = tostring(ptable["Key"] or "")
        if string.sub(k, 1, 7) == "message" and k ~= "message0" and k ~= "messagecount" then
            ptable.PreventExecution = true
            return
        end
        if string.sub(k, 1, 14) == "contentpackage" then
            local idx = tonumber(string.sub(k, 15))
            if idx and idx >= 3 then
                ptable.PreventExecution = true
                return
            end
        end
    end, Hook.HookMethodType.Before)
end)

-- 6. Очистка управляющих символов (\r, \n и т.п.) в имени сервера
local function sanitizeServerName()
    pcall(function()
        local ss = Game.ServerSettings or (Game.Server and Game.Server.ServerSettings)
        if not ss then return end
        local name = tostring(ss.ServerName or "")
        local clean = name:gsub("[%c]", ""):gsub("^%s+", ""):gsub("%s+$", "")
        if clean ~= "" and clean ~= name then
            ss.ServerName = clean
            print("[HostingNetFix] Имя сервера очищено от скрытых символов: " .. clean)
        end
    end)
end

sanitizeServerName()
Timer.Wait(sanitizeServerName, 3000)
Hook.Add("clientConnected", "HostingNetFix_SanitizeName", function() sanitizeServerName() end)
Hook.Add("clientDisconnected", "HostingNetFix_SanitizeNameD", function() Timer.Wait(sanitizeServerName, 500) end)

-- 7. Точечная досылка состояния лобби (только в fallback-режиме без C# плагина и вне раунда/загрузки раунда), если InitialLobbyUpdateSent == false
local function resyncClientLobbyIfNeeded(client)
    if csActive or not client or Game.RoundStarted or Game.GameSession ~= nil then return end
    local ok, err = pcall(function()
        if client.Connection == nil then return end
        local stillConnected = false
        if Client and Client.ClientList then
            for _, c in pairs(Client.ClientList) do
                if c == client then
                    stillConnected = true
                    break
                end
            end
        end
        if not stillConnected then return end

        local missedInitial = false
        pcall(function()
            local initSent = client.InitialLobbyUpdateSent
            if initSent == false then
                missedInitial = true
            end
        end)
        if not missedInitial then return end

        clampConnectionMTU(client.Connection)

        pcall(function()
            if client.HasPermission and client.HasPermission(ClientPermissions.ConsoleCommands) and Game.Commands then
                client.SetPermissions(client.Permissions, Game.Commands)
            end
        end)

        -- Сбрасываем только LastRecvLobbyUpdate конкретного клиента, НЕ инкрементируя глобальный LastUpdateID
        client.InitClientSync()

        local sent, sendErr = false, nil
        if hasDirectClientWriteLobby and Game.Server and Game.Server.ClientWriteLobby then
            sent, sendErr = pcall(function()
                Game.Server.ClientWriteLobby(client)
            end)
        end
        if not sent and Networking and Networking.ClientWriteLobby then
            sent, sendErr = pcall(function()
                Networking.ClientWriteLobby(client)
            end)
        end
        if not sent and sendErr then
            print("[HostingNetFix] Ошибка отправки ClientWriteLobby: " .. tostring(sendErr))
        end
    end)
    if not ok and err then
        print("[HostingNetFix] Ошибка resyncClientLobbyIfNeeded: " .. tostring(err))
    end
end

Hook.Add("clientConnected", "HostingNetFix_ResyncLobby", function(client)
    if client and client.Connection then
        clampConnectionMTU(client.Connection)
    end
    Timer.Wait(function() resyncClientLobbyIfNeeded(client) end, 2500)
    Timer.Wait(function() resyncClientLobbyIfNeeded(client) end, 6500)
end)

print("[HostingNetFix] v2.0.1 Lua companion loaded (CSharpActive=" .. tostring(csActive) .. ", DirectLobby=" .. tostring(hasDirectClientWriteLobby) .. ", FallbackMTU=" .. (lidgrenFallbackActive and tostring(SAFE_LIDGREN_MTU) or (csActive and "managed-by-cs" or "sandbox")) .. ")")
