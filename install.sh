#!/usr/bin/env bash
# install.sh — Автоматическая установка серверного фикса HostingNetFix v2.0.2 и синхронизация настроек панели Pterodactyl для Barotrauma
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

mkdir -p "${CS_DIR}" "${LUA_DIR}" "${MOD_DIR}/Logs" "ServerLogs"

if [ "${ENABLE_NETFIX:-1}" = "1" ]; then
# 1. Пустой по контенту filelist.xml (HasMultiplayerSyncedContent = false — игрокам НЕ нужно скачивать мод)
cat << 'EOF_FILELIST' > "${FILELIST_PATH}"
<?xml version="1.0" encoding="utf-8"?>
<contentpackage name="HostingNetFix" modversion="2.0.2" corepackage="false" gameversion="1.15.40.0" />
EOF_FILELIST

# 1b. ModConfig.xml для LuaCsForBarotrauma (серверный C# Harmony-плагин + Lua-компаньон)
cat << 'EOF_MODCONFIG' > "${MODCONFIG_PATH}"
<?xml version="1.0" encoding="utf-8"?>
<ModConfig>
  <Assembly Folder="%ModDir%/CSharp/Server" Target="Server" IsScript="true" UseInternalAccessName="false" FriendlyName="HostingNetFixServer_v202" />
  <Lua File="%ModDir%/Lua/Autorun/hosting_netfix.lua" Target="Server" IsAutorun="true" LoadPriority="100" />
</ModConfig>
EOF_MODCONFIG

# 2a. Скачиваем C# Harmony-плагин (с резервной локальной записью)
if ! curl -fsSL "https://raw.githubusercontent.com/VORON2272/barotrauma-netfix/main/LocalMods/HostingNetFix/CSharp/Server/HostingNetFixPlugin.cs?v=2.0.2" -o "${CS_SCRIPT_PATH}.tmp" 2>/dev/null || [ ! -s "${CS_SCRIPT_PATH}.tmp" ]; then
rm -f "${CS_SCRIPT_PATH}.tmp" 2>/dev/null || true
cat << 'EOF_CS_FALLBACK' > "${CS_SCRIPT_PATH}"
using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using Barotrauma;
using Barotrauma.Networking;
using HarmonyLib;
using Microsoft.Xna.Framework;

namespace HostingNetFix
{
    public sealed class HostingNetFixPlugin : IAssemblyPlugin
    {
        private const string PluginVersion = "2.0.2";
        private const string HarmonyId = "hosting.netfix.v202";
        public const int SafeLidgrenMtu = 1280;
        private const int TargetSocketBufferBytes = 2097152;
        private const int FallbackSocketBufferBytes = 524288;
        private const float TargetPingInterval = 1.5f;
        private const float TargetConnectionTimeout = 45.0f;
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

        private const double FinalizeRetryIntervalSec = 2.5;
        private const int FinalizeMaxRetries = 3;
        private const double RoundStartGraceSec = 240.0;
        private const double DoSGraceSec = 45.0;
        private const int MaxEventsBeforePrune = 12000;
        private const int CatchUpBehindThreshold = 200;
        private const double CatchUpMinRoundElapsedSec = 8.0;
        private const int ExtraCatchUpPackets = 2;
        private const int RescueResendThreshold = 5;
        private const double RescueCooldownSec = 2.0;
        private const double HighRttPacingThresholdSec = 0.09;

        private const string PrimaryLogPath = "ServerLogs/hosting_netfix.log";
        private const string PrevLogPath = "ServerLogs/hosting_netfix.prev.log";
        private const string DailyLogDir = "LocalMods/HostingNetFix/Logs";
        private const long MaxLogBytes = 5L * 1024L * 1024L;
        private const int RingBufferCapacity = 250;
        private const double QueueDumpThrottleSec = 2.0;

        private static HostingNetFixPlugin _instance;
        private Harmony _harmony;
        private DebugConsole.Command _netfixCommand;

        private static readonly object StateLock = new object();
        private static readonly object LogLock = new object();
        private static readonly Queue<string> LogRingBuffer = new Queue<string>(RingBufferCapacity);
        private static readonly Dictionary<NetworkConnection, FinalizePending> AwaitingFinalizeByConn = new Dictionary<NetworkConnection, FinalizePending>();
        private static readonly Dictionary<Client, ClientSyncState> SyncStates = new Dictionary<Client, ClientSyncState>();
        private static readonly Dictionary<Client, ClientTrackInfo> TrackedClients = new Dictionary<Client, ClientTrackInfo>();
        private static readonly Dictionary<string, double> LastQueueDumpByClient = new Dictionary<string, double>();
        private static readonly HashSet<string> ActivePatches = new HashSet<string>();

        private static bool _wasGameStarted;
        private static bool _verboseLogging;
        private static bool _packageAuditLogged;
        private static int _packageAuditHash;
        private static double _lastLagSpikeResetTime;
        private static double _roundStartedTotalTime;
        private static bool _hasRequestFinalizeByte;
        private static byte _requestFinalizeByte;
        private static bool _hasSendRoundStartFinalize;
        private static MethodInfo _sendRoundStartFinalizeMethod;

        [ThreadStatic]
        private static bool _inClientWriteIngame;
        [ThreadStatic]
        private static int _savedMaxEventPackets;
        [ThreadStatic]
        private static bool _modifiedMaxEventPackets;
        [ThreadStatic]
        private static int _ingameEventPacketsThisCall;
        [ThreadStatic]
        private static bool _upgradeNextSendToReliable;
        [ThreadStatic]
        private static Client _currentWriteIngameClient;

        // Cached reflection members
        private static Type _lidgrenServerPeerType;
        private static FieldInfo _serverPeerField;
        private static FieldInfo _roundStartTimeField;
        private static FieldInfo _entityEventManagerField;
        private static FieldInfo _fileSenderField;
        private static FieldInfo _fileSenderChunkLenField;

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
        private static PropertyInfo _gameServerUpdateIntervalProp;
        private static FieldInfo _gameServerUpdateIntervalField;

        private static int _lastConfiguredSocketRecv;
        private static int _lastConfiguredSocketSend;
        private static bool _lidgrenTunedOnce;

        private sealed class FinalizePending
        {
            public double FirstRequestedTime;
            public double LastSentTime;
            public int RetryCount;
            public bool WasQueuedBeforeStart;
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

        private sealed class ClientTrackInfo
        {
            public string Name;
            public string SessionId;
            public string AccountId;
            public string Endpoint;
            public bool WasInGame;
            public double JoinedTotalTime;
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

            TryPatch("LidgrenServerPeer.Send", () =>
            {
                if (_lidgrenServerPeerType == null) return false;
                MethodInfo m = AccessTools.Method(_lidgrenServerPeerType, "Send", new[] { typeof(IWriteMessage), typeof(NetworkConnection), typeof(DeliveryMethod), typeof(bool) });
                if (m == null) return false;
                _harmony.Patch(m, prefix: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Prefix_LidgrenSend)));
                return true;
            });

            TryPatch("GameServer.ClientWriteIngame", () =>
            {
                MethodInfo m = AccessTools.Method(typeof(GameServer), "ClientWriteIngame", new[] { typeof(Client) });
                if (m == null) return false;
                _harmony.Patch(m,
                    prefix: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Prefix_ClientWriteIngame)),
                    finalizer: new HarmonyMethod(typeof(HostingNetFixPlugin), nameof(Finalizer_ClientWriteIngame)));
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

            // Read-only forensic observer patches (never alter arguments or return values)
            TryPatch("GameServer.HandleClientError", () => PatchObserverMethods(typeof(GameServer), "HandleClientError", nameof(Prefix_ObserveClientLifecycle)));
            TryPatch("GameServer.DisconnectClient", () => PatchObserverMethods(typeof(GameServer), "DisconnectClient", nameof(Prefix_ObserveClientLifecycle)));
            TryPatch("GameServer.KickClient", () => PatchObserverMethods(typeof(GameServer), "KickClient", nameof(Prefix_ObserveClientLifecycle)));

            ApplyServerSettingsFloors(GameMain.Server?.ServerSettings);
            TuneLiveServerPeer(GameMain.Server);
            ClampFileSenderChunk(GameMain.Server);
            RegisterConsoleCommand();

            WriteLog("BOOT", $"HostingNetFix v{PluginVersion} initialized | GameVersion={GetGameVersion()} | Patches={ActivePatches.Count}: [{string.Join(", ", ActivePatches)}] | LidgrenMTU={SafeLidgrenMtu} Timeout={TargetConnectionTimeout:0}s Ping={TargetPingInterval:0.0}s SockBuf={_lastConfiguredSocketRecv}/{_lastConfiguredSocketSend} | Logs={PrimaryLogPath}, {GetDailyLogPath()}", console: true, color: Color.Cyan);
            LogSettingsSummary(GameMain.Server?.ServerSettings, console: false);
            LogPackageAudit(console: false);
        }

        public void OnLoadCompleted()
        {
            ApplyServerSettingsFloors(GameMain.Server?.ServerSettings);
            TuneLiveServerPeer(GameMain.Server);
            ClampFileSenderChunk(GameMain.Server);
            WriteLog("BOOT", $"OnLoadCompleted | Tuned={_lidgrenTunedOnce} SockBuf={_lastConfiguredSocketRecv}/{_lastConfiguredSocketSend}", console: false);
            LogPackageAudit(console: false);
        }

        public void Dispose()
        {
            WriteLog("BOOT", $"HostingNetFix v{PluginVersion} disposing", console: false);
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
                WriteLog("WARN", "Unpatch warning: " + ex.Message, console: true, color: Color.Yellow);
            }
            _harmony = null;
            lock (StateLock)
            {
                AwaitingFinalizeByConn.Clear();
                SyncStates.Clear();
                TrackedClients.Clear();
                LastQueueDumpByClient.Clear();
            }
            ActivePatches.Clear();
            _instance = null;
        }

        private bool PatchObserverMethods(Type type, string methodName, string prefixName)
        {
            int count = 0;
            MethodInfo prefix = AccessTools.Method(typeof(HostingNetFixPlugin), prefixName);
            if (prefix == null) return false;
            foreach (MethodInfo m in type.GetMethods(BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance))
            {
                if (m.Name == methodName && !m.IsAbstract && !m.IsGenericMethodDefinition)
                {
                    _harmony.Patch(m, prefix: new HarmonyMethod(prefix));
                    count++;
                }
            }
            return count > 0;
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
                    WriteLog("WARN", $"Patch skipped (target missing): {name}", console: true, color: Color.Yellow);
                }
            }
            catch (Exception ex)
            {
                WriteLog("WARN", $"Patch failed ({name}): {ex.Message}", console: true, color: Color.Yellow);
            }
        }

        private static void CacheReflection()
        {
            _lidgrenServerPeerType = AccessTools.TypeByName("Barotrauma.Networking.LidgrenServerPeer");
            _serverPeerField = AccessTools.Field(typeof(GameServer), "serverPeer");
            _roundStartTimeField = AccessTools.Field(typeof(GameServer), "roundStartTime");
            _entityEventManagerField = AccessTools.Field(typeof(GameServer), "entityEventManager");
            _fileSenderField = AccessTools.Field(typeof(GameServer), "FileSender");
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

        // ==================== LOGGING SUBSYSTEM ====================

        private static string GetDailyLogPath()
        {
            return Path.Combine(DailyLogDir, $"netfix_{DateTime.UtcNow:yyyy-MM-dd}.log");
        }

        private static void WriteLog(string level, string message, bool console = false, Color? color = null)
        {
            string line = $"[{DateTime.UtcNow:yyyy-MM-dd HH:mm:ss.fff} UTC] [{level}] {message}";

            lock (LogLock)
            {
                try
                {
                    if (LogRingBuffer.Count >= RingBufferCapacity)
                    {
                        LogRingBuffer.Dequeue();
                    }
                    LogRingBuffer.Enqueue(line);
                }
                catch { }

                try
                {
                    string primaryDir = Path.GetDirectoryName(PrimaryLogPath);
                    if (!string.IsNullOrEmpty(primaryDir) && !Directory.Exists(primaryDir))
                    {
                        Directory.CreateDirectory(primaryDir);
                    }
                    if (File.Exists(PrimaryLogPath))
                    {
                        FileInfo fi = new FileInfo(PrimaryLogPath);
                        if (fi.Length >= MaxLogBytes)
                        {
                            try
                            {
                                if (File.Exists(PrevLogPath)) File.Delete(PrevLogPath);
                                File.Move(PrimaryLogPath, PrevLogPath);
                            }
                            catch { }
                        }
                    }
                    File.AppendAllText(PrimaryLogPath, line + "\n", new UTF8Encoding(false));
                }
                catch { }

                try
                {
                    if (!Directory.Exists(DailyLogDir))
                    {
                        Directory.CreateDirectory(DailyLogDir);
                    }
                    File.AppendAllText(GetDailyLogPath(), line + "\n", new UTF8Encoding(false));
                }
                catch { }
            }

            if (console)
            {
                string consoleLine = $"[HostingNetFix] [{level}] {message}";
                try { DebugConsole.NewMessage(consoleLine, color ?? Color.Cyan); }
                catch { try { Console.WriteLine(consoleLine); } catch { } }
            }
        }

        private static string GetGameVersion()
        {
            try
            {
                PropertyInfo p = AccessTools.Property(typeof(GameMain), "Version");
                if (p != null) return p.GetValue(null)?.ToString() ?? "?";
                FieldInfo f = AccessTools.Field(typeof(GameMain), "Version");
                if (f != null) return f.GetValue(null)?.ToString() ?? "?";
            }
            catch { }
            return "?";
        }

        private static string GetMemberStr(object obj, params string[] names)
        {
            if (obj == null) return "";
            Type t = obj.GetType();
            foreach (string name in names)
            {
                try
                {
                    PropertyInfo p = AccessTools.Property(t, name);
                    if (p != null)
                    {
                        object v = p.GetValue(obj);
                        if (v != null) return v.ToString();
                    }
                    FieldInfo f = AccessTools.Field(t, name);
                    if (f != null)
                    {
                        object v = f.GetValue(obj);
                        if (v != null) return v.ToString();
                    }
                }
                catch { }
            }
            return "";
        }

        private static object GetMemberObj(object obj, params string[] names)
        {
            if (obj == null) return null;
            Type t = obj.GetType();
            foreach (string name in names)
            {
                try
                {
                    PropertyInfo p = AccessTools.Property(t, name);
                    if (p != null) return p.GetValue(obj);
                    FieldInfo f = AccessTools.Field(t, name);
                    if (f != null) return f.GetValue(obj);
                }
                catch { }
            }
            return null;
        }

        private static string GetClientEndpoint(Client c)
        {
            if (c?.Connection == null) return "?";
            object ep = GetMemberObj(c.Connection, "Endpoint", "EndPoint");
            string rep = GetMemberStr(ep, "StringRepresentation", "Address");
            if (!string.IsNullOrEmpty(rep)) return rep;
            if (ep != null) return ep.ToString();
            object nc = GetInnerNetConnection(c);
            object rep2 = GetMemberObj(nc, "RemoteEndPoint");
            return rep2?.ToString() ?? "?";
        }

        private static string GetConnEndpoint(NetworkConnection conn)
        {
            if (conn == null) return "?";
            object ep = GetMemberObj(conn, "Endpoint", "EndPoint");
            string rep = GetMemberStr(ep, "StringRepresentation", "Address");
            if (!string.IsNullOrEmpty(rep)) return rep;
            return ep?.ToString() ?? "?";
        }

        private static string GetClientAccountId(Client c)
        {
            if (c == null) return "?";
            object acc = GetMemberObj(c, "AccountId", "AccountInfo");
            if (acc == null) return "?";
            string s = GetMemberStr(acc, "StringRepresentation");
            if (!string.IsNullOrEmpty(s)) return s;
            object innerId = GetMemberObj(acc, "AccountId");
            if (innerId != null)
            {
                string s2 = GetMemberStr(innerId, "StringRepresentation");
                if (!string.IsNullOrEmpty(s2)) return s2;
                return innerId.ToString();
            }
            return acc.ToString();
        }

        private static void LogSettingsSummary(ServerSettings ss, bool console)
        {
            if (ss == null) return;
            string msg = $"Settings: TimeoutInGame={GetPropStr(ss, "TimeoutThresholdInGame")}, TimeoutNotInGame={GetPropStr(ss, "TimeoutThresholdNotInGame")}, RoundStartSync={GetPropStr(ss, "RoundStartSyncDuration")}, EventRemoval={GetPropStr(ss, "EventRemovalTime")}, OldRecvKick={GetPropStr(ss, "OldReceivedEventKickTime")}, OldEventKick={GetPropStr(ss, "OldEventKickTime")}, MinMidRound={GetPropStr(ss, "MinimumMidRoundSyncTimeout")}, MaxPkt={GetPropStr(ss, "MaxPacketAmount")}, TickRate={GetPropStr(ss, "TickRate")}, DoS={GetPropStr(ss, "EnableDoSProtection")}";
            WriteLog("SETTINGS", msg, console: console);
        }

        private static object GetStaticMemberObj(Type type, params string[] names)
        {
            if (type == null) return null;
            foreach (string name in names)
            {
                try
                {
                    PropertyInfo p = AccessTools.Property(type, name);
                    if (p != null && (p.GetGetMethod(true)?.IsStatic == true)) return p.GetValue(null);
                    FieldInfo f = AccessTools.Field(type, name);
                    if (f != null && f.IsStatic) return f.GetValue(null);
                }
                catch { }
            }
            return null;
        }

        private static string FormatEnumerableItems(object obj)
        {
            if (!(obj is IEnumerable en) || obj is string) return "";
            var items = new List<string>();
            foreach (object x in en)
            {
                if (x == null) continue;
                string s = x.ToString();
                if (!string.IsNullOrWhiteSpace(s)) items.Add(s);
                if (items.Count >= 8) break;
            }
            return items.Count > 0 ? string.Join("; ", items) : "";
        }

        private static List<string> CollectPackageLines()
        {
            var lines = new List<string>();
            try
            {
                Type epType = typeof(ContentPackageManager).GetNestedType("EnabledPackages", BindingFlags.Public | BindingFlags.NonPublic)
                              ?? AccessTools.TypeByName("Barotrauma.ContentPackageManager+EnabledPackages");
                if (epType == null)
                {
                    lines.Add("  (EnabledPackages nested type not found)");
                    return lines;
                }

                object mergedHashObj = GetStaticMemberObj(epType, "MergedHash");
                string mergedHash = GetMemberStr(mergedHashObj, "StringRepresentation", "ShortRepresentation");
                if (string.IsNullOrEmpty(mergedHash) && mergedHashObj != null) mergedHash = mergedHashObj.ToString();
                if (!string.IsNullOrEmpty(mergedHash))
                {
                    lines.Add($"  MergedHash={mergedHash}");
                }

                IEnumerable all = GetStaticMemberObj(epType, "All", "AllPackages") as IEnumerable;
                if (all == null)
                {
                    var fallbackList = new List<object>();
                    object core = GetStaticMemberObj(epType, "Core", "CorePackage");
                    if (core != null) fallbackList.Add(core);
                    if (GetStaticMemberObj(epType, "Regular", "RegularPackages") is IEnumerable regs)
                    {
                        foreach (object r in regs) if (r != null) fallbackList.Add(r);
                    }
                    if (fallbackList.Count > 0) all = fallbackList;
                }

                if (all != null)
                {
                    int idx = 0;
                    foreach (object pkg in all)
                    {
                        if (pkg == null) continue;
                        idx++;
                        string name = GetMemberStr(pkg, "Name");
                        string ver = GetMemberStr(pkg, "ModVersion", "modVersion");
                        object ugcObj = GetMemberObj(pkg, "UgcId");
                        string ugc = GetMemberStr(ugcObj, "StringRepresentation");
                        if (string.IsNullOrEmpty(ugc) && ugcObj != null) ugc = ugcObj.ToString();
                        object hashObj = GetMemberObj(pkg, "Hash", "MD5Hash");
                        string hash = GetMemberStr(hashObj, "StringRepresentation", "ShortRepresentation");
                        if (string.IsNullOrEmpty(hash) && hashObj != null) hash = hashObj.ToString();
                        string synced = GetMemberStr(pkg, "HasMultiplayerSyncedContent");
                        object pathObj = GetMemberObj(pkg, "Path");
                        string path = GetMemberStr(pathObj, "RawValue", "Value");
                        if (string.IsNullOrEmpty(path) && pathObj != null) path = pathObj.ToString();
                        string missingDeps = FormatEnumerableItems(GetMemberObj(pkg, "MissingDependencies"));
                        string fatalErrs = FormatEnumerableItems(GetMemberObj(pkg, "FatalLoadErrors"));
                        string line = $"  [{idx:00}] {name} v{ver} | UgcId={ugc} | Hash={hash} | Synced={synced} | Path={path}";
                        if (!string.IsNullOrEmpty(missingDeps)) line += $" | MissingDeps=[{missingDeps}]";
                        if (!string.IsNullOrEmpty(fatalErrs)) line += $" | FatalErrors=[{fatalErrs}]";
                        lines.Add(line);
                    }
                }

                if (GetStaticMemberObj(epType, "FailedRegular") is IEnumerable failed)
                {
                    foreach (object pkg in failed)
                    {
                        if (pkg == null) continue;
                        string name = GetMemberStr(pkg, "Name");
                        string err = GetMemberStr(pkg, "EnableError");
                        string fatalErrs = FormatEnumerableItems(GetMemberObj(pkg, "FatalLoadErrors"));
                        lines.Add($"  [FAILED] {name} | EnableError={err}" + (string.IsNullOrEmpty(fatalErrs) ? "" : $" | FatalErrors=[{fatalErrs}]"));
                    }
                }
            }
            catch (Exception ex)
            {
                lines.Add($"  (package audit error: {ex.Message})");
            }
            return lines;
        }

        private static void LogPackageAudit(bool console, bool force = false)
        {
            List<string> lines = CollectPackageLines();
            if (lines.Count == 0) return;

            int sig = lines.Count;
            foreach (string l in lines)
            {
                sig = unchecked(sig * 31 + l.GetHashCode());
            }

            if (!force && _packageAuditLogged && _packageAuditHash == sig) return;
            _packageAuditLogged = true;
            _packageAuditHash = sig;

            WriteLog("PACKAGES", $"Loaded content packages ({lines.Count}):", console: console);
            foreach (string l in lines)
            {
                WriteLog("PACKAGES", l, console: console);
            }
        }

        private static string DescribeEvent(object ev)
        {
            if (ev == null) return "<null>";
            try
            {
                ushort eid = GetEventId(ev);
                object ent = GetMemberObj(ev, "Entity");
                string entId = GetMemberStr(ent, "ID");
                string entType = ent?.GetType().Name ?? "null";
                string prefabId = "";
                string pkgName = "";
                if (ent != null)
                {
                    object prefab = GetMemberObj(ent, "Prefab");
                    if (prefab != null)
                    {
                        prefabId = GetMemberStr(prefab, "Identifier");
                        object cp = GetMemberObj(prefab, "ContentPackage");
                        pkgName = GetMemberStr(cp, "Name");
                    }
                }
                object data = GetMemberObj(ev, "Data");
                string dataStr = data?.ToString() ?? "";
                if (dataStr.Length > 100) dataStr = dataStr.Substring(0, 100) + "...";
                string isDup = GetMemberStr(ev, "IsDuplicate");
                return $"evID={eid} entityID={entId} type={entType}" +
                       (string.IsNullOrEmpty(prefabId) ? "" : $" prefab={prefabId}") +
                       (string.IsNullOrEmpty(pkgName) ? "" : $" pkg=\"{pkgName}\"") +
                       (string.IsNullOrEmpty(isDup) ? "" : $" dup={isDup}") +
                       (string.IsNullOrEmpty(dataStr) ? "" : $" data=[{dataStr}]");
            }
            catch (Exception ex)
            {
                return $"<err:{ex.Message}>";
            }
        }

        private static bool IsIdInWindow(ushort id, ushort ack, int behind, int ahead)
        {
            int diff = unchecked((short)(id - ack));
            return diff >= -behind && diff <= ahead;
        }

        private static void DumpEventQueueWindow(GameServer server, ushort ack, string clientLabel)
        {
            if (server == null || _entityEventManagerField == null || _semEventsField == null) return;
            try
            {
                object sem = _entityEventManagerField.GetValue(server);
                if (sem == null) return;
                if (!(_semEventsField.GetValue(sem) is IList events)) return;

                var rows = new List<string>();
                for (int i = 0; i < events.Count; i++)
                {
                    object ev = events[i];
                    if (ev == null) continue;
                    ushort eid = GetEventId(ev);
                    if (IsIdInWindow(eid, ack, 3, 12))
                    {
                        rows.Add($"    {DescribeEvent(ev)}");
                        if (rows.Count >= 24) break;
                    }
                }

                WriteLog("EVENT_DUMP", $"Queue window for '{clientLabel}' around ack={ack} (totalQueued={events.Count}, matched={rows.Count}):", console: false);
                foreach (string r in rows)
                {
                    WriteLog("EVENT_DUMP", r, console: false);
                }
            }
            catch (Exception ex)
            {
                WriteLog("EVENT_DUMP", $"Failed to dump queue window: {ex.Message}", console: false);
            }
        }

        private static void LogRoundStartDetails(GameServer server)
        {
            try
            {
                string mode = GetMemberStr(server, "GameMode");
                if (string.IsNullOrEmpty(mode))
                {
                    object gm = GetMemberObj(server, "ServerSettings");
                    mode = GetMemberStr(gm, "GameModeIdentifier");
                }

                string seed = "?";
                try
                {
                    PropertyInfo pLoaded = AccessTools.Property(typeof(Level), "Loaded");
                    object loadedLvl = pLoaded?.GetValue(null);
                    if (loadedLvl != null) seed = GetMemberStr(loadedLvl, "Seed");
                }
                catch { }

                var subs = new List<string>();
                try
                {
                    PropertyInfo pSubs = AccessTools.Property(typeof(Submarine), "Loaded");
                    if (pSubs?.GetValue(null) is IEnumerable subList)
                    {
                        foreach (object sub in subList)
                        {
                            if (sub == null) continue;
                            object info = GetMemberObj(sub, "Info");
                            string sName = GetMemberStr(info, "Name");
                            string sType = GetMemberStr(info, "Type");
                            subs.Add(string.IsNullOrEmpty(sType) ? sName : $"{sName}({sType})");
                        }
                    }
                }
                catch { }

                int entityCount = -1;
                try
                {
                    MethodInfo mEnts = AccessTools.Method(typeof(Entity), "GetEntities");
                    if (mEnts?.Invoke(null, null) is ICollection col)
                    {
                        entityCount = col.Count;
                    }
                }
                catch { }

                int queuedCount = GetQueuedEventCount(server);
                WriteLog("ROUND", $"Started | Mode={mode} | Seed={seed} | Subs=[{string.Join(", ", subs)}] | Entities={entityCount} | QueuedEvents={queuedCount}", console: true, color: Color.Cyan);
            }
            catch (Exception ex)
            {
                WriteLog("ROUND", $"Started (details error: {ex.Message})", console: false);
            }
        }

        private static int GetQueuedEventCount(GameServer server)
        {
            if (server == null || _entityEventManagerField == null || _semEventsField == null) return 0;
            try
            {
                object sem = _entityEventManagerField.GetValue(server);
                if (sem != null && _semEventsField.GetValue(sem) is IList evs)
                {
                    return evs.Count;
                }
            }
            catch { }
            return 0;
        }

        // ==================== SETTINGS & TRANSPORT ====================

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
                WriteLog("WARN", "TuneLidgrenPeerObject error: " + ex.Message, console: true, color: Color.Yellow);
            }
        }

        private static void ResizeBoundSocket(object netServer)
        {
            try
            {
                if (_netPeerSocketField?.GetValue(netServer) is Socket sock)
                {
                    try { sock.ReceiveBufferSize = TargetSocketBufferBytes; }
                    catch { try { sock.ReceiveBufferSize = FallbackSocketBufferBytes; } catch { } }
                    try { sock.SendBufferSize = TargetSocketBufferBytes; }
                    catch { try { sock.SendBufferSize = FallbackSocketBufferBytes; } catch { } }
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

        private static int ClampNetConnection(object netConn, bool resetTimeout)
        {
            int curMtu = -1;
            if (netConn == null) return curMtu;
            try
            {
                if (_netConnCurrentMtuField != null)
                {
                    curMtu = (int)_netConnCurrentMtuField.GetValue(netConn);
                    if (curMtu > SafeLidgrenMtu)
                    {
                        _netConnCurrentMtuField.SetValue(netConn, SafeLidgrenMtu);
                        curMtu = SafeLidgrenMtu;
                    }
                }
                if (resetTimeout && _netConnResetTimeoutMethod != null)
                {
                    _netConnResetTimeoutMethod.Invoke(netConn, new object[] { GetNetTimeNow() });
                }
            }
            catch { }
            return curMtu;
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

        // ==================== HARMONY PATCHES ====================

        private static void Postfix_LidgrenStart(object __instance)
        {
            TuneLidgrenPeerObject(__instance);
            ApplyServerSettingsFloors(GameMain.Server?.ServerSettings);
            ClampFileSenderChunk(GameMain.Server);
            WriteLog("BOOT", $"LidgrenServerPeer.Start tuned | MTU={SafeLidgrenMtu} SockBuf={_lastConfiguredSocketRecv}/{_lastConfiguredSocketSend}", console: false);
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
                    int mtu = ClampNetConnection(senderConn, resetTimeout: true);
                    string rep = GetMemberObj(senderConn, "RemoteEndPoint")?.ToString() ?? "?";
                    WriteLog("CONN", $"Incoming Lidgren connection from {rep} | ClampedMTU={mtu}", console: false);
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

        private static void Prefix_ObserveClientLifecycle(GameServer __instance, MethodBase __originalMethod, object[] __args)
        {
            try
            {
                string methodName = __originalMethod?.Name ?? "?";
                Client client = null;
                NetworkConnection conn = null;
                var extraArgs = new List<string>();

                if (__args != null)
                {
                    foreach (object arg in __args)
                    {
                        if (arg == null) continue;
                        if (client == null && arg is Client cArg)
                        {
                            client = cArg;
                            continue;
                        }
                        if (conn == null && arg is NetworkConnection ncArg)
                        {
                            conn = ncArg;
                            continue;
                        }
                        string s = arg.ToString();
                        if (!string.IsNullOrEmpty(s))
                        {
                            if (s.Length > 260) s = s.Substring(0, 260) + "...";
                            extraArgs.Add($"{arg.GetType().Name}={s}");
                        }
                    }
                }

                if (client == null && conn != null)
                {
                    client = FindConnectedClient(__instance, conn);
                }

                string tag = methodName == "HandleClientError" ? "CLIENT_ERROR"
                           : methodName == "KickClient" ? "KICK"
                           : "DISCONNECT";

                if (client == null)
                {
                    string ep = GetConnEndpoint(conn);
                    WriteLog(tag, $"{methodName} (no Client object, ep={ep}) | Args=[{string.Join("; ", extraArgs)}]", console: false);
                    return;
                }

                bool inGame = GetClientBool(client, _clientInGameProp, null);
                bool needsMid = GetClientBool(client, _clientNeedsMidRoundProp, _clientNeedsMidRoundField);
                ushort ack = GetClientUShort(client, _clientLastRecvEventIdProp, _clientLastRecvEventIdField);
                ushort unrecv = GetClientUShort(client, _clientUnreceivedCountProp, _clientUnreceivedCountField);
                double rttMs = GetClientPingSec(client) * 1000.0;
                double roundElapsed = GetRoundElapsedSeconds(__instance);
                string endpoint = GetClientEndpoint(client);

                int stuck = 0, rescues = 0, accel = 0;
                lock (StateLock)
                {
                    if (SyncStates.TryGetValue(client, out ClientSyncState st))
                    {
                        stuck = st.ConsecutiveHeadResends;
                        rescues = st.TotalReliableRescues;
                        accel = st.TotalAcceleratorPackets;
                    }
                }

                WriteLog(tag, $"{methodName} client='{client.Name}' ep={endpoint} InGame={inGame} MidSync={needsMid} RTT={rttMs:0}ms AckID={ack} Unrecv={unrecv} Stuck={stuck} Rescues={rescues} Accel={accel} RoundElapsed={roundElapsed:0.0}s | Args=[{string.Join("; ", extraArgs)}]", console: methodName == "HandleClientError", color: Color.Yellow);

                // Dump the exact event queue window around ack (throttled per client to prevent duplicate spam when Kick calls Disconnect)
                string dumpKey = $"{client.Name}|{endpoint}";
                double now = Timing.TotalTime;
                bool shouldDump = false;
                lock (StateLock)
                {
                    if (!LastQueueDumpByClient.TryGetValue(dumpKey, out double lastTime) || now - lastTime >= QueueDumpThrottleSec)
                    {
                        LastQueueDumpByClient[dumpKey] = now;
                        shouldDump = true;
                    }
                }
                if (shouldDump && __instance != null && __instance.GameStarted)
                {
                    DumpEventQueueWindow(__instance, ack, client.Name);
                }
            }
            catch { }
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
                    Client c = FindConnectedClient(__instance, sender);
                    string cname = c?.Name ?? GetConnEndpoint(sender);
                    double now = Timing.TotalTime;

                    if (!__instance.GameStarted)
                    {
                        bool newlyQueued = false;
                        lock (StateLock)
                        {
                            if (!AwaitingFinalizeByConn.ContainsKey(sender))
                            {
                                AwaitingFinalizeByConn[sender] = new FinalizePending
                                {
                                    FirstRequestedTime = now,
                                    LastSentTime = 0.0,
                                    RetryCount = 0,
                                    WasQueuedBeforeStart = true
                                };
                                newlyQueued = true;
                            }
                        }
                        if (newlyQueued)
                        {
                            WriteLog("FINALIZE", $"Client '{cname}' sent REQUEST_STARTGAMEFINALIZE before GameStarted — queued", console: false);
                        }
                        return false;
                    }
                    else
                    {
                        lock (StateLock)
                        {
                            AwaitingFinalizeByConn[sender] = new FinalizePending
                            {
                                FirstRequestedTime = now,
                                LastSentTime = now,
                                RetryCount = 0,
                                WasQueuedBeforeStart = false
                            };
                        }
                        if (_verboseLogging)
                        {
                            WriteLog("FINALIZE", $"Client '{cname}' sent REQUEST_STARTGAMEFINALIZE (GameStarted=true, vanilla send active)", console: false);
                        }
                        return true;
                    }
                }
            }
            catch { }
            return true;
        }

        private static void TrackClientTransitions(GameServer server, double now)
        {
            if (server == null) return;
            try
            {
                var currentSet = new HashSet<Client>();
                foreach (Client c in server.ConnectedClients)
                {
                    if (c == null) continue;
                    currentSet.Add(c);
                    bool inGame = GetClientBool(c, _clientInGameProp, null);
                    bool needsMid = GetClientBool(c, _clientNeedsMidRoundProp, _clientNeedsMidRoundField);

                    ClientTrackInfo info;
                    bool joined = false;
                    bool enteredInGame = false;
                    lock (StateLock)
                    {
                        if (!TrackedClients.TryGetValue(c, out info))
                        {
                            info = new ClientTrackInfo
                            {
                                Name = c.Name ?? "?",
                                SessionId = GetMemberStr(c, "SessionId"),
                                AccountId = GetClientAccountId(c),
                                Endpoint = GetClientEndpoint(c),
                                WasInGame = inGame,
                                JoinedTotalTime = now
                            };
                            TrackedClients[c] = info;
                            joined = true;
                        }
                        else
                        {
                            if (!info.WasInGame && inGame)
                            {
                                enteredInGame = true;
                            }
                            info.WasInGame = inGame;
                        }
                    }

                    if (joined)
                    {
                        double rttMs = GetClientPingSec(c) * 1000.0;
                        WriteLog("JOIN", $"Client '{info.Name}' joined | Session={info.SessionId} Account={info.AccountId} ep={info.Endpoint} RTT={rttMs:0}ms InGame={inGame}", console: false);
                    }
                    else if (enteredInGame && server.GameStarted)
                    {
                        double elapsedFromStart = _roundStartedTotalTime > 0 ? now - _roundStartedTotalTime : GetRoundElapsedSeconds(server);
                        ushort ack = GetClientUShort(c, _clientLastRecvEventIdProp, _clientLastRecvEventIdField);
                        double rttMs = GetClientPingSec(c) * 1000.0;
                        WriteLog("FINALIZE", $"Client '{info.Name}' entered InGame=true | ElapsedFromRoundStart={elapsedFromStart:0.00}s MidSync={needsMid} AckID={ack} RTT={rttMs:0}ms", console: false);
                    }
                }

                List<ClientTrackInfo> leftList = null;
                lock (StateLock)
                {
                    List<Client> toRemove = null;
                    foreach (var kv in TrackedClients)
                    {
                        if (!currentSet.Contains(kv.Key))
                        {
                            if (toRemove == null) toRemove = new List<Client>();
                            toRemove.Add(kv.Key);
                            if (leftList == null) leftList = new List<ClientTrackInfo>();
                            leftList.Add(kv.Value);
                        }
                    }
                    if (toRemove != null)
                    {
                        foreach (Client rem in toRemove)
                        {
                            TrackedClients.Remove(rem);
                            SyncStates.Remove(rem);
                        }
                    }
                }

                if (leftList != null)
                {
                    foreach (ClientTrackInfo info in leftList)
                    {
                        WriteLog("LEAVE", $"Client '{info.Name}' left ConnectedClients | Session={info.SessionId} ep={info.Endpoint} Duration={Math.Max(0, now - info.JoinedTotalTime):0.0}s", console: false);
                    }
                }
            }
            catch { }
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
                _roundStartedTotalTime = now;
                ApplyServerSettingsFloors(__instance.ServerSettings);
                TuneLiveServerPeer(__instance);
                ClampFileSenderChunk(__instance);
                ResetAllConnectionTimeouts(__instance);
                ResetAllQueuedEventTimes(__instance);
                LogRoundStartDetails(__instance);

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
                        if (client == null || GetClientBool(client, _clientInGameProp, null))
                        {
                            lock (StateLock) { AwaitingFinalizeByConn.Remove(kv.Key); }
                            continue;
                        }
                        try
                        {
                            _sendRoundStartFinalizeMethod.Invoke(__instance, new object[] { client });
                            kv.Value.LastSentTime = now;
                            kv.Value.RetryCount = 1;
                            WriteLog("FINALIZE", $"Flushed queued STARTGAMEFINALIZE to '{client.Name}' (waited {Math.Max(0, now - kv.Value.FirstRequestedTime):0.00}s)", console: false);
                        }
                        catch (Exception ex)
                        {
                            WriteLog("WARN", $"Failed flushing STARTGAMEFINALIZE to '{client.Name}': {ex.Message}", console: false);
                        }
                    }
                }
            }
            else if (!isStarted && _wasGameStarted)
            {
                double dur = _roundStartedTotalTime > 0 ? now - _roundStartedTotalTime : 0.0;
                _roundStartedTotalTime = 0.0;
                WriteLog("ROUND", $"Ended | Duration={dur:0.0}s", console: false);
                lock (StateLock)
                {
                    AwaitingFinalizeByConn.Clear();
                    SyncStates.Clear();
                    LastQueueDumpByClient.Clear();
                }
            }

            if (isStarted)
            {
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
                                WriteLog("FINALIZE", $"Retry #{kv.Value.RetryCount} STARTGAMEFINALIZE to '{client.Name}'", console: false);
                            }
                            catch { }
                        }
                        else if (kv.Value.RetryCount >= FinalizeMaxRetries && now - kv.Value.LastSentTime >= FinalizeRetryIntervalSec * 2)
                        {
                            WriteLog("FINALIZE", $"Stopped retrying STARTGAMEFINALIZE for '{client.Name}' after {kv.Value.RetryCount} retries (still !InGame)", console: false);
                            lock (StateLock) { AwaitingFinalizeByConn.Remove(kv.Key); }
                        }
                    }
                }

                if (deltaTime > 0.5f && now - _lastLagSpikeResetTime >= 2.0)
                {
                    _lastLagSpikeResetTime = now;
                    ResetAllQueuedEventTimes(__instance);
                    WriteLog("LAG", $"Main thread spike dt={deltaTime * 1000.0:0}ms | Shielded {GetQueuedEventCount(__instance)} queued events | Connected={__instance.ConnectedClients.Count}", console: false);
                }
            }

            TrackClientTransitions(__instance, now);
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
                WriteLog("SYNC", $"InitClientMidRoundSync client='{client.Name}' unreceived={unreceived} timeoutSec={Math.Max(180.0, 60.0 + unreceived * 0.06):0.0}s", console: false);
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

        private static void Prefix_LidgrenSend(ref DeliveryMethod deliveryMethod)
        {
            if (_upgradeNextSendToReliable && deliveryMethod == DeliveryMethod.Unreliable)
            {
                deliveryMethod = DeliveryMethod.Reliable;
                _upgradeNextSendToReliable = false;
            }
        }

        private static void Prefix_ClientWriteIngame(GameServer __instance, Client c)
        {
            _inClientWriteIngame = true;
            _currentWriteIngameClient = c;
            _ingameEventPacketsThisCall = 0;
            _upgradeNextSendToReliable = false;
            _modifiedMaxEventPackets = false;
            _savedMaxEventPackets = NetConfig.MaxEventPacketsPerUpdate;

            if (__instance == null || c == null || !__instance.GameStarted) return;

            try
            {
                double now = GetNetTimeNow();
                ClientSyncState st;
                lock (StateLock)
                {
                    SyncStates.TryGetValue(c, out st);
                }

                // 1. Reliable rescue preparation: clear stuck head timestamps so vanilla loop selects the blocking event batch
                if (st != null && st.ConsecutiveHeadResends >= RescueResendThreshold && now - st.LastReliableRescueTime > RescueCooldownSec)
                {
                    if (_clientEntityEventLastSentField?.GetValue(c) is Dictionary<ushort, double> lastSentMap)
                    {
                        ushort ack = GetClientUShort(c, _clientLastRecvEventIdProp, _clientLastRecvEventIdField);
                        ushort expectedHead = (ushort)(ack + 1);
                        lastSentMap.Remove(st.LastHeadId);
                        lastSentMap.Remove(expectedHead);
                    }
                    return;
                }

                // 2. Conservative catch-up accelerator: only for mid-round sync or after initial 8s round-start settle
                bool needsMid = GetClientBool(c, _clientNeedsMidRoundProp, _clientNeedsMidRoundField);
                double roundElapsed = GetRoundElapsedSeconds(__instance);
                int queuedCount = GetQueuedEventCount(__instance);

                if ((needsMid || roundElapsed > CatchUpMinRoundElapsedSec) &&
                    queuedCount > CatchUpBehindThreshold &&
                    st != null && st.HasAcked &&
                    now - st.LastAckAdvanceTime < 1.0 &&
                    st.ConsecutiveHeadResends == 0)
                {
                    NetConfig.MaxEventPacketsPerUpdate = Math.Max(_savedMaxEventPackets, _savedMaxEventPackets + ExtraCatchUpPackets);
                    _modifiedMaxEventPackets = true;
                }
            }
            catch { }
        }

        private static Exception Finalizer_ClientWriteIngame(Exception __exception)
        {
            _upgradeNextSendToReliable = false;
            _inClientWriteIngame = false;
            _currentWriteIngameClient = null;
            if (_modifiedMaxEventPackets)
            {
                NetConfig.MaxEventPacketsPerUpdate = _savedMaxEventPackets;
                _modifiedMaxEventPackets = false;
            }
            return __exception;
        }

        private static void Postfix_EventManagerWrite(Client client, ref List<NetEntityEvent> sentEvents)
        {
            if (client == null || sentEvents == null || sentEvents.Count == 0) return;

            try
            {
                bool isCurrentIngame = _inClientWriteIngame && client == _currentWriteIngameClient;
                if (isCurrentIngame)
                {
                    _ingameEventPacketsThisCall++;
                }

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

                    if (isCurrentIngame && _modifiedMaxEventPackets && _ingameEventPacketsThisCall > _savedMaxEventPackets)
                    {
                        st.TotalAcceleratorPackets++;
                    }
                }

                if (_verboseLogging && isCurrentIngame)
                {
                    WriteLog("TRACE", $"Write client='{client.Name}' ack={ack} head={headId} count={sentEvents.Count} stuck={st.ConsecutiveHeadResends} mid={needsMid} rtt={rtt * 1000.0:0}ms", console: false);
                }

                // Upgrade this exact vanilla UPDATE_INGAME packet to Reliable when stuck on the same head event
                if (isCurrentIngame &&
                    ActivePatches.Contains("LidgrenServerPeer.Send") &&
                    isBlockingHead &&
                    st.ConsecutiveHeadResends >= RescueResendThreshold &&
                    now - st.LastReliableRescueTime > RescueCooldownSec)
                {
                    _upgradeNextSendToReliable = true;
                    if (_clientEntityEventLastSentField?.GetValue(client) is Dictionary<ushort, double> rescueMap)
                    {
                        double backoffStamp = now + 0.50;
                        for (int i = 0; i < sentEvents.Count; i++)
                        {
                            rescueMap[GetEventId(sentEvents[i])] = backoffStamp;
                        }
                    }
                    int totalRescues;
                    lock (StateLock)
                    {
                        st.LastReliableRescueTime = now;
                        st.TotalReliableRescues++;
                        totalRescues = st.TotalReliableRescues;
                    }
                    WriteLog("RESCUE", $"Upgraded packet to Reliable for '{client.Name}' | RTT={rtt * 1000.0:0}ms AckID={ack} Stuck={st.ConsecutiveHeadResends} TotalRescues={totalRescues} Count={sentEvents.Count} | Head: {DescribeEvent(sentEvents[0])}", console: false);
                    return;
                }

                // Gentle RTT-pacing: only engage when resending a stuck head or when client RTT is genuinely high (>90ms)
                if (st.ConsecutiveHeadResends < 1 && rtt <= HighRttPacingThresholdSec)
                {
                    return;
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

                double desiredInterval = (st.ConsecutiveHeadResends >= RescueResendThreshold && now - st.LastAckAdvanceTime > 1.5)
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

        private static Client FindConnectedClient(GameServer server, NetworkConnection conn)
        {
            if (server == null || conn == null) return null;
            foreach (Client c in server.ConnectedClients)
            {
                if (c != null && c.Connection == conn) return c;
            }
            return null;
        }

        // ==================== CONSOLE COMMANDS ====================

        private static void PrintConsole(string msg, Color? color = null)
        {
            try { DebugConsole.NewMessage(msg, color ?? Color.Cyan); }
            catch { try { Console.WriteLine(msg); } catch { } }
        }

        private void RegisterConsoleCommand()
        {
            _netfixCommand = new DebugConsole.Command("netfix", "netfix [status|tail [N]|packages|verbose [on|off]] - HostingNetFix v" + PluginVersion + " diagnostics", (string[] args) =>
            {
                string sub = (args != null && args.Length > 0 ? args[0] : "status").Trim().ToLowerInvariant();

                if (sub == "tail")
                {
                    int count = 30;
                    if (args.Length > 1 && int.TryParse(args[1], out int parsed))
                    {
                        count = Math.Clamp(parsed, 1, 150);
                    }
                    string[] snapshot;
                    lock (LogLock)
                    {
                        snapshot = LogRingBuffer.ToArray();
                    }
                    int start = Math.Max(0, snapshot.Length - count);
                    PrintConsole($"=== HostingNetFix v{PluginVersion} Log Tail ({snapshot.Length - start}/{snapshot.Length}) ===");
                    for (int i = start; i < snapshot.Length; i++)
                    {
                        PrintConsole(snapshot[i], Color.LightGray);
                    }
                    return;
                }

                if (sub == "packages")
                {
                    List<string> pkgs = CollectPackageLines();
                    PrintConsole($"=== HostingNetFix v{PluginVersion} Loaded Packages ({pkgs.Count}) ===");
                    foreach (string p in pkgs)
                    {
                        PrintConsole(p, Color.LightGray);
                    }
                    return;
                }

                if (sub == "verbose")
                {
                    if (args.Length > 1)
                    {
                        string v = args[1].Trim().ToLowerInvariant();
                        _verboseLogging = (v == "on" || v == "1" || v == "true");
                    }
                    else
                    {
                        _verboseLogging = !_verboseLogging;
                    }
                    WriteLog("CMD", $"Verbose logging set to {_verboseLogging}", console: true);
                    return;
                }

                GameServer srv = GameMain.Server;
                ServerSettings ss = srv?.ServerSettings;
                PrintConsole($"=== HostingNetFix v{PluginVersion} Status ===");
                PrintConsole($"GameVersion: {GetGameVersion()} | Verbose: {_verboseLogging}");
                PrintConsole($"Logs: {PrimaryLogPath} | {GetDailyLogPath()}");
                PrintConsole($"Active patches ({ActivePatches.Count}): {string.Join(", ", ActivePatches)}");
                PrintConsole($"Lidgren: MTU={SafeLidgrenMtu}, Timeout={TargetConnectionTimeout:0}s, PingInterval={TargetPingInterval:0.0}s, SockBuf={_lastConfiguredSocketRecv}/{_lastConfiguredSocketSend}, Tuned={_lidgrenTunedOnce}");
                if (ss != null)
                {
                    PrintConsole($"Settings: TimeoutInGame={GetPropStr(ss, "TimeoutThresholdInGame")}, TimeoutNotInGame={GetPropStr(ss, "TimeoutThresholdNotInGame")}, RoundStartSync={GetPropStr(ss, "RoundStartSyncDuration")}, EventRemoval={GetPropStr(ss, "EventRemovalTime")}, OldRecvKick={GetPropStr(ss, "OldReceivedEventKickTime")}, OldEventKick={GetPropStr(ss, "OldEventKickTime")}, MinMidRound={GetPropStr(ss, "MinimumMidRoundSyncTimeout")}, MaxPkt={GetPropStr(ss, "MaxPacketAmount")}");
                }
                int evCount = GetQueuedEventCount(srv);
                PrintConsole($"Queued events: {evCount} | AwaitingFinalize: {AwaitingFinalizeByConn.Count} | GameStarted: {srv?.GameStarted}");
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
                        PrintConsole($"  Client '{c.Name}': InGame={inGame}, MidSync={mid}, RTT={rttMs:0}ms, AckID={ack}, Stuck={stuck}, Rescues={rescues}, Accel={accel}");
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
if ! curl -fsSL "https://raw.githubusercontent.com/VORON2272/barotrauma-netfix/main/LocalMods/HostingNetFix/Lua/Autorun/hosting_netfix.lua?v=2.0.2" -o "${LUA_SCRIPT_PATH}.tmp" 2>/dev/null || [ ! -s "${LUA_SCRIPT_PATH}.tmp" ]; then
rm -f "${LUA_SCRIPT_PATH}.tmp" 2>/dev/null || true
cat << 'EOF_LUA_FALLBACK' > "${LUA_SCRIPT_PATH}"
-- LocalMods/HostingNetFix/Lua/Autorun/hosting_netfix.lua (v2.0.2, Barotrauma v1.15.40.0+)
-- Серверный Lua-компаньон HostingNetFix v2.0.2:
-- 1. Автоопределение C# Harmony-плагина (через _G.__HostingNetFixCSActive или команду netfix):
--    если C# плагин активен, тяжёлые MoonSharp-хуки на Lidgren (GetMTU / ForwardToLidgren) и досылка лобби пропускаются.
-- 2. Fallback-ограничение MTU в Lidgren (1280 байт), если C# скрипты отключены.
-- 3. Применение настроек из панели Pterodactyl (LocalMods/HostingNetFix/Lua/panel_settings.lua).
-- 4. Защита от падения ServerSettings.get_MissionTypes (ArgumentNullException).
-- 5. Сжатие избыточных чанков описания message1+ в A2S_RULES через Steamworks.SteamServer.SetKey (НЕ скрывая contentpackage!).
-- 6. Очистка управляющих символов в имени сервера.
-- 7. Точечная досылка лобби (только когда C# плагин не активен и GameSession == nil) при InitialLobbyUpdateSent == false.

if not SERVER then return end
if _G.__HostingNetFixV2Loaded then return end
_G.__HostingNetFixV2Loaded = true

local modPath = ...
local SAFE_LIDGREN_MTU = 1280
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

-- 5. Сжатие избыточных чанков описания (message1+) в UDP-ответе A2S_RULES
--    Ключи contentpackage НЕ обрезаем (ванильная Barotrauma 1.15.40.0 сама ограничивает MaxPackagesToList = 10)
pcall(function()
    Hook.Patch("Steamworks.SteamServer", "SetKey", function(instance, ptable)
        local k = tostring(ptable["Key"] or "")
        if string.sub(k, 1, 7) == "message" and k ~= "message0" and k ~= "messagecount" then
            ptable.PreventExecution = true
            return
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

if not csActive then
    Hook.Add("clientConnected", "HostingNetFix_ResyncLobby", function(client)
        if client and client.Connection then
            clampConnectionMTU(client.Connection)
        end
        Timer.Wait(function() resyncClientLobbyIfNeeded(client) end, 2500)
        Timer.Wait(function() resyncClientLobbyIfNeeded(client) end, 6500)
    end)
end

print("[HostingNetFix] v2.0.2 Lua companion loaded (CSharpActive=" .. tostring(csActive) .. ", DirectLobby=" .. tostring(hasDirectClientWriteLobby) .. ", FallbackMTU=" .. (lidgrenFallbackActive and tostring(SAFE_LIDGREN_MTU) or (csActive and "managed-by-cs" or "sandbox")) .. ")")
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
mkdir -p "${MOD_DIR}/Lua" "${MOD_DIR}/Logs" "ServerLogs" 2>/dev/null || true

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

echo "[HostingNetFix] Конфиг обновлён (v2.0.2)"
