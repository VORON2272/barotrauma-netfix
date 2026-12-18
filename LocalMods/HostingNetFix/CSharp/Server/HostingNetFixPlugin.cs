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
