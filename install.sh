#!/usr/bin/env bash
# install.sh — Автоматическая установка серверного фикса HostingNetFix v2.0.0 и синхронизация настроек панели Pterodactyl для Barotrauma
# Запускается перед стартом DedicatedServer:
# curl -fsSL https://raw.githubusercontent.com/VORON2272/barotrauma-netfix/main/install.sh | tr -d '\r' | bash

MOD_DIR="LocalMods/HostingNetFix"
CS_DIR="${MOD_DIR}/CSharp/Server"
LUA_DIR="${MOD_DIR}/Lua/Autorun"
FILELIST_PATH="${MOD_DIR}/filelist.xml"
MODCONFIG_PATH="${MOD_DIR}/ModConfig.xml"
CS_SCRIPT_PATH="${CS_DIR}/HostingNetFixPlugin.cs"
CS_HASH_FILE="${MOD_DIR}/.cs_hash"
LUA_SCRIPT_PATH="${LUA_DIR}/hosting_netfix.lua"
PANEL_LUA_PATH="${MOD_DIR}/Lua/panel_settings.lua"
SNAPSHOT_FILE="${MOD_DIR}/.panel_env_snapshot"
SETTINGS_FILE="serversettings.xml"

mkdir -p "${CS_DIR}" "${LUA_DIR}"

if [ "${ENABLE_NETFIX:-1}" = "1" ]; then
# 1. Пустой по контенту filelist.xml (HasMultiplayerSyncedContent = false — игрокам НЕ нужно скачивать мод)
cat << 'EOF_FILELIST' > "${FILELIST_PATH}"
<?xml version="1.0" encoding="utf-8"?>
<contentpackage name="HostingNetFix" modversion="2.0.0" corepackage="false" gameversion="1.15.40.0" />
EOF_FILELIST

# 1b. ModConfig.xml для LuaCsForBarotrauma (серверный C# Harmony-плагин + Lua-компаньон)
cat << 'EOF_MODCONFIG' > "${MODCONFIG_PATH}"
<?xml version="1.0" encoding="utf-8"?>
<ModConfig>
  <Assembly Folder="%ModDir%/CSharp/Server" Target="Server" IsScript="true" UseInternalAccessName="false" FriendlyName="HostingNetFixServer_v200" />
  <Lua File="%ModDir%/Lua/Autorun/hosting_netfix.lua" Target="Server" IsAutorun="true" LoadPriority="100" />
</ModConfig>
EOF_MODCONFIG

# 2a. Скачиваем C# Harmony-плагин (с резервной локальной записью)
if ! curl -fsSL "https://raw.githubusercontent.com/VORON2272/barotrauma-netfix/main/LocalMods/HostingNetFix/CSharp/Server/HostingNetFixPlugin.cs" -o "${CS_SCRIPT_PATH}.tmp" 2>/dev/null || [ ! -s "${CS_SCRIPT_PATH}.tmp" ]; then
rm -f "${CS_SCRIPT_PATH}.tmp" 2>/dev/null || true
cat << 'EOF_CS_FALLBACK' > "${CS_SCRIPT_PATH}"
using System;
using System.Collections;
using System.Collections.Generic;
using System.Net.Sockets;
using System.Reflection;
using Barotrauma;
using Barotrauma.Networking;
using HarmonyLib;
using Microsoft.Xna.Framework;

namespace HostingNetFix
{
    public sealed class HostingNetFixPlugin : IAssemblyPlugin
    {
        private const string HarmonyId = "hosting.netfix.v2";
        public const int SafeLidgrenMtu = 1120;
        private const int TargetSocketBufferBytes = 2097152;
        private const int FallbackSocketBufferBytes = 524288;
        private const float TargetPingInterval = 2.0f;
        private const float TargetConnectionTimeout = 120.0f;
        private const float TargetResendHandshakeInterval = 3.0f;
        private const int TargetMaxHandshakeAttempts = 15;
        private const int TargetOutgoingCapacity = 64;
        private const int TargetRecycledCacheMax = 256;
        private const int MaxFileSenderChunkLen = 900;

        private const float FloorTimeoutInGame = 60.0f;
        private const float FloorTimeoutNotInGame = 180.0f;
        private const float FloorRoundStartSyncDuration = 240.0f;
        private const float FloorEventRemovalTime = 120.0f;
        private const float FloorOldReceivedEventKickTime = 120.0f;
        private const float FloorOldEventKickTime = 180.0f;
        private const float FloorMinimumMidRoundSyncTimeout = 180.0f;
        private const int FloorMaxPacketAmount = 12000;

        private const double FinalizeRetryIntervalSec = 1.5;
        private const int FinalizeMaxRetries = 4;
        private const double RoundStartGraceSec = 240.0;
        private const double DoSGraceSec = 45.0;
        private const int MaxEventsBeforePrune = 12000;
        private const int CatchUpBehindThreshold = 200;
        private const int ExtraCatchUpPackets = 4;

        private static HostingNetFixPlugin _instance;
        private Harmony _harmony;
        private DebugConsole.Command _netfixCommand;

        private static readonly object StateLock = new object();
        private static readonly Dictionary<NetworkConnection, FinalizePending> AwaitingFinalizeByConn = new Dictionary<NetworkConnection, FinalizePending>();
        private static readonly Dictionary<Client, ClientSyncState> SyncStates = new Dictionary<Client, ClientSyncState>();
        private static readonly HashSet<string> ActivePatches = new HashSet<string>();

        private static bool _wasGameStarted;
        private static double _lastLagSpikeResetTime;
        private static bool _hasRequestFinalizeByte;
        private static byte _requestFinalizeByte;
        private static bool _hasSendRoundStartFinalize;
        private static MethodInfo _sendRoundStartFinalizeMethod;

        [ThreadStatic]
        private static bool _inAcceleratorWrite;

        // Cached reflection members
        private static Type _lidgrenServerPeerType;
        private static FieldInfo _serverPeerField;
        private static FieldInfo _roundStartTimeField;
        private static FieldInfo _entityEventManagerField;
        private static FieldInfo _fileSenderField;
        private static FieldInfo _fileSenderChunkLenField;
        private static MethodInfo _peerSendMethod;

        private static FieldInfo _netPeerConfigField;
        private static FieldInfo _netServerField;
        private static FieldInfo _netPeerSocketField;
        private static PropertyInfo _netPeerConnectionsProp;
        private static FieldInfo _netPeerConnectionsField;

        private static FieldInfo _cfgMtuField;
        private static FieldInfo _cfgAutoExpandMtuField;
        private static FieldInfo _cfgReceiveBufField;
        private static FieldInfo _cfgSendBufField;
        private static FieldInfo _cfgConnTimeoutField;
        private static FieldInfo _cfgPingIntervalField;
        private static FieldInfo _cfgResendHandshakeField;
        private static FieldInfo _cfgMaxHandshakeAttemptsField;
        private static FieldInfo _cfgDefaultCapacityField;
        private static FieldInfo _cfgRecycledCacheField;

        private static FieldInfo _lidgrenConnInnerField;
        private static FieldInfo _netConnCurrentMtuField;
        private static MethodInfo _netConnResetTimeoutMethod;
        private static PropertyInfo _netConnAvgRttProp;
        private static FieldInfo _netConnAvgRttField;
        private static PropertyInfo _netTimeNowProp;

        private static FieldInfo _semEventsField;
        private static FieldInfo _semLastSentToAllField;
        private static MethodInfo _eventResetCreateTimeMethod;
        private static MethodInfo _dosResetTimerMethod;

        private static FieldInfo _clientCharacterField;
        private static PropertyInfo _clientCharacterProp;
        private static PropertyInfo _clientKickAfkProp;
        private static FieldInfo _clientKickAfkField;
        private static FieldInfo _clientEntityEventLastSentField;
        private static PropertyInfo _clientInGameProp;
        private static PropertyInfo _clientNeedsMidRoundProp;
        private static FieldInfo _clientNeedsMidRoundField;
        private static PropertyInfo _clientLastRecvEventIdProp;
        private static FieldInfo _clientLastRecvEventIdField;
        private static PropertyInfo _clientUnreceivedCountProp;
        private static FieldInfo _clientUnreceivedCountField;
        private static PropertyInfo _clientMidRoundTimeoutProp;
        private static FieldInfo _clientMidRoundTimeoutField;
        private static FieldInfo _clientPingField;
        private static PropertyInfo _clientPingProp;
        private static PropertyInfo _charClientDisconnectedProp;
        private static FieldInfo _charClientDisconnectedField;
        private static FieldInfo _serverEventIdField;
        private static PropertyInfo _serverEventIdProp;
        private static FieldInfo _serverEventSentField;
        private static PropertyInfo _serverEventSentProp;
        private static PropertyInfo _gameServerUpdateIntervalProp;
        private static FieldInfo _gameServerUpdateIntervalField;
        private static PropertyInfo _endRoundTimeRemainingProp;

        private static int _lastConfiguredSocketRecv;
        private static int _lastConfiguredSocketSend;
        private static bool _lidgrenTunedOnce;

        private sealed class FinalizePending
        {
            public double LastSentTime;
            public int RetryCount;
        }

        private sealed class ClientSyncState
        {
            public ushort LastAckedId;
            public bool HasAcked;
            public double LastAckAdvanceTime;
            public ushort LastHeadId;
            public bool HasHead;
            public int ConsecutiveHeadResends;
            public double LastReliableRescueTime;
            public double LastRttSec;
            public int TotalReliableRescues;
            public int TotalAcceleratorPackets;
        }

        public void PreInitPatching() { }

        public void Initialize()
        {
            _instance = this;
            ActivePatches.Clear();
            CacheReflection();

            _harmony = new Harmony(HarmonyId);

            TryPatch("NetConfig.Lenient", () =>
            {
                NetConfig.UseLenientHandshake = true;
                return true;
            });

            TryPatch("LidgrenServerPeer.Start", () =>
            {
                if (_lidgrenServerPeerType == null) return false;
                MethodInfo m = AccessTools.Method(_lidgrenServerPeerType, "Start");
                if (m == null) return false;
                _harmony.Patch(m, postfix: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Postfix_LidgrenStart)));
                return true;
            });

            TryPatch("LidgrenServerPeer.HandleConnection", () =>
            {
                if (_lidgrenServerPeerType == null) return false;
                MethodInfo m = AccessTools.Method(_lidgrenServerPeerType, "HandleConnection");
                if (m == null) return false;
                _harmony.Patch(m, postfix: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Postfix_HandleConnection)));
                return true;
            });

            TryPatch("NetPeer.GetMTU", () =>
            {
                Type netPeerType = AccessTools.TypeByName("Lidgren.Network.NetPeer");
                if (netPeerType == null) return false;
                int count = 0;
                foreach (MethodInfo m in netPeerType.GetMethods(BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static | BindingFlags.Instance))
                {
                    if (m.Name == "GetMTU" && m.ReturnType == typeof(int) && !m.IsAbstract)
                    {
                        _harmony.Patch(m, postfix: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Postfix_GetMTU)));
                        count++;
                    }
                }
                return count > 0;
            });

            TryPatch("GameServer.ReadDataMessage", () =>
            {
                if (!_hasRequestFinalizeByte) return false;
                MethodInfo m = AccessTools.Method(typeof(GameServer), "ReadDataMessage", new[] { typeof(NetworkConnection), typeof(IReadMessage) });
                if (m == null) return false;
                _harmony.Patch(m, prefix: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Prefix_ReadDataMessage)));
                return true;
            });

            TryPatch("GameServer.Update", () =>
            {
                MethodInfo m = AccessTools.Method(typeof(GameServer), "Update", new[] { typeof(float) });
                if (m == null) return false;
                _harmony.Patch(m, postfix: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Postfix_GameServerUpdate)));
                return true;
            });

            TryPatch("GameServer.ClientWrite", () =>
            {
                MethodInfo m = AccessTools.Method(typeof(GameServer), "ClientWrite", new[] { typeof(Client) });
                if (m == null) return false;
                _harmony.Patch(m, postfix: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Postfix_ClientWrite)));
                return true;
            });

            TryPatch("GameServer.ClientWriteIngame", () =>
            {
                MethodInfo m = AccessTools.Method(typeof(GameServer), "ClientWriteIngame", new[] { typeof(Client) });
                if (m == null) return false;
                _harmony.Patch(m, postfix: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Postfix_ClientWriteIngame)));
                return true;
            });

            TryPatch("ServerEntityEventManager.InitClientMidRoundSync", () =>
            {
                Type semType = typeof(ServerEntityEventManager);
                MethodInfo m = AccessTools.Method(semType, "InitClientMidRoundSync", new[] { typeof(Client) });
                if (m == null) return false;
                _harmony.Patch(m, postfix: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Postfix_InitClientMidRoundSync)));
                return true;
            });

            TryPatch("ServerEntityEventManager.CreateEvent", () =>
            {
                Type semType = typeof(ServerEntityEventManager);
                MethodInfo target = null;
                foreach (MethodInfo m in semType.GetMethods(BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance))
                {
                    if (m.Name == "CreateEvent" && !m.IsAbstract)
                    {
                        target = m;
                        break;
                    }
                }
                if (target == null) return false;
                _harmony.Patch(target, prefix: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Prefix_CreateEvent)));
                return true;
            });

            TryPatch("ServerEntityEventManager.Write", () =>
            {
                Type semType = typeof(ServerEntityEventManager);
                MethodInfo target = null;
                foreach (MethodInfo m in semType.GetMethods(BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance))
                {
                    if (m.Name == "Write" && m.GetParameters().Length == 4)
                    {
                        target = m;
                        break;
                    }
                }
                if (target == null) return false;
                _harmony.Patch(target, postfix: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Postfix_EventManagerWrite)));
                return true;
            });

            TryPatch("DoSProtection.UpdateOffense", () =>
            {
                MethodInfo m = AccessTools.Method(typeof(DoSProtection), "UpdateOffense");
                if (m == null) return false;
                _harmony.Patch(m, prefix: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Prefix_DoSUpdateOffense)));
                return true;
            });

            ApplyServerSettingsFloors(GameMain.Server?.ServerSettings);
            TuneLiveServerPeer(GameMain.Server);
            ClampFileSenderChunk(GameMain.Server);
            RegisterConsoleCommand();

            LogInfo($"[HostingNetFix C#] v2.0.0 initialized (patches={ActivePatches.Count}: {string.Join(", ", ActivePatches)}, LidgrenMTU={SafeLidgrenMtu}, Timeout={TargetConnectionTimeout:0}s, SockBuf={_lastConfiguredSocketRecv}/{_lastConfiguredSocketSend})");
        }

        public void OnLoadCompleted()
        {
            ApplyServerSettingsFloors(GameMain.Server?.ServerSettings);
            TuneLiveServerPeer(GameMain.Server);
            ClampFileSenderChunk(GameMain.Server);
        }

        public void Dispose()
        {
            try
            {
                if (_netfixCommand != null)
                {
                    DebugConsole.Commands.Remove(_netfixCommand);
                    _netfixCommand = null;
                }
            }
            catch { }

            try
            {
                _harmony?.UnpatchSelf();
            }
            catch (Exception ex)
            {
                LogWarn("[HostingNetFix C#] Unpatch warning: " + ex.Message);
            }
            _harmony = null;
            lock (StateLock)
            {
                AwaitingFinalizeByConn.Clear();
                SyncStates.Clear();
            }
            ActivePatches.Clear();
            _instance = null;
        }

        private static void TryPatch(string name, Func<bool> apply)
        {
            try
            {
                if (apply())
                {
                    ActivePatches.Add(name);
                }
                else
                {
                    LogWarn($"[HostingNetFix C#] Patch skipped (target missing): {name}");
                }
            }
            catch (Exception ex)
            {
                LogWarn($"[HostingNetFix C#] Patch failed ({name}): {ex.Message}");
            }
        }

        private static void CacheReflection()
        {
            _lidgrenServerPeerType = AccessTools.TypeByName("Barotrauma.Networking.LidgrenServerPeer");
            _serverPeerField = AccessTools.Field(typeof(GameServer), "serverPeer");
            _roundStartTimeField = AccessTools.Field(typeof(GameServer), "roundStartTime");
            _entityEventManagerField = AccessTools.Field(typeof(GameServer), "entityEventManager");
            _fileSenderField = AccessTools.Field(typeof(GameServer), "FileSender");
            _endRoundTimeRemainingProp = AccessTools.Property(typeof(GameServer), "EndRoundTimeRemaining");
            _gameServerUpdateIntervalProp = AccessTools.Property(typeof(GameServer), "UpdateInterval");
            _gameServerUpdateIntervalField = AccessTools.Field(typeof(GameServer), "UpdateInterval");

            _sendRoundStartFinalizeMethod = AccessTools.Method(typeof(GameServer), "SendRoundStartFinalize", new[] { typeof(Client) });
            _hasSendRoundStartFinalize = _sendRoundStartFinalizeMethod != null;

            try
            {
                object val = Enum.Parse(typeof(ClientPacketHeader), "REQUEST_STARTGAMEFINALIZE");
                _requestFinalizeByte = Convert.ToByte(val);
                _hasRequestFinalizeByte = true;
            }
            catch
            {
                _hasRequestFinalizeByte = false;
            }

            if (_lidgrenServerPeerType != null)
            {
                _netPeerConfigField = AccessTools.Field(_lidgrenServerPeerType, "netPeerConfiguration");
                _netServerField = AccessTools.Field(_lidgrenServerPeerType, "netServer");
                _peerSendMethod = AccessTools.Method(_lidgrenServerPeerType, "Send");
            }

            Type netPeerType = AccessTools.TypeByName("Lidgren.Network.NetPeer");
            if (netPeerType != null)
            {
                _netPeerSocketField = AccessTools.Field(netPeerType, "m_socket");
                _netPeerConnectionsProp = AccessTools.Property(netPeerType, "Connections");
                _netPeerConnectionsField = AccessTools.Field(netPeerType, "m_connections");
            }

            Type cfgType = AccessTools.TypeByName("Lidgren.Network.NetPeerConfiguration");
            if (cfgType != null)
            {
                _cfgMtuField = AccessTools.Field(cfgType, "m_maximumTransmissionUnit");
                _cfgAutoExpandMtuField = AccessTools.Field(cfgType, "m_autoExpandMTU");
                _cfgReceiveBufField = AccessTools.Field(cfgType, "m_receiveBufferSize");
                _cfgSendBufField = AccessTools.Field(cfgType, "m_sendBufferSize");
                _cfgConnTimeoutField = AccessTools.Field(cfgType, "m_connectionTimeout");
                _cfgPingIntervalField = AccessTools.Field(cfgType, "m_pingInterval");
                _cfgResendHandshakeField = AccessTools.Field(cfgType, "m_resendHandshakeInterval");
                _cfgMaxHandshakeAttemptsField = AccessTools.Field(cfgType, "m_maximumHandshakeAttempts");
                _cfgDefaultCapacityField = AccessTools.Field(cfgType, "m_defaultOutgoingMessageCapacity");
                _cfgRecycledCacheField = AccessTools.Field(cfgType, "m_recycledCacheMaxCount");
            }

            Type lidgrenConnType = AccessTools.TypeByName("Barotrauma.Networking.LidgrenConnection");
            if (lidgrenConnType != null)
            {
                _lidgrenConnInnerField = AccessTools.Field(lidgrenConnType, "NetConnection");
            }

            Type netConnType = AccessTools.TypeByName("Lidgren.Network.NetConnection");
            if (netConnType != null)
            {
                _netConnCurrentMtuField = AccessTools.Field(netConnType, "m_currentMTU");
                _netConnResetTimeoutMethod = AccessTools.Method(netConnType, "ResetTimeout", new[] { typeof(double) });
                _netConnAvgRttProp = AccessTools.Property(netConnType, "AverageRoundtripTime");
                _netConnAvgRttField = AccessTools.Field(netConnType, "m_averageRoundtripTime");
            }

            Type netTimeType = AccessTools.TypeByName("Lidgren.Network.NetTime");
            if (netTimeType != null)
            {
                _netTimeNowProp = AccessTools.Property(netTimeType, "Now");
            }

            Type fileSenderType = AccessTools.TypeByName("Barotrauma.Networking.FileSender");
            if (fileSenderType != null)
            {
                _fileSenderChunkLenField = AccessTools.Field(fileSenderType, "chunkLen");
            }

            _semEventsField = AccessTools.Field(typeof(ServerEntityEventManager), "events");
            _semLastSentToAllField = AccessTools.Field(typeof(ServerEntityEventManager), "lastSentToAll");
            _eventResetCreateTimeMethod = AccessTools.Method(typeof(ServerEntityEvent), "ResetCreateTime");
            _serverEventIdField = AccessTools.Field(typeof(NetEntityEvent), "ID");
            _serverEventIdProp = AccessTools.Property(typeof(NetEntityEvent), "ID");
            _serverEventSentField = AccessTools.Field(typeof(NetEntityEvent), "Sent");
            _serverEventSentProp = AccessTools.Property(typeof(NetEntityEvent), "Sent");

            Type offenseType = AccessTools.TypeByName("Barotrauma.DoSProtection+OffenseData");
            if (offenseType != null)
            {
                _dosResetTimerMethod = AccessTools.Method(offenseType, "ResetTimer");
            }

            _clientCharacterField = AccessTools.Field(typeof(Client), "Character");
            _clientCharacterProp = AccessTools.Property(typeof(Client), "Character");
            _clientKickAfkProp = AccessTools.Property(typeof(Client), "KickAFKTimer");
            _clientKickAfkField = AccessTools.Field(typeof(Client), "KickAFKTimer");
            _clientEntityEventLastSentField = AccessTools.Field(typeof(Client), "EntityEventLastSent");
            _clientInGameProp = AccessTools.Property(typeof(Client), "InGame");
            _clientNeedsMidRoundProp = AccessTools.Property(typeof(Client), "NeedsMidRoundSync");
            _clientNeedsMidRoundField = AccessTools.Field(typeof(Client), "NeedsMidRoundSync");
            _clientLastRecvEventIdProp = AccessTools.Property(typeof(Client), "LastRecvEntityEventID");
            _clientLastRecvEventIdField = AccessTools.Field(typeof(Client), "LastRecvEntityEventID");
            _clientUnreceivedCountProp = AccessTools.Property(typeof(Client), "UnreceivedEntityEventCount");
            _clientUnreceivedCountField = AccessTools.Field(typeof(Client), "UnreceivedEntityEventCount");
            _clientMidRoundTimeoutProp = AccessTools.Property(typeof(Client), "MidRoundSyncTimeOut");
            _clientMidRoundTimeoutField = AccessTools.Field(typeof(Client), "MidRoundSyncTimeOut");
            _clientPingField = AccessTools.Field(typeof(Client), "Ping");
            _clientPingProp = AccessTools.Property(typeof(Client), "Ping");

            Type charType = AccessTools.TypeByName("Barotrauma.Character");
            if (charType != null)
            {
                _charClientDisconnectedProp = AccessTools.Property(charType, "ClientDisconnected");
                _charClientDisconnectedField = AccessTools.Field(charType, "ClientDisconnected");
            }
        }

        private static double GetNetTimeNow()
        {
            try
            {
                if (_netTimeNowProp != null)
                {
                    return (double)_netTimeNowProp.GetValue(null);
                }
            }
            catch { }
            return Timing.TotalTime;
        }

        private static void ApplyServerSettingsFloors(ServerSettings settings)
        {
            if (settings == null) return;
            EnsureMinFloat(settings, "TimeoutThresholdInGame", FloorTimeoutInGame);
            EnsureMinFloat(settings, "TimeoutThresholdNotInGame", FloorTimeoutNotInGame);
            EnsureMinFloat(settings, "RoundStartSyncDuration", FloorRoundStartSyncDuration);
            EnsureMinFloat(settings, "EventRemovalTime", FloorEventRemovalTime);
            EnsureMinFloat(settings, "OldReceivedEventKickTime", FloorOldReceivedEventKickTime);
            EnsureMinFloat(settings, "OldEventKickTime", FloorOldEventKickTime);
            EnsureMinFloat(settings, "MinimumMidRoundSyncTimeout", FloorMinimumMidRoundSyncTimeout);

            try
            {
                PropertyInfo p = AccessTools.Property(typeof(ServerSettings), "MaxPacketAmount");
                if (p != null)
                {
                    int cur = (int)p.GetValue(settings);
                    if (cur > 0 && cur < FloorMaxPacketAmount)
                    {
                        MethodInfo setter = p.GetSetMethod(true);
                        if (setter != null) setter.Invoke(settings, new object[] { FloorMaxPacketAmount });
                        else AccessTools.Field(typeof(ServerSettings), "<MaxPacketAmount>k__BackingField")?.SetValue(settings, FloorMaxPacketAmount);
                    }
                }
            }
            catch { }
        }

        private static void EnsureMinFloat(ServerSettings settings, string propName, float floor)
        {
            try
            {
                PropertyInfo p = AccessTools.Property(typeof(ServerSettings), propName);
                if (p == null) return;
                float cur = Convert.ToSingle(p.GetValue(settings));
                if (cur < floor)
                {
                    MethodInfo setter = p.GetSetMethod(true);
                    if (setter != null)
                    {
                        setter.Invoke(settings, new object[] { floor });
                    }
                    else
                    {
                        AccessTools.Field(typeof(ServerSettings), $"<{propName}>k__BackingField")?.SetValue(settings, floor);
                    }
                }
            }
            catch { }
        }

        private static void TuneLiveServerPeer(GameServer server)
        {
            if (server == null || _serverPeerField == null) return;
            try
            {
                object peer = _serverPeerField.GetValue(server);
                TuneLidgrenPeerObject(peer);
            }
            catch { }
        }

        private static void TuneLidgrenPeerObject(object peer)
        {
            if (peer == null || _lidgrenServerPeerType == null || !_lidgrenServerPeerType.IsInstanceOfType(peer)) return;

            try
            {
                object cfg = _netPeerConfigField?.GetValue(peer);
                if (cfg != null)
                {
                    _cfgPingIntervalField?.SetValue(cfg, TargetPingInterval);
                    _cfgConnTimeoutField?.SetValue(cfg, TargetConnectionTimeout);
                    _cfgResendHandshakeField?.SetValue(cfg, TargetResendHandshakeInterval);
                    _cfgMaxHandshakeAttemptsField?.SetValue(cfg, TargetMaxHandshakeAttempts);
                    _cfgMtuField?.SetValue(cfg, SafeLidgrenMtu);
                    _cfgAutoExpandMtuField?.SetValue(cfg, false);
                    _cfgReceiveBufField?.SetValue(cfg, TargetSocketBufferBytes);
                    _cfgSendBufField?.SetValue(cfg, TargetSocketBufferBytes);
                    _cfgDefaultCapacityField?.SetValue(cfg, TargetOutgoingCapacity);
                    _cfgRecycledCacheField?.SetValue(cfg, TargetRecycledCacheMax);
                }

                object netServer = _netServerField?.GetValue(peer);
                if (netServer != null)
                {
                    ResizeBoundSocket(netServer);
                }
                _lidgrenTunedOnce = true;
            }
            catch (Exception ex)
            {
                LogWarn("[HostingNetFix C#] TuneLidgrenPeerObject error: " + ex.Message);
            }
        }

        private static void ResizeBoundSocket(object netServer)
        {
            try
            {
                if (_netPeerSocketField?.GetValue(netServer) is Socket sock)
                {
                    try
                    {
                        sock.ReceiveBufferSize = TargetSocketBufferBytes;
                    }
                    catch
                    {
                        try { sock.ReceiveBufferSize = FallbackSocketBufferBytes; } catch { }
                    }
                    try
                    {
                        sock.SendBufferSize = TargetSocketBufferBytes;
                    }
                    catch
                    {
                        try { sock.SendBufferSize = FallbackSocketBufferBytes; } catch { }
                    }
                    _lastConfiguredSocketRecv = sock.ReceiveBufferSize;
                    _lastConfiguredSocketSend = sock.SendBufferSize;
                }
            }
            catch { }
        }

        private static void ClampFileSenderChunk(GameServer server)
        {
            if (server == null || _fileSenderField == null || _fileSenderChunkLenField == null) return;
            try
            {
                object fs = _fileSenderField.GetValue(server);
                if (fs != null)
                {
                    int cur = (int)_fileSenderChunkLenField.GetValue(fs);
                    if (cur > MaxFileSenderChunkLen)
                    {
                        _fileSenderChunkLenField.SetValue(fs, MaxFileSenderChunkLen);
                    }
                }
            }
            catch { }
        }

        private static void ClampNetConnection(object netConn, bool resetTimeout)
        {
            if (netConn == null) return;
            try
            {
                if (_netConnCurrentMtuField != null)
                {
                    int curMtu = (int)_netConnCurrentMtuField.GetValue(netConn);
                    if (curMtu > SafeLidgrenMtu)
                    {
                        _netConnCurrentMtuField.SetValue(netConn, SafeLidgrenMtu);
                    }
                }
                if (resetTimeout && _netConnResetTimeoutMethod != null)
                {
                    _netConnResetTimeoutMethod.Invoke(netConn, new object[] { GetNetTimeNow() });
                }
            }
            catch { }
        }

        private static object GetInnerNetConnection(Client c)
        {
            if (c?.Connection == null || _lidgrenConnInnerField == null) return null;
            try
            {
                return _lidgrenConnInnerField.GetValue(c.Connection);
            }
            catch
            {
                return null;
            }
        }

        private static void ResetAllConnectionTimeouts(GameServer server)
        {
            if (server == null) return;
            double now = GetNetTimeNow();
            try
            {
                object peer = _serverPeerField?.GetValue(server);
                object netServer = peer != null ? _netServerField?.GetValue(peer) : null;
                IEnumerable conns = null;
                if (netServer != null)
                {
                    conns = _netPeerConnectionsProp?.GetValue(netServer) as IEnumerable
                            ?? _netPeerConnectionsField?.GetValue(netServer) as IEnumerable;
                }
                if (conns != null)
                {
                    foreach (object nc in conns)
                    {
                        ClampNetConnection(nc, resetTimeout: true);
                    }
                    return;
                }
            }
            catch { }

            // Fallback via ConnectedClients
            try
            {
                foreach (Client c in server.ConnectedClients)
                {
                    object nc = GetInnerNetConnection(c);
                    if (nc != null) ClampNetConnection(nc, resetTimeout: true);
                }
            }
            catch { }
        }

        private static void ResetAllQueuedEventTimes(GameServer server)
        {
            if (server == null || _entityEventManagerField == null || _semEventsField == null || _eventResetCreateTimeMethod == null) return;
            try
            {
                object sem = _entityEventManagerField.GetValue(server);
                if (sem == null) return;
                if (_semEventsField.GetValue(sem) is IList events)
                {
                    for (int i = 0; i < events.Count; i++)
                    {
                        object ev = events[i];
                        if (ev != null) _eventResetCreateTimeMethod.Invoke(ev, null);
                    }
                }
            }
            catch { }
        }

        private static double GetRoundElapsedSeconds(GameServer server)
        {
            if (server == null || _roundStartTimeField == null) return 0.0;
            try
            {
                DateTime rst = (DateTime)_roundStartTimeField.GetValue(server);
                if (rst == default) return 0.0;
                return Math.Max(0.0, (DateTime.Now - rst).TotalSeconds);
            }
            catch
            {
                return 0.0;
            }
        }

        private static bool GetClientBool(Client c, PropertyInfo prop, FieldInfo field)
        {
            try
            {
                if (prop != null) return (bool)prop.GetValue(c);
                if (field != null) return (bool)field.GetValue(c);
            }
            catch { }
            return false;
        }

        private static ushort GetClientUShort(Client c, PropertyInfo prop, FieldInfo field)
        {
            try
            {
                if (prop != null) return Convert.ToUInt16(prop.GetValue(c));
                if (field != null) return Convert.ToUInt16(field.GetValue(c));
            }
            catch { }
            return 0;
        }

        private static double GetClientPingSec(Client c)
        {
            double pingSec = 0.05;
            try
            {
                if (_clientPingProp != null) pingSec = Convert.ToDouble(_clientPingProp.GetValue(c)) / 1000.0;
                else if (_clientPingField != null) pingSec = Convert.ToDouble(_clientPingField.GetValue(c)) / 1000.0;
            }
            catch { }

            try
            {
                object nc = GetInnerNetConnection(c);
                if (nc != null)
                {
                    double lidgrenRtt = 0.0;
                    if (_netConnAvgRttProp != null) lidgrenRtt = Convert.ToDouble(_netConnAvgRttProp.GetValue(nc));
                    else if (_netConnAvgRttField != null) lidgrenRtt = Convert.ToDouble(_netConnAvgRttField.GetValue(nc));
                    if (lidgrenRtt > pingSec) pingSec = lidgrenRtt;
                }
            }
            catch { }

            return Math.Clamp(pingSec, 0.04, 1.0);
        }

        private static bool IdMoreRecent(ushort a, ushort b)
        {
            int diff = a - b;
            return (diff > 0 && diff < 32768) || diff < -32768;
        }

        private static ushort GetEventId(object ev)
        {
            try
            {
                if (_serverEventIdProp != null) return Convert.ToUInt16(_serverEventIdProp.GetValue(ev));
                if (_serverEventIdField != null) return Convert.ToUInt16(_serverEventIdField.GetValue(ev));
            }
            catch { }
            return 0;
        }

        private static void MarkEventSent(object ev)
        {
            try
            {
                if (_serverEventSentProp != null && _serverEventSentProp.CanWrite) _serverEventSentProp.SetValue(ev, true);
                else if (_serverEventSentField != null) _serverEventSentField.SetValue(ev, true);
            }
            catch { }
        }

        // ==================== HARMONY PATCHES ====================

        private static void Postfix_LidgrenStart(object __instance)
        {
            TuneLidgrenPeerObject(__instance);
            ApplyServerSettingsFloors(GameMain.Server?.ServerSettings);
            ClampFileSenderChunk(GameMain.Server);
        }

        private static void Postfix_HandleConnection(object inc)
        {
            if (inc == null) return;
            try
            {
                PropertyInfo scProp = AccessTools.Property(inc.GetType(), "SenderConnection");
                object senderConn = scProp?.GetValue(inc);
                if (senderConn != null)
                {
                    ClampNetConnection(senderConn, resetTimeout: true);
                }
            }
            catch { }
        }

        private static void Postfix_GetMTU(ref int __result)
        {
            if (__result > SafeLidgrenMtu)
            {
                __result = SafeLidgrenMtu;
            }
        }

        private static bool Prefix_ReadDataMessage(GameServer __instance, NetworkConnection sender, IReadMessage inc)
        {
            if (!_hasRequestFinalizeByte || sender == null || inc == null) return true;
            try
            {
                if (inc.LengthBits - inc.BitPosition < 8) return true;
                int savedBitPos = inc.BitPosition;
                byte header = inc.ReadByte();
                inc.BitPosition = savedBitPos;

                if (header == _requestFinalizeByte)
                {
                    lock (StateLock)
                    {
                        if (!AwaitingFinalizeByConn.ContainsKey(sender))
                        {
                            AwaitingFinalizeByConn[sender] = new FinalizePending
                            {
                                LastSentTime = 0.0,
                                RetryCount = 0
                            };
                        }
                    }

                    if (!__instance.GameStarted)
                    {
                        return false;
                    }
                }
            }
            catch { }
            return true;
        }

        private static void Postfix_GameServerUpdate(GameServer __instance, float deltaTime)
        {
            if (__instance == null) return;

            if (!_lidgrenTunedOnce)
            {
                TuneLiveServerPeer(__instance);
                ClampFileSenderChunk(__instance);
            }

            bool isStarted = __instance.GameStarted;
            double now = Timing.TotalTime;

            if (isStarted && !_wasGameStarted)
            {
                ApplyServerSettingsFloors(__instance.ServerSettings);
                TuneLiveServerPeer(__instance);
                ClampFileSenderChunk(__instance);
                ResetAllConnectionTimeouts(__instance);
                ResetAllQueuedEventTimes(__instance);

                if (_hasSendRoundStartFinalize)
                {
                    List<KeyValuePair<NetworkConnection, FinalizePending>> snapshot;
                    lock (StateLock)
                    {
                        snapshot = new List<KeyValuePair<NetworkConnection, FinalizePending>>(AwaitingFinalizeByConn);
                    }
                    foreach (var kv in snapshot)
                    {
                        Client client = FindConnectedClient(__instance, kv.Key);
                        if (client == null)
                        {
                            lock (StateLock) { AwaitingFinalizeByConn.Remove(kv.Key); }
                            continue;
                        }
                        if (GetClientBool(client, _clientInGameProp, null))
                        {
                            lock (StateLock) { AwaitingFinalizeByConn.Remove(kv.Key); }
                            continue;
                        }
                        try
                        {
                            _sendRoundStartFinalizeMethod.Invoke(__instance, new object[] { client });
                            kv.Value.LastSentTime = now;
                            kv.Value.RetryCount = 1;
                        }
                        catch { }
                    }
                }
            }
            else if (!isStarted && _wasGameStarted)
            {
                lock (StateLock)
                {
                    AwaitingFinalizeByConn.Clear();
                    SyncStates.Clear();
                }
            }

            if (isStarted)
            {
                // Keep retrying STARTGAMEFINALIZE for slow/lossy clients until InGame becomes true
                if (_hasSendRoundStartFinalize && AwaitingFinalizeByConn.Count > 0)
                {
                    List<KeyValuePair<NetworkConnection, FinalizePending>> snapshot;
                    lock (StateLock)
                    {
                        snapshot = new List<KeyValuePair<NetworkConnection, FinalizePending>>(AwaitingFinalizeByConn);
                    }
                    foreach (var kv in snapshot)
                    {
                        Client client = FindConnectedClient(__instance, kv.Key);
                        if (client == null || GetClientBool(client, _clientInGameProp, null))
                        {
                            lock (StateLock) { AwaitingFinalizeByConn.Remove(kv.Key); }
                            continue;
                        }
                        if (kv.Value.RetryCount < FinalizeMaxRetries && now - kv.Value.LastSentTime >= FinalizeRetryIntervalSec)
                        {
                            try
                            {
                                _sendRoundStartFinalizeMethod.Invoke(__instance, new object[] { client });
                                kv.Value.LastSentTime = now;
                                kv.Value.RetryCount++;
                            }
                            catch { }
                        }
                        else if (kv.Value.RetryCount >= FinalizeMaxRetries && now - kv.Value.LastSentTime >= FinalizeRetryIntervalSec * 2)
                        {
                            lock (StateLock) { AwaitingFinalizeByConn.Remove(kv.Key); }
                        }
                    }
                }

                // Shield queued events from server main-thread lag spikes
                if (deltaTime > 0.5f && now - _lastLagSpikeResetTime >= 2.0)
                {
                    _lastLagSpikeResetTime = now;
                    ResetAllQueuedEventTimes(__instance);
                }
            }

            _wasGameStarted = isStarted;
        }

        private static void Postfix_ClientWrite(GameServer __instance, Client c)
        {
            if (__instance == null || c == null || !__instance.GameStarted) return;
            if (GetClientBool(c, _clientInGameProp, null)) return;
            if (c.Connection == null || c.Connection.Status != NetworkConnectionStatus.Connected) return;

            double elapsed = GetRoundElapsedSeconds(__instance);
            if (elapsed >= RoundStartGraceSec) return;

            try
            {
                object ch = _clientCharacterProp != null ? _clientCharacterProp.GetValue(c) : _clientCharacterField?.GetValue(c);
                if (ch != null)
                {
                    if (_charClientDisconnectedProp != null && _charClientDisconnectedProp.CanWrite)
                        _charClientDisconnectedProp.SetValue(ch, false);
                    else if (_charClientDisconnectedField != null)
                        _charClientDisconnectedField.SetValue(ch, false);
                }
                if (_clientKickAfkProp != null && _clientKickAfkProp.CanWrite)
                    _clientKickAfkProp.SetValue(c, 0.0f);
                else if (_clientKickAfkField != null)
                    _clientKickAfkField.SetValue(c, 0.0f);
            }
            catch { }
        }

        private static void Postfix_InitClientMidRoundSync(Client client)
        {
            if (client == null) return;
            if (!GetClientBool(client, _clientNeedsMidRoundProp, _clientNeedsMidRoundField)) return;
            try
            {
                ushort unreceived = GetClientUShort(client, _clientUnreceivedCountProp, _clientUnreceivedCountField);
                double desiredTimeout = Timing.TotalTime + Math.Max(180.0, 60.0 + unreceived * 0.06);
                double cur = 0.0;
                if (_clientMidRoundTimeoutProp != null) cur = Convert.ToDouble(_clientMidRoundTimeoutProp.GetValue(client));
                else if (_clientMidRoundTimeoutField != null) cur = Convert.ToDouble(_clientMidRoundTimeoutField.GetValue(client));

                if (cur < desiredTimeout)
                {
                    if (_clientMidRoundTimeoutProp != null && _clientMidRoundTimeoutProp.CanWrite)
                        _clientMidRoundTimeoutProp.SetValue(client, desiredTimeout);
                    else if (_clientMidRoundTimeoutField != null)
                        _clientMidRoundTimeoutField.SetValue(client, desiredTimeout);
                }
            }
            catch { }
        }

        private static void Prefix_CreateEvent(object __instance)
        {
            if (__instance == null || _semEventsField == null || _semLastSentToAllField == null) return;
            GameServer server = GameMain.Server;
            if (server == null) return;

            try
            {
                if (!(_semEventsField.GetValue(__instance) is IList events)) return;
                if (events.Count >= MaxEventsBeforePrune) return;

                ushort lastSentToAll = Convert.ToUInt16(_semLastSentToAllField.GetValue(__instance));
                double roundElapsed = GetRoundElapsedSeconds(server);
                bool changed = false;

                foreach (Client c in server.ConnectedClients)
                {
                    if (c == null || c.SpectateOnly) continue;
                    bool inGame = GetClientBool(c, _clientInGameProp, null);
                    bool needsMid = GetClientBool(c, _clientNeedsMidRoundProp, _clientNeedsMidRoundField);
                    ushort lastAck = GetClientUShort(c, _clientLastRecvEventIdProp, _clientLastRecvEventIdField);

                    if ((inGame && !needsMid) || (!inGame && roundElapsed < RoundStartGraceSec))
                    {
                        if (IdMoreRecent(lastSentToAll, lastAck))
                        {
                            lastSentToAll = lastAck;
                            changed = true;
                        }
                    }
                }

                if (changed)
                {
                    _semLastSentToAllField.SetValue(__instance, lastSentToAll);
                }
            }
            catch { }
        }

        private static void Postfix_EventManagerWrite(Client client, ref List<NetEntityEvent> sentEvents)
        {
            if (_inAcceleratorWrite || client == null || sentEvents == null || sentEvents.Count == 0) return;

            try
            {
                double now = GetNetTimeNow();
                ushort ack = GetClientUShort(client, _clientLastRecvEventIdProp, _clientLastRecvEventIdField);
                bool needsMid = GetClientBool(client, _clientNeedsMidRoundProp, _clientNeedsMidRoundField);
                ushort headId = GetEventId(sentEvents[0]);
                ushort expectedHead = (ushort)(ack + 1);
                bool isBlockingHead = (headId == expectedHead) || (needsMid && headId == 1);
                double rtt = GetClientPingSec(client);

                ClientSyncState st;
                lock (StateLock)
                {
                    if (!SyncStates.TryGetValue(client, out st))
                    {
                        st = new ClientSyncState
                        {
                            LastAckedId = ack,
                            HasAcked = true,
                            LastAckAdvanceTime = now,
                            LastHeadId = isBlockingHead ? headId : expectedHead,
                            HasHead = isBlockingHead,
                            ConsecutiveHeadResends = 0,
                            LastRttSec = rtt
                        };
                        SyncStates[client] = st;
                    }
                    else
                    {
                        st.LastRttSec = rtt;
                        if (!st.HasAcked || ack != st.LastAckedId)
                        {
                            st.LastAckedId = ack;
                            st.HasAcked = true;
                            st.LastAckAdvanceTime = now;
                            st.ConsecutiveHeadResends = 0;
                            st.HasHead = false;
                        }
                        if (isBlockingHead)
                        {
                            if (st.HasHead && st.LastHeadId == headId)
                            {
                                st.ConsecutiveHeadResends++;
                            }
                            else
                            {
                                st.LastHeadId = headId;
                                st.HasHead = true;
                                st.ConsecutiveHeadResends = 0;
                            }
                        }
                    }
                }

                double vanillaMinInterval = 0.044;
                try
                {
                    TimeSpan ui = default;
                    if (_gameServerUpdateIntervalProp != null && GameMain.Server != null)
                        ui = (TimeSpan)_gameServerUpdateIntervalProp.GetValue(GameMain.Server);
                    else if (_gameServerUpdateIntervalField != null && GameMain.Server != null)
                        ui = (TimeSpan)_gameServerUpdateIntervalField.GetValue(GameMain.Server);
                    if (ui.TotalSeconds > 0.0)
                        vanillaMinInterval = Math.Min(Math.Max(0.01, ui.TotalSeconds * 2.0), 0.5);
                }
                catch { }

                double desiredInterval = (st.ConsecutiveHeadResends >= 4 && now - st.LastAckAdvanceTime > 1.5)
                    ? 0.45
                    : Math.Clamp(rtt * 1.6 + 0.06, 0.12, 0.60);

                double extraOffset = Math.Max(0.0, desiredInterval - vanillaMinInterval);
                if (extraOffset > 0.0 && _clientEntityEventLastSentField?.GetValue(client) is Dictionary<ushort, double> lastSentMap)
                {
                    double stamped = now + extraOffset;
                    for (int i = 0; i < sentEvents.Count; i++)
                    {
                        ushort eid = GetEventId(sentEvents[i]);
                        lastSentMap[eid] = stamped;
                    }
                }
            }
            catch { }
        }

        private static void Postfix_ClientWriteIngame(GameServer __instance, Client c)
        {
            if (_inAcceleratorWrite || __instance == null || c == null || c.Connection == null) return;
            if (!__instance.GameStarted || _serverPeerField == null || _peerSendMethod == null || _entityEventManagerField == null) return;

            ClientSyncState st;
            lock (StateLock)
            {
                if (!SyncStates.TryGetValue(c, out st)) return;
            }

            try
            {
                object peer = _serverPeerField.GetValue(__instance);
                ServerEntityEventManager sem = _entityEventManagerField.GetValue(__instance) as ServerEntityEventManager;
                if (peer == null || sem == null) return;

                double now = GetNetTimeNow();
                bool needsMid = GetClientBool(c, _clientNeedsMidRoundProp, _clientNeedsMidRoundField);

                // 1. Reliable rescue packet when client is stuck on the same head event ID
                if (st.ConsecutiveHeadResends >= 3 && now - st.LastReliableRescueTime > 1.5)
                {
                    _inAcceleratorWrite = true;
                    try
                    {
                        Dictionary<ushort, double> lastSentMap = _clientEntityEventLastSentField?.GetValue(c) as Dictionary<ushort, double>;
                        ushort ack = GetClientUShort(c, _clientLastRecvEventIdProp, _clientLastRecvEventIdField);
                        ushort expectedHead = (ushort)(ack + 1);
                        // Clear blocking head timestamps temporarily so GetEventsToSync includes the stuck event batch
                        if (lastSentMap != null)
                        {
                            lastSentMap.Remove(st.LastHeadId);
                            lastSentMap.Remove(expectedHead);
                        }

                        var outmsg = new WriteOnlyMessage();
                        outmsg.WriteByte((byte)ServerPacketHeader.UPDATE_INGAME);
                        outmsg.WriteSingle((float)now);
                        outmsg.WriteSingle(GetEndRoundTimeRemaining(__instance));

                        List<NetEntityEvent> sentEvents;
                        using (var seg = SegmentTableWriter<ServerNetSegment>.StartWriting(outmsg))
                        {
                            sem.Write(seg, c, outmsg, out sentEvents);
                        }

                        if (sentEvents != null && sentEvents.Count > 0)
                        {
                            _peerSendMethod.Invoke(peer, new object[] { outmsg, c.Connection, DeliveryMethod.Reliable, true });
                            double backoffStamp = now + 0.50;
                            for (int i = 0; i < sentEvents.Count; i++)
                            {
                                MarkEventSent(sentEvents[i]);
                                if (lastSentMap != null)
                                {
                                    lastSentMap[GetEventId(sentEvents[i])] = backoffStamp;
                                }
                            }
                            lock (StateLock)
                            {
                                st.LastReliableRescueTime = now;
                                st.TotalReliableRescues++;
                            }
                        }
                    }
                    finally
                    {
                        _inAcceleratorWrite = false;
                    }
                    return;
                }

                // 2. Catch-up accelerator when client is actively ACKing and far behind
                int queuedCount = 0;
                if (_semEventsField?.GetValue(sem) is IList evList)
                {
                    queuedCount = evList.Count;
                }

                if ((needsMid || queuedCount > CatchUpBehindThreshold) &&
                    now - st.LastAckAdvanceTime < 1.0 &&
                    st.ConsecutiveHeadResends <= 2)
                {
                    _inAcceleratorWrite = true;
                    try
                    {
                        for (int i = 0; i < ExtraCatchUpPackets; i++)
                        {
                            var outmsg = new WriteOnlyMessage();
                            outmsg.WriteByte((byte)ServerPacketHeader.UPDATE_INGAME);
                            outmsg.WriteSingle((float)now);
                            outmsg.WriteSingle(GetEndRoundTimeRemaining(__instance));

                            List<NetEntityEvent> sentEvents;
                            using (var seg = SegmentTableWriter<ServerNetSegment>.StartWriting(outmsg))
                            {
                                sem.Write(seg, c, outmsg, out sentEvents);
                            }

                            if (sentEvents == null || sentEvents.Count == 0) break;

                            _peerSendMethod.Invoke(peer, new object[] { outmsg, c.Connection, DeliveryMethod.Unreliable, true });
                            lock (StateLock)
                            {
                                st.TotalAcceleratorPackets++;
                            }
                        }
                    }
                    finally
                    {
                        _inAcceleratorWrite = false;
                    }
                }
            }
            catch { }
        }

        private static bool Prefix_DoSUpdateOffense(Client client, object data)
        {
            if (client == null || data == null || _dosResetTimerMethod == null) return true;
            GameServer server = GameMain.Server;
            if (server == null) return true;

            try
            {
                bool shield = !server.GameStarted
                              || GetRoundElapsedSeconds(server) < DoSGraceSec
                              || !GetClientBool(client, _clientInGameProp, null)
                              || GetClientBool(client, _clientNeedsMidRoundProp, _clientNeedsMidRoundField);

                if (shield)
                {
                    _dosResetTimerMethod.Invoke(data, null);
                }
            }
            catch { }
            return true;
        }

        private static float GetEndRoundTimeRemaining(GameServer server)
        {
            try
            {
                if (_endRoundTimeRemainingProp != null)
                {
                    return Convert.ToSingle(_endRoundTimeRemainingProp.GetValue(server));
                }
            }
            catch { }
            return 0.0f;
        }

        private static Client FindConnectedClient(GameServer server, NetworkConnection conn)
        {
            if (server == null || conn == null) return null;
            foreach (Client c in server.ConnectedClients)
            {
                if (c != null && c.Connection == conn) return c;
            }
            return null;
        }

        private void RegisterConsoleCommand()
        {
            _netfixCommand = new DebugConsole.Command("netfix", "netfix [status] - HostingNetFix v2.0.0 diagnostics", (string[] args) =>
            {
                GameServer srv = GameMain.Server;
                ServerSettings ss = srv?.ServerSettings;
                LogInfo("=== HostingNetFix v2.0.0 Status ===");
                LogInfo($"Active patches ({ActivePatches.Count}): {string.Join(", ", ActivePatches)}");
                LogInfo($"Lidgren: MTU={SafeLidgrenMtu}, Timeout={TargetConnectionTimeout:0}s, PingInterval={TargetPingInterval:0.0}s, SockBuf={_lastConfiguredSocketRecv}/{_lastConfiguredSocketSend}, Tuned={_lidgrenTunedOnce}");
                if (ss != null)
                {
                    LogInfo($"Settings: TimeoutInGame={GetPropStr(ss, "TimeoutThresholdInGame")}, TimeoutNotInGame={GetPropStr(ss, "TimeoutThresholdNotInGame")}, RoundStartSync={GetPropStr(ss, "RoundStartSyncDuration")}, EventRemoval={GetPropStr(ss, "EventRemovalTime")}, OldRecvKick={GetPropStr(ss, "OldReceivedEventKickTime")}, OldEventKick={GetPropStr(ss, "OldEventKickTime")}, MinMidRound={GetPropStr(ss, "MinimumMidRoundSyncTimeout")}, MaxPkt={GetPropStr(ss, "MaxPacketAmount")}");
                }
                int evCount = 0;
                if (srv != null && _entityEventManagerField?.GetValue(srv) is ServerEntityEventManager sem && _semEventsField?.GetValue(sem) is IList evs)
                {
                    evCount = evs.Count;
                }
                LogInfo($"Queued events: {evCount} | AwaitingFinalize: {AwaitingFinalizeByConn.Count} | GameStarted: {srv?.GameStarted}");
                if (srv != null)
                {
                    foreach (Client c in srv.ConnectedClients)
                    {
                        if (c == null) continue;
                        double rttMs = GetClientPingSec(c) * 1000.0;
                        bool inGame = GetClientBool(c, _clientInGameProp, null);
                        bool mid = GetClientBool(c, _clientNeedsMidRoundProp, _clientNeedsMidRoundField);
                        ushort ack = GetClientUShort(c, _clientLastRecvEventIdProp, _clientLastRecvEventIdField);
                        int rescues = 0, accel = 0, stuck = 0;
                        lock (StateLock)
                        {
                            if (SyncStates.TryGetValue(c, out ClientSyncState cs))
                            {
                                rescues = cs.TotalReliableRescues;
                                accel = cs.TotalAcceleratorPackets;
                                stuck = cs.ConsecutiveHeadResends;
                            }
                        }
                        LogInfo($"  Client '{c.Name}': InGame={inGame}, MidSync={mid}, RTT={rttMs:0}ms, AckID={ack}, Stuck={stuck}, Rescues={rescues}, Accel={accel}");
                    }
                }
            });
            DebugConsole.Commands.Add(_netfixCommand);
        }

        private static string GetPropStr(object obj, string propName)
        {
            try
            {
                PropertyInfo p = AccessTools.Property(obj.GetType(), propName);
                return p?.GetValue(obj)?.ToString() ?? "?";
            }
            catch
            {
                return "?";
            }
        }

        private static void LogInfo(string msg)
        {
            try { DebugConsole.NewMessage(msg, Color.Cyan); } catch { Console.WriteLine(msg); }
        }

        private static void LogWarn(string msg)
        {
            try { DebugConsole.NewMessage(msg, Color.Yellow); } catch { Console.WriteLine(msg); }
        }
    }
}
EOF_CS_FALLBACK
else
tr -d '\r' < "${CS_SCRIPT_PATH}.tmp" > "${CS_SCRIPT_PATH}"
rm -f "${CS_SCRIPT_PATH}.tmp" 2>/dev/null || true
fi

# Сбрасываем кэш компиляции LuaCs.Temp при изменении хэша HostingNetFixPlugin.cs
if command -v sha256sum >/dev/null 2>&1; then
    NEW_CS_HASH=$(sha256sum "${CS_SCRIPT_PATH}" | awk '{print $1}')
else
    NEW_CS_HASH=$(wc -c < "${CS_SCRIPT_PATH}" | tr -d ' ')
fi
OLD_CS_HASH=""
[ -f "${CS_HASH_FILE}" ] && OLD_CS_HASH=$(cat "${CS_HASH_FILE}" 2>/dev/null || true)
if [ -n "${NEW_CS_HASH}" ] && [ "${NEW_CS_HASH}" != "${OLD_CS_HASH}" ]; then
    rm -rf "LuaCs.Temp" 2>/dev/null || true
    printf '%s' "${NEW_CS_HASH}" > "${CS_HASH_FILE}"
    echo "[HostingNetFix] Обнаружена новая версия C#-плагина — кэш LuaCs.Temp очищен"
fi

# 2b. Скачиваем Lua-компаньон (с резервной локальной записью)
if ! curl -fsSL "https://raw.githubusercontent.com/VORON2272/barotrauma-netfix/main/LocalMods/HostingNetFix/Lua/Autorun/hosting_netfix.lua" -o "${LUA_SCRIPT_PATH}.tmp" 2>/dev/null || [ ! -s "${LUA_SCRIPT_PATH}.tmp" ]; then
rm -f "${LUA_SCRIPT_PATH}.tmp" 2>/dev/null || true
cat << 'EOF_LUA_FALLBACK' > "${LUA_SCRIPT_PATH}"
-- LocalMods/HostingNetFix/Lua/Autorun/hosting_netfix.lua (v2.0.0, Barotrauma v1.15.40.0+)
-- Серверный Lua-компаньон HostingNetFix v2.0.0:
-- 1. Автоопределение C# Harmony-плагина (через _G.__HostingNetFixCSActive или команду netfix):
--    если C# плагин активен, тяжёлые MoonSharp-хуки на Lidgren (GetMTU / ForwardToLidgren) пропускаются.
-- 2. Fallback-ограничение MTU в Lidgren (1120 байт), если C# скрипты отключены.
-- 3. Применение настроек из панели Pterodactyl (LocalMods/HostingNetFix/Lua/panel_settings.lua).
-- 4. Защита от падения ServerSettings.get_MissionTypes (ArgumentNullException).
-- 5. Сжатие A2S_RULES через Steamworks.SteamServer.SetKey (видимость сервера в РФ/ТСПУ).
-- 6. Очистка управляющих символов в имени сервера.
-- 7. Точечная досылка лобби только тем клиентам, у которых LastRecvLobbyUpdate == 0 (без глобального LastUpdateID++).

if not SERVER then return end
if _G.__HostingNetFixV2Loaded then return end
_G.__HostingNetFixV2Loaded = true

local modPath = ...
local SAFE_LIDGREN_MTU = 1120
local lidgrenFallbackActive = false
local hasDirectClientWriteLobby = false

-- 1. Регистрация необходимых типов в MoonSharp
pcall(function() LuaUserData.RegisterType("Barotrauma.Networking.Client") end)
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

-- 7. Точечная досылка состояния лобби ТОЛЬКО если клиент реально не получил начальное обновление (LastRecvLobbyUpdate == 0)
local function resyncClientLobbyIfNeeded(client)
    if not client or Game.RoundStarted then return end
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
            local lastRecv = client.LastRecvLobbyUpdate
            if lastRecv == nil or tonumber(lastRecv) == 0 then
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

print("[HostingNetFix] v2.0.0 Lua companion loaded (CSharpActive=" .. tostring(csActive) .. ", DirectLobby=" .. tostring(hasDirectClientWriteLobby) .. ", FallbackMTU=" .. (lidgrenFallbackActive and tostring(SAFE_LIDGREN_MTU) or (csActive and "managed-by-cs" or "sandbox")) .. ")")
EOF_LUA_FALLBACK
else
tr -d '\r' < "${LUA_SCRIPT_PATH}.tmp" > "${LUA_SCRIPT_PATH}"
rm -f "${LUA_SCRIPT_PATH}.tmp" 2>/dev/null || true
fi
else
    rm -rf "${MOD_DIR}" 2>/dev/null || true
    if [ -f "config_player.xml" ]; then
        sed -i '/HostingNetFix/d' "config_player.xml"
    fi
fi
mkdir -p "${MOD_DIR}/Lua" 2>/dev/null || true

# 3. Авто-ремонт DedicatedServer.dll, установка и дедупликация плагина LuaCsForBarotrauma (Workshop 2559634234)
STEAMCMD_EXEC=""
for CANDIDATE in "$PWD/steamcmd/steamcmd.sh" "/mnt/server/steamcmd/steamcmd.sh" "$HOME/steamcmd/steamcmd.sh" "/home/steam/steamcmd/steamcmd.sh"; do
    if [ -f "$CANDIDATE" ]; then
        STEAMCMD_EXEC="$CANDIDATE"
        break
    fi
done
[ -z "$STEAMCMD_EXEC" ] && command -v steamcmd >/dev/null 2>&1 && STEAMCMD_EXEC="steamcmd"

if [ -f "DedicatedServer.dll" ] && [ ! -f "EosInterface.dll" ] && grep -aq "EosInterface" DedicatedServer.dll 2>/dev/null; then
    echo "[LuaCs/Fix] Обнаружен устаревший DedicatedServer.dll поверх новой Barotrauma — восстанавливаем файлы игры через SteamCMD..."
    if [ -n "$STEAMCMD_EXEC" ]; then
        $STEAMCMD_EXEC +force_install_dir "$PWD" +login "${STEAM_USER:-anonymous}" "${STEAM_PASS:-}" "${STEAM_AUTH:-}" +app_update 1026340 validate +quit || true
        chmod +x ./DedicatedServer 2>/dev/null || true
    fi
    if [ -d "LocalMods/LuaCsForBarotrauma" ] && [ ! -f "LocalMods/LuaCsForBarotrauma/PluginInfo.xml" ]; then
        rm -rf "LocalMods/LuaCsForBarotrauma" 2>/dev/null || true
    fi
fi

if [ ! -f "EosInterface.dll" ] && [ -d "LocalMods/LuaCsForBarotrauma" ] && [ ! -f "LocalMods/LuaCsForBarotrauma/PluginInfo.xml" ]; then
    rm -rf "LocalMods/LuaCsForBarotrauma" 2>/dev/null || true
fi

if [ "${INSTALL_LUACS:-1}" = "1" ] && [ ! -f "LocalMods/LuaCsForBarotrauma/PluginInfo.xml" ] && [ ! -f "LocalMods/2559634234/PluginInfo.xml" ]; then
    if [ -n "$STEAMCMD_EXEC" ]; then
        echo "[LuaCs] Скачиваем актуальный плагин LuaCsForBarotrauma (Workshop 2559634234)..."
        $STEAMCMD_EXEC +force_install_dir "$PWD" +login "${STEAM_USER:-anonymous}" "${STEAM_PASS:-}" "${STEAM_AUTH:-}" +workshop_download_item 602960 2559634234 +quit || true
        for WDIR in "$PWD/steamapps/workshop/content/602960/2559634234" "$PWD/steamcmd/steamapps/workshop/content/602960/2559634234" "$HOME/.steam/steam/steamapps/workshop/content/602960/2559634234"; do
            if [ -d "$WDIR" ] && [ -f "$WDIR/PluginInfo.xml" ]; then
                mkdir -p "LocalMods/2559634234"
                cp -rf "$WDIR/"* "LocalMods/2559634234/" 2>/dev/null || true
                echo "[LuaCs] Плагин LuaCsForBarotrauma установлен в LocalMods/2559634234"
                break
            fi
        done
    fi
fi

# Дедупликация LuaCs: если присутствуют и LocalMods/2559634234 и LocalMods/LuaCsForBarotrauma — оставляем одну копию
LUACS_KEEP=""
if [ -f "LocalMods/2559634234/PluginInfo.xml" ] && [ -f "LocalMods/LuaCsForBarotrauma/PluginInfo.xml" ]; then
    if [ -f "config_player.xml" ] && grep -q "LocalMods/LuaCsForBarotrauma/filelist.xml" "config_player.xml" && ! grep -q "LocalMods/2559634234/filelist.xml" "config_player.xml"; then
        LUACS_KEEP="LocalMods/LuaCsForBarotrauma"
        echo "[LuaCs] Удаляем дубликат LocalMods/2559634234 (оставляем LocalMods/LuaCsForBarotrauma)"
        rm -rf "LocalMods/2559634234" 2>/dev/null || true
    else
        LUACS_KEEP="LocalMods/2559634234"
        echo "[LuaCs] Удаляем дубликат LocalMods/LuaCsForBarotrauma (оставляем LocalMods/2559634234)"
        rm -rf "LocalMods/LuaCsForBarotrauma" 2>/dev/null || true
        if [ -f "config_player.xml" ]; then
            sed -i '\|LocalMods/LuaCsForBarotrauma/filelist.xml|d' "config_player.xml"
        fi
    fi
elif [ -f "LocalMods/2559634234/PluginInfo.xml" ]; then
    LUACS_KEEP="LocalMods/2559634234"
elif [ -f "LocalMods/LuaCsForBarotrauma/PluginInfo.xml" ]; then
    LUACS_KEEP="LocalMods/LuaCsForBarotrauma"
fi

# Включаем DisableLuaSandbox="true" И CsRunPolicy="Enabled" для работы C# Harmony-патчей на headless-сервере
if [ "${ENABLE_NETFIX:-1}" = "1" ]; then
    for LUACS_CFG in LocalMods/*/Config/SettingsShared.xml "Steam/steamapps/workshop/content/602960/2559634234/Config/SettingsShared.xml"; do
        if [ -f "$LUACS_CFG" ]; then
            if grep -q 'Name="DisableLuaSandbox"' "$LUACS_CFG"; then
                sed -i -E 's/(<Setting[^>]*Name="DisableLuaSandbox"[^>]*Value=")false(")/\1true\2/g' "$LUACS_CFG"
            fi
            if grep -q 'Name="CsRunPolicy"' "$LUACS_CFG"; then
                sed -i -E 's/(<Setting[^>]*Name="CsRunPolicy"[^>]*Value=")(Prompt|Disabled)(")/\1Enabled\3/g' "$LUACS_CFG"
            fi
        fi
    done
    for LUACS_DATA in $(find . -maxdepth 4 -name "SettingsData.xml" 2>/dev/null); do
        if grep -q 'DisableLuaSandbox' "$LUACS_DATA"; then
            sed -i -E 's/(<DisableLuaSandbox[^>]*>)false(<)/\1true\2/gi; s/(Name="DisableLuaSandbox"[^>]*Value=")false(")/\1true\2/g' "$LUACS_DATA"
        fi
        if grep -q 'CsRunPolicy' "$LUACS_DATA"; then
            sed -i -E 's/(<CsRunPolicy[^>]*>)(Prompt|Disabled)(<)/\1Enabled\3/gi; s/(Name="CsRunPolicy"[^>]*Value=")(Prompt|Disabled)(")/\1Enabled\3/g' "$LUACS_DATA"
        fi
    done
fi

# 4. Подгрузка отдельных модов из WORKSHOP_MODS (если заданы через запятую)
if [ -n "${WORKSHOP_MODS}" ]; then
    if [ -n "$STEAMCMD_EXEC" ]; then
        IFS=', ' read -r -a MANUAL_MODS <<< "${WORKSHOP_MODS}"
        STEAMCMD_ARGS="+force_install_dir $PWD +login ${STEAM_USER:-anonymous} ${STEAM_PASS:-} ${STEAM_AUTH:-}"
        NEED_DOWNLOAD=0
        for M_ID in "${MANUAL_MODS[@]}"; do
            if [ -n "$M_ID" ]; then
                if [ "${AUTO_UPDATE_MODS:-1}" = "0" ] && [ -d "LocalMods/$M_ID" ]; then
                    continue
                fi
                STEAMCMD_ARGS="$STEAMCMD_ARGS +workshop_download_item 602960 $M_ID"
                NEED_DOWNLOAD=1
            fi
        done
        if [ "$NEED_DOWNLOAD" = "1" ]; then
            $STEAMCMD_EXEC $STEAMCMD_ARGS +quit || true
            for WDIR in "$PWD/steamapps/workshop/content/602960" "$PWD/steamcmd/steamapps/workshop/content/602960" "$HOME/.steam/steam/steamapps/workshop/content/602960"; do
                if [ -d "$WDIR" ]; then
                    for M_ID in "${MANUAL_MODS[@]}"; do
                        if [ -n "$M_ID" ] && [ -d "$WDIR/$M_ID" ]; then
                            mkdir -p "LocalMods/$M_ID"
                            cp -rf "$WDIR/$M_ID/"* "LocalMods/$M_ID/" 2>/dev/null || true
                        fi
                    done
                fi
            done
        fi
    fi
fi

# 5. Бережная синхронизация настроек:
#    Если serversettings.xml уже существует, мы НЕ затираем его дефолтами панели,
#    а меняем только те параметры, которые пользователь явно задал или изменил в панели Pterodactyl.
NEW_SETTINGS_FILE=0
if [ ! -f "$SETTINGS_FILE" ]; then
    NEW_SETTINGS_FILE=1
    cat << 'EOF' > "$SETTINGS_FILE"
<?xml version="1.0" encoding="utf-8"?>
<serversettings
  ServerName="Barotrauma Server"
  IsPublic="True"
  MaxPlayers="16"
  TickRate="60"
  MissionTypes="All"
  autorestart="True" />
EOF
fi

if [ -f "$SNAPSHOT_FILE" ]; then
    # shellcheck disable=SC1090
    source "$SNAPSHOT_FILE" 2>/dev/null || true
    HAS_SNAPSHOT=1
else
    HAS_SNAPSHOT=0
fi

# Проверяет, нужно ли применять переменную из панели:
# Возвращает 0 (применять), если:
# - переменная не пустая, И
# - либо файл serversettings.xml только что создан с нуля,
# - либо есть прошлый снимок и значение переменной в панели изменилось с прошлого запуска,
# - либо снимка ещё нет, но значение отличается от старых дефолтов Egg.
should_apply_var() {
    local var_name="$1"
    local default_egg_val="$2"
    local cur_val="${!var_name}"
    local prev_var="PREV_${var_name}"
    local prev_val="${!prev_var}"

    [ -z "$cur_val" ] && return 1
    [ "$NEW_SETTINGS_FILE" = "1" ] && return 0

    if [ "$HAS_SNAPSHOT" = "1" ]; then
        [ "$cur_val" != "$prev_val" ] && return 0 || return 1
    else
        [ "$cur_val" != "$default_egg_val" ] && return 0 || return 1
    fi
}

set_xml_setting() {
    local key="$1"
    local val="$2"
    local file="$SETTINGS_FILE"

    if command -v python3 >/dev/null 2>&1; then
        python3 -c "
import sys, re, html
key, val, file = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(file, 'r', encoding='utf-8') as f:
        c = f.read()
    safe = html.escape(val, quote=True).replace('\r', '').replace('\n', '&#xA;')
    pattern = r'(^|[\s<])(' + re.escape(key) + r'=\"[^\"]*\")'
    if re.search(pattern, c, re.IGNORECASE):
        c = re.sub(pattern, lambda m: m.group(1) + f'{key}=\"{safe}\"', c, flags=re.IGNORECASE)
    else:
        c = re.sub(r'<serversettings\b', f'<serversettings\n  {key}=\"{safe}\"', c, count=1, flags=re.IGNORECASE)
    with open(file, 'w', encoding='utf-8') as f:
        f.write(c)
except Exception:
    pass
" "$key" "$val" "$file"
    else
        local safe_val
        safe_val=$(printf '%s' "$val" | sed 's/[&#\\]/\\&/g; s/"/\&quot;/g')
        if grep -iqE "(^|[[:space:]])${key}=\"[^\"]*\"" "$file"; then
            sed -i -E "s#(^|[[:space:]])${key}=\"[^\"]*\"#\1${key}=\"${safe_val}\"#Ig" "$file"
        else
            sed -i "s#<serversettings#<serversettings\n  ${key}=\"${safe_val}\"#" "$file"
        fi
    fi
}

echo "return {" > "${PANEL_LUA_PATH}"

if should_apply_var "SERVER_NAME" "Hosting-Project Encelada"; then
    set_xml_setting "ServerName" "${SERVER_NAME}"
    set_xml_setting "name" "${SERVER_NAME}"
    printf '  ServerName = %q,\n' "${SERVER_NAME}" >> "${PANEL_LUA_PATH}"
fi
if should_apply_var "SERVER_PASSWORD" ""; then
    set_xml_setting "password" "${SERVER_PASSWORD}"
elif [ "$HAS_SNAPSHOT" = "1" ] && [ -z "${SERVER_PASSWORD}" ] && [ -n "${PREV_SERVER_PASSWORD}" ]; then
    set_xml_setting "password" ""
fi
if should_apply_var "SERVER_MESSAGE" "Добро пожаловать на наш сервер Barotrauma!"; then
    set_xml_setting "ServerMessageText" "${SERVER_MESSAGE}"
fi
if should_apply_var "MAX_PLAYERS" "16"; then
    set_xml_setting "MaxPlayers" "${MAX_PLAYERS}"
    printf '  MaxPlayers = %s,\n' "${MAX_PLAYERS}" >> "${PANEL_LUA_PATH}"
fi
if should_apply_var "TICKRATE" "60"; then
    TR_VAL="${TICKRATE}"
    [ "$TR_VAL" -gt 60 ] 2>/dev/null && TR_VAL=60
    [ "$TR_VAL" -lt 1 ] 2>/dev/null && TR_VAL=20
    set_xml_setting "TickRate" "${TR_VAL}"
    printf '  TickRate = %s,\n' "${TR_VAL}" >> "${PANEL_LUA_PATH}"
fi
if should_apply_var "PLAYSTYLE" "Casual"; then
    set_xml_setting "PlayStyle" "${PLAYSTYLE}"
fi
if should_apply_var "LANGUAGE" "Russian"; then
    set_xml_setting "Language" "${LANGUAGE}"
    printf '  Language = %q,\n' "${LANGUAGE}" >> "${PANEL_LUA_PATH}"
    if [ -f "config_player.xml" ]; then
        sed -i -E "s#language=\"[^\"]*\"#language=\"${LANGUAGE}\"#Ig" "config_player.xml"
    fi
fi
if should_apply_var "RESPAWN_INTERVAL" "300"; then
    set_xml_setting "RespawnInterval" "${RESPAWN_INTERVAL}"
    printf '  RespawnInterval = %s,\n' "${RESPAWN_INTERVAL}" >> "${PANEL_LUA_PATH}"
fi
if should_apply_var "TRAITOR_PROBABILITY" "0"; then
    TP_FLOAT=$(awk "BEGIN { v = ${TRAITOR_PROBABILITY} + 0; v = v / 100.0; if (v < 0) v = 0; if (v > 1) v = 1; printf \"%.2f\", v }")
    set_xml_setting "TraitorProbability" "${TP_FLOAT}"
    printf '  TraitorProbability = %s,\n' "${TP_FLOAT}" >> "${PANEL_LUA_PATH}"
fi
if should_apply_var "BOT_COUNT" "0"; then
    set_xml_setting "BotCount" "${BOT_COUNT}"
    printf '  BotCount = %s,\n' "${BOT_COUNT}" >> "${PANEL_LUA_PATH}"
fi
if should_apply_var "SUB_VOTING" "Vote"; then
    set_xml_setting "SubSelectionMode" "${SUB_VOTING}"
fi
if should_apply_var "MODE_VOTING" "Vote"; then
    set_xml_setting "ModeSelectionMode" "${MODE_VOTING}"
fi

if should_apply_var "PUBLIC_SERVER" "1"; then
    if [ "${PUBLIC_SERVER}" = "1" ] || [ "${PUBLIC_SERVER}" = "true" ] || [ "${PUBLIC_SERVER}" = "True" ]; then
        set_xml_setting "IsPublic" "True"
        set_xml_setting "public" "True"
        echo "  IsPublic = true," >> "${PANEL_LUA_PATH}"
    else
        set_xml_setting "IsPublic" "False"
        set_xml_setting "public" "False"
        echo "  IsPublic = false," >> "${PANEL_LUA_PATH}"
    fi
fi

if should_apply_var "ALLOW_FRIENDLY_FIRE" "1"; then
    if [ "${ALLOW_FRIENDLY_FIRE}" = "1" ]; then
        set_xml_setting "AllowFriendlyFire" "True"
        echo "  AllowFriendlyFire = true," >> "${PANEL_LUA_PATH}"
    else
        set_xml_setting "AllowFriendlyFire" "False"
        echo "  AllowFriendlyFire = false," >> "${PANEL_LUA_PATH}"
    fi
fi

if should_apply_var "ALLOW_REWIRING" "1"; then
    if [ "${ALLOW_REWIRING}" = "1" ]; then
        set_xml_setting "AllowRewiring" "True"
        echo "  AllowRewiring = true," >> "${PANEL_LUA_PATH}"
    else
        set_xml_setting "AllowRewiring" "False"
        echo "  AllowRewiring = false," >> "${PANEL_LUA_PATH}"
    fi
fi

if should_apply_var "ALLOW_SPECTATING" "1"; then
    if [ "${ALLOW_SPECTATING}" = "1" ]; then
        set_xml_setting "AllowSpectating" "True"
        echo "  AllowSpectating = true," >> "${PANEL_LUA_PATH}"
    else
        set_xml_setting "AllowSpectating" "False"
        echo "  AllowSpectating = false," >> "${PANEL_LUA_PATH}"
    fi
fi

if should_apply_var "ALLOW_RESPAWN" "1"; then
    [ "${ALLOW_RESPAWN}" = "1" ] && set_xml_setting "RespawnMode" "MidRound" || set_xml_setting "RespawnMode" "None"
fi

if should_apply_var "KARMA_ENABLED" "0"; then
    if [ "${KARMA_ENABLED}" = "1" ]; then
        set_xml_setting "KarmaEnabled" "True"
        echo "  KarmaEnabled = true," >> "${PANEL_LUA_PATH}"
    else
        set_xml_setting "KarmaEnabled" "False"
        echo "  KarmaEnabled = false," >> "${PANEL_LUA_PATH}"
    fi
fi

if should_apply_var "AUTO_RESTART" "0"; then
    if [ "${AUTO_RESTART}" = "1" ]; then
        set_xml_setting "AutoRestart" "True"
        set_xml_setting "autorestart" "true"
        echo "  AutoRestart = true," >> "${PANEL_LUA_PATH}"
    else
        set_xml_setting "AutoRestart" "False"
        set_xml_setting "autorestart" "false"
        echo "  AutoRestart = false," >> "${PANEL_LUA_PATH}"
    fi
fi

if should_apply_var "VOICE_CHAT" "1"; then
    if [ "${VOICE_CHAT}" = "1" ] || [ "${VOICE_CHAT}" = "Local" ] || [ "${VOICE_CHAT}" = "True" ]; then
        set_xml_setting "VoiceChatEnabled" "True"
        echo "  VoiceChatEnabled = true," >> "${PANEL_LUA_PATH}"
    else
        set_xml_setting "VoiceChatEnabled" "False"
        echo "  VoiceChatEnabled = false," >> "${PANEL_LUA_PATH}"
    fi
fi

if should_apply_var "GAME_MODE" "Campaign"; then
    GMLOW=$(echo "${GAME_MODE}" | tr '[:upper:]' '[:lower:]')
    if [[ "$GMLOW" == *"camp"* ]]; then
        GM_ID="multiplayercampaign"
    elif [[ "$GMLOW" == *"sand"* ]]; then
        GM_ID="sandbox"
    elif [[ "$GMLOW" == *"pvp"* ]]; then
        GM_ID="pvp"
    else
        GM_ID="mission"
    fi
    set_xml_setting "GameModeIdentifier" "$GM_ID"
    printf '  GameModeIdentifier = %q,\n' "$GM_ID" >> "${PANEL_LUA_PATH}"
fi

echo "}" >> "${PANEL_LUA_PATH}"

# Сохраняем снимок текущих переменных панели для сравнения при следующем рестарте
cat << EOF > "${SNAPSHOT_FILE}"
PREV_SERVER_NAME=$(printf '%q' "${SERVER_NAME}")
PREV_SERVER_PASSWORD=$(printf '%q' "${SERVER_PASSWORD}")
PREV_SERVER_MESSAGE=$(printf '%q' "${SERVER_MESSAGE}")
PREV_MAX_PLAYERS=$(printf '%q' "${MAX_PLAYERS}")
PREV_TICKRATE=$(printf '%q' "${TICKRATE}")
PREV_PLAYSTYLE=$(printf '%q' "${PLAYSTYLE}")
PREV_LANGUAGE=$(printf '%q' "${LANGUAGE}")
PREV_RESPAWN_INTERVAL=$(printf '%q' "${RESPAWN_INTERVAL}")
PREV_TRAITOR_PROBABILITY=$(printf '%q' "${TRAITOR_PROBABILITY}")
PREV_BOT_COUNT=$(printf '%q' "${BOT_COUNT}")
PREV_SUB_VOTING=$(printf '%q' "${SUB_VOTING}")
PREV_MODE_VOTING=$(printf '%q' "${MODE_VOTING}")
PREV_PUBLIC_SERVER=$(printf '%q' "${PUBLIC_SERVER}")
PREV_ALLOW_FRIENDLY_FIRE=$(printf '%q' "${ALLOW_FRIENDLY_FIRE}")
PREV_ALLOW_REWIRING=$(printf '%q' "${ALLOW_REWIRING}")
PREV_ALLOW_SPECTATING=$(printf '%q' "${ALLOW_SPECTATING}")
PREV_ALLOW_RESPAWN=$(printf '%q' "${ALLOW_RESPAWN}")
PREV_KARMA_ENABLED=$(printf '%q' "${KARMA_ENABLED}")
PREV_AUTO_RESTART=$(printf '%q' "${AUTO_RESTART}")
PREV_VOICE_CHAT=$(printf '%q' "${VOICE_CHAT}")
PREV_GAME_MODE=$(printf '%q' "${GAME_MODE}")
EOF

if [ -n "${SERVER_PORT}" ]; then
    set_xml_setting "port" "${SERVER_PORT}"
    set_xml_setting "queryport" "$(( ${SERVER_PORT} + 1 ))"
fi

if ! grep -iq "MissionTypes=" "$SETTINGS_FILE"; then
    set_xml_setting "MissionTypes" "All"
fi

# 6. Выдача прав администратора OWNER_STEAMID в Data/clientpermissions.xml
if [ -n "${OWNER_STEAMID}" ]; then
    mkdir -p Data
    PERM_FILE="Data/clientpermissions.xml"
    if [ ! -f "$PERM_FILE" ]; then
        cat << EOF > "$PERM_FILE"
<?xml version="1.0" encoding="utf-8"?>
<ClientPermissions>
  <Client name="Owner" steamid="${OWNER_STEAMID}" permissions="All" />
</ClientPermissions>
EOF
    elif ! grep -q "${OWNER_STEAMID}" "$PERM_FILE"; then
        sed -i "s#</ClientPermissions>#  <Client name=\"Owner\" steamid=\"${OWNER_STEAMID}\" permissions=\"All\" />\n</ClientPermissions>#" "$PERM_FILE"
    fi
fi

# 7. Повышение минимальных порогов устойчивости в serversettings.xml (защита от киков при фризах старта раунда)
apply_resilience_floor() {
    local key="$1"
    local floor="$2"
    local file="$SETTINGS_FILE"
    [ ! -f "$file" ] && return 0

    if command -v python3 >/dev/null 2>&1; then
        python3 - "$key" "$floor" "$file" << 'EOF_PY'
import sys, re
key, floor, file = sys.argv[1], float(sys.argv[2]), sys.argv[3]
try:
    with open(file, 'r', encoding='utf-8') as f:
        c = f.read()
    pat = r'((?:^|[\s<])' + re.escape(key) + r'=")([^"]*)(")'
    m = re.search(pat, c, re.IGNORECASE)
    fstr = str(int(floor)) if floor.is_integer() else str(floor)
    if m:
        try:
            cur = float(m.group(2))
        except Exception:
            cur = 0.0
        if key.lower() == 'maxpacketamount':
            should_update = (cur > 0 and cur < floor)
        else:
            should_update = (cur < floor)
        if should_update:
            c = c[:m.start(2)] + fstr + c[m.end(2):]
            with open(file, 'w', encoding='utf-8') as f:
                f.write(c)
    else:
        c = re.sub(r'<serversettings\b', f'<serversettings\n  {key}="{fstr}"', c, count=1, flags=re.IGNORECASE)
        with open(file, 'w', encoding='utf-8') as f:
            f.write(c)
except Exception:
    pass
EOF_PY
    fi
}

if [ "${ENABLE_NETFIX:-1}" = "1" ] && [ -f "$SETTINGS_FILE" ]; then
    apply_resilience_floor "TimeoutThresholdInGame" "60"
    apply_resilience_floor "TimeoutThresholdNotInGame" "180"
    apply_resilience_floor "RoundStartSyncDuration" "240"
    apply_resilience_floor "EventRemovalTime" "120"
    apply_resilience_floor "OldReceivedEventKickTime" "120"
    apply_resilience_floor "OldEventKickTime" "180"
    apply_resilience_floor "MinimumMidRoundSyncTimeout" "180"
    apply_resilience_floor "MaxPacketAmount" "12000"
fi

# 8. Прописываем LuaCsForBarotrauma и LocalMods/HostingNetFix/filelist.xml в config_player.xml
CFG_LANG="${LANGUAGE:-Russian}"
if [ ! -f "config_player.xml" ]; then
    cat << EOF > "config_player.xml"
<?xml version="1.0" encoding="utf-8"?>
<config language="${CFG_LANG}">
  <contentpackages>
    <!--Vanilla-->
    <corepackage path="Content/ContentPackages/Vanilla.xml" />
    <regularpackages>
    </regularpackages>
  </contentpackages>
</config>
EOF
fi

if grep -q "<regularpackages[[:space:]]*/>" "config_player.xml"; then
    sed -i 's#<regularpackages[[:space:]]*/>#<regularpackages>\n    </regularpackages>#' "config_player.xml"
fi

if [ -n "$LUACS_KEEP" ] && [ -f "${LUACS_KEEP}/filelist.xml" ]; then
    if ! grep -q "${LUACS_KEEP}/filelist.xml" "config_player.xml"; then
        sed -i "s#<regularpackages>#<regularpackages>\n      <package path=\"${LUACS_KEEP}/filelist.xml\" />#" "config_player.xml"
    fi
fi

if [ "${ENABLE_NETFIX:-1}" = "1" ]; then
    if ! grep -q "LocalMods/HostingNetFix/filelist.xml" "config_player.xml"; then
        sed -i 's#</regularpackages>#  <!--HostingNetFix-->\n      <package path="LocalMods/HostingNetFix/filelist.xml" />\n    </regularpackages>#' "config_player.xml"
    fi
else
    rm -rf "${MOD_DIR}" 2>/dev/null || true
    sed -i '/HostingNetFix/d' "config_player.xml"
fi

if [ "${ADD_PACKAGES:-1}" = "1" ]; then
    for FILE in $(find LocalMods -maxdepth 2 -name "filelist.xml" 2>/dev/null); do
        if [ "$FILE" != "LocalMods/LuaCsForBarotrauma/filelist.xml" ] && [ "$FILE" != "LocalMods/2559634234/filelist.xml" ] && ! grep -q "$FILE" "config_player.xml"; then
            sed -i "s#</regularpackages>#  <package path=\"$FILE\" />\n    </regularpackages>#" "config_player.xml"
        fi
    done
fi

echo "[HostingNetFix] Конфиг обновлён (v2.0.0)"
