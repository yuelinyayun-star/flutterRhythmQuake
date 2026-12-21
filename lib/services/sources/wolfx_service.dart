/// Wolfx 地震预警聚合服务
///
/// 本模块实现了 Wolfx WebSocket API 的数据获取与处理。
/// Wolfx 是一个聚合多个地震预警数据源的实时推送服务。
///
/// 支持的数据源：
/// - **JMA**: 日本气象厅紧急地震速报
/// - **CENC**: 中国地震台网中心地震预警
/// - **FJ_EEW**: 福建省地震局地震预警
/// - **CQ_EEW**: 重庆市地震局地震预警
/// - **SC_EEW**: 四川省地震局地震预警
/// - **CWA**: 台湾中央气象署地震预警
///
/// 主要功能：
/// - WebSocket 实时连接管理
/// - 多格式消息解析与分发
/// - 自动重连与错误处理
/// - 心跳检测与响应
///
/// 数据流程：
/// 1. 建立 WebSocket 连接到 wss://ws-api.wolfx.jp/all_eew
/// 2. 接收实时推送的地震预警消息
/// 3. 根据消息类型分发到对应的处理方法
/// 4. 解析数据并转换为统一的 QuakeMessage 格式
/// 5. 通过回调通知上层应用

import 'dart:async';
import 'dart:isolate' show TransferableTypedData;
import 'hosted_wolfx_ingress.dart';
import 'api_json_decoder.dart';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'wolfx_socket_stub.dart'
    if (dart.library.io) 'wolfx_socket_io.dart'
    as socket;
import 'wolfx_jma_detail_feed.dart';
import 'wolfx_policy_portable.dart'
    if (dart.library.io) 'wolfx_policy_io.dart' as policy;
import '../../models/unified_quake_data.dart';
import 'base_source.dart';
import '../quake_event_adapter.dart';
import '../../models/quake_message.dart';
import '../../models/source_status.dart';
import '../../models/tsunami_message.dart';

/// Wolfx 服务类
///
/// 继承自 BaseSourceService，实现 Wolfx API 的具体逻辑。
/// 负责管理 WebSocket 连接、消息解析和数据分发。
class WolfxService extends BaseSourceService {
  WolfxService({this.hostedList, this.hostedCenc = false})
    : _loopbackUrls = null;

  /// The old implementation is used as the localhost oracle without any
  /// production Wolfx/JMA traffic. No production call site uses this factory.
  WolfxService.loopbackForTest(List<Uri> urls)
    : hostedList = null,
      hostedCenc = false,
      _loopbackUrls = List.unmodifiable(urls.map((uri) {
        if (uri.scheme != 'ws' || uri.host != '127.0.0.1' ||
            !uri.hasPort || uri.userInfo.isNotEmpty) {
          throw ArgumentError('Wolfx test endpoint must be local');
        }
        return uri.toString();
      })) {
    if (urls.length != _wsUrls.length) {
      throw ArgumentError('Test needs all existing Wolfx endpoint slots');
    }
  }

  final List<String>? _loopbackUrls;
  List<String> get _connectionUrls => _loopbackUrls ?? _wsUrls;
  final void Function(String, TransferableTypedData)? hostedList;
  final bool hostedCenc;
  late final _ingress = HostedWolfxIngress(_acceptHosted, (error) {
    print('Wolfx 数据解析异常: $error');
  });
  void _acceptHosted(int serial, WolfxIngressFrame msg) {
    final channel = _channel;
    if (channel == null || !_isActiveConnection(channel, serial)) return;
    if (msg.route == WolfxRoute.cencList) {
      final first = msg.firstEntry;
      if (first != null) _emitUnified('cencEqlist', first);
      if (msg.listBytes != null && _lastPublishedCencEqlist != msg.raw) {
        hostedList!('cenc', msg.listBytes!);
        _lastPublishedCencEqlist = msg.raw;
      }
    } else if (msg.route == WolfxRoute.jmaList) {
      if (msg.listBytes != null) hostedList!('jma', msg.listBytes!);
    } else {
      _dispatch(
        msg.raw, channel, serial,
        decoded: (body: msg.payload!, route: msg.route),
      );
    }
  }

  late final _jmaDetail = WolfxJmaDetailFeed(onReport: emitUnified);

  Future<List<UnifiedQuakeData>>? readJmaObservationSnapshot() =>
      _jmaDetail.runningObservationSnapshot();

  /// 服务名称标识
  @override
  String get name => 'Wolfx';

  // ═══════════════════════════════════════════════════════════════════════════
  // 连接配置
  // ═══════════════════════════════════════════════════════════════════════════

  /// WebSocket 服务端点列表 (支持备用源)
  static const List<String> _wsUrls = [
    "wss://ws-api.wolfx.jp/all_eew",
    "wss://api.wolfx.jp/all_eew",
    "wss://ws-api.wolfx.jp/",
  ];
  policy.WolfxConnection? _owner;
  policy.WolfxConnection get _connection => _owner ??= policy.openConnection();

  /// WebSocket 通道实例
  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _channelSubscription;

  // ═══════════════════════════════════════════════════════════════════════════
  // 状态变量
  // ═══════════════════════════════════════════════════════════════════════════

  /// 重连定时器
  Timer? _reconnectTimer;
  Timer? _queryTimer;

  /// 每种报文仅保留最后一次完整原始内容，用于压制查询得到的重复日志。
  final Map<String, String> _lastLoggedRawPayloadByType = {};
  String? _lastPublishedCencEqlist;

  void Function(List<QuakeMessage>)? onCencEqlistUpdated;
  void Function(List<QuakeMessage>)? onJmaEqlistUpdated;
  void Function(Map<String, dynamic> snapshot)? onJmaSpecialEqUpdated;

  // ═══════════════════════════════════════════════════════════════════════════
  // 连接管理
  // ═══════════════════════════════════════════════════════════════════════════

  /// 发起连接
  ///
  /// 建立 WebSocket 连接到 Wolfx 服务器。
  /// 连接成功后自动监听消息流，连接失败则触发重连机制。
  @override
  void connect() {
    final subscriptions = policy.subscriptions;
    if (_loopbackUrls == null) _jmaDetail.start();
    unawaited(_connect(subscriptions));
  }

  Future<void> _connect(policy.WolfxSubscriptions subscriptions) async {
    _lastLoggedRawPayloadByType.clear();
    final serial = _connection.start();
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _cleanup();
    if (!_isCurrentConnection(serial)) return;

    final targetUrl = _connectionUrls[_connection.endpoint];
    onStatusChanged?.call(SourceStatus.connecting);
    print("正在建立 Wolfx 链路: $targetUrl (尝试次数: ${_connection.failures + 1})");

    WebSocketChannel? channel;
    try {
      final newChannel = await socket.connectWolfxSocket(targetUrl);

      channel = newChannel;
      if (!_isCurrentConnection(serial)) {
        await newChannel.sink.close();
        return;
      }
      _channel = newChannel;
      _channelSubscription = newChannel.stream.listen(
        (data) {
          if (!_isActiveConnection(newChannel, serial)) return;

          // 收到首包才表示数据链路真正恢复。
          if (_connection.failures > 0) {
            print("Wolfx 链路已恢复正常");
            _connection.recovered();
          }
          onStatusChanged?.call(SourceStatus.connected);
          if (hostedList == null) {
            _dispatch(data, newChannel, serial);
          } else if (data is String) {
            _ingress.add(serial, hostedCenc, data);
          } else {
            // The existing wire decoder accepts JSON text, never binary frames.
            print('Wolfx 数据解析异常: expected JSON text');
          }
        },
        onDone: () {
          if (!_isActiveConnection(newChannel, serial)) return;
          print("Wolfx 链路远程关闭");
          unawaited(_handleFailure(newChannel, serial));
        },
        onError: (Object err) {
          if (!_isActiveConnection(newChannel, serial)) return;
          print("Wolfx 链路传输错误: $err");
          unawaited(_handleFailure(newChannel, serial));
        },
        cancelOnError: true,
      );

      // 连接成功立即更新状态，避免无数据时长时间红标
      onStatusChanged?.call(SourceStatus.connected);

      unawaited(_sendSubscriptionMessages(newChannel, serial));
      _queryTimer?.cancel();
      _queryTimer = Timer.periodic(
        subscriptions.cycle,
        (_) => unawaited(_sendSubscriptionMessages(newChannel, serial)),
      );
    } catch (e) {
      if (!_connection.canFail(serial)) return;
      print("Wolfx 初始握手失败: $e");
      await _handleFailure(channel, serial, handshakeFailed: true);
    }
  }

  bool _isCurrentConnection(int serial) {
    return _connection.current(serial);
  }

  bool _isActiveConnection(WebSocketChannel channel, int serial) {
    return _isCurrentConnection(serial) && identical(_channel, channel);
  }

  void _logRawPayload(
    String type,
    Map<String, dynamic> json,
    String rawPayload,
  ) {
    if (_lastLoggedRawPayloadByType[type] == rawPayload) return;
    _lastLoggedRawPayloadByType[type] = rawPayload;
    print('RAW >> Wolfx $type: $json');
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // 消息分发
  // ═══════════════════════════════════════════════════════════════════════════

  /// 消息分发器
  ///
  /// 根据消息类型将数据分发到对应的处理方法。
  ///
  /// 支持的消息类型：
  /// - `heartbeat`: 心跳消息，需要回复 pong
  /// - `jma_eew`: 日本气象厅紧急地震速报
  /// - `cenc_eew`: 中国地震台网中心地震预警
  /// - `fj_eew`: 福建省地震局地震预警
  /// - `cq_eew`: 重庆市地震局地震预警
  /// - `sc_eew`: 四川省地震局地震预警
  /// - `cenc_eqlist`: 中国地震台网地震列表
  /// - 空类型: 台湾中央气象署地震预警
  ///
  /// 参数：
  /// - [data]: 原始消息数据
  void _dispatch(
    dynamic data,
    WebSocketChannel channel,
    int connectionSerial, {
    WolfxEnvelope? decoded,
  }) {
    try {
      final frame = decoded ?? decodeWolfxSocketFrame(data);
      if (frame == null) return;
      final json = frame.body;
      final rawPayload = data is String ? data : jsonEncode(json);

      final String type = json['type']?.toString() ?? '';

      switch (frame.route) {
        case WolfxRoute.heartbeat:
          if (!_isActiveConnection(channel, connectionSerial)) return;
          channel.sink.add(
            jsonEncode({
              "type": "pong",
              "timestamp": json['timestamp']?.toString(),
            }),
          );
          return;
        case WolfxRoute.pong:
          return;
        case WolfxRoute.jmaEew:
        case WolfxRoute.ceaEew:
        case WolfxRoute.cwaEew:
        case WolfxRoute.fjEew:
        case WolfxRoute.cqEew:
        case WolfxRoute.scEew:
          _logRawPayload(type.isEmpty ? 'cwa_eew' : type, json, rawPayload);
          _emitUnified(frame.route.source!, json);
          break;
        case WolfxRoute.cencList:
          _logRawPayload(type, json, rawPayload);
          final firstEntry = json['No1'];
          if (firstEntry is Map) {
            _emitUnified('cencEqlist', Map<String, dynamic>.from(firstEntry));
          }
          final publishCencList = onCencEqlistUpdated;
          if (publishCencList != null &&
              rawPayload != _lastPublishedCencEqlist) {
            final items = QuakeEventAdapter.convertWolfxCencEqlist(json);
            if (items.isNotEmpty) {
              publishCencList(items);
              _lastPublishedCencEqlist = rawPayload;
            }
          }
          break;
        case WolfxRoute.jmaList:
          final jmaItems = QuakeEventAdapter.convertWolfxJmaEqlist(json);
          if (jmaItems.isNotEmpty) onJmaEqlistUpdated?.call(jmaItems);
          break;
        case WolfxRoute.tsunami:
          _logRawPayload(type, json, rawPayload);
          emitTsunami(TsunamiMessage.parseWolfxJmaTsunami(json));
          break;
        case WolfxRoute.special:
          _logRawPayload(type, json, rawPayload);
          onJmaSpecialEqUpdated?.call(Map<String, dynamic>.from(json));
          break;
        case WolfxRoute.other:
          _logRawPayload(type, json, rawPayload);
          _emitUnified(type, json);
      }
    } catch (e) {
      print("Wolfx 数据解析异常: $e");
    }
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // 错误处理与重连
  // ═══════════════════════════════════════════════════════════════════════════

  /// 处理连接失败
  ///
  /// 当连接出错或断开时调用。
  /// 如果不是手动关闭，则安排自动重连。
  Future<void> _handleFailure(
    WebSocketChannel? channel,
    int connectionSerial, {
    bool handshakeFailed = false,
  }) async {
    if (!_connection.canFail(connectionSerial)) return;
    if (channel != null && !identical(_channel, channel)) return;

    _connection.claimFailure();
    onStatusChanged?.call(SourceStatus.error);
    final delay = _connection.retry(handshakeFailed: handshakeFailed);

    // 与参考项目一致：3 秒起步，每次增加 1 秒，最大 10 秒。
    print("Wolfx 链路异常，$delay秒后重连 (第${_connection.failures}次)");

    _reconnectTimer?.cancel();
    await _cleanup();
    if (!_isCurrentConnection(connectionSerial)) return;

    _reconnectTimer = Timer(Duration(seconds: delay), () {
      if (!_isCurrentConnection(connectionSerial)) return;
      connect();
    });
  }

  /// 清理资源
  ///
  /// 关闭 WebSocket 连接并释放相关资源。
  Future<void> _cleanup() async {
    _queryTimer?.cancel();
    _queryTimer = null;

    final subscription = _channelSubscription;
    final channel = _channel;
    _channelSubscription = null;
    _channel = null;

    try {
      await subscription?.cancel();
    } catch (_) {}
    try {
      await channel?.sink.close();
    } catch (_) {}
  }

  Future<void> _sendSubscriptionMessages(
    WebSocketChannel channel,
    int connectionSerial,
  ) async {
    final subscriptions = policy.subscriptions;
    for (final message in subscriptions.messages) {
      if (!_isActiveConnection(channel, connectionSerial)) return;
      channel.sink.add(message);
      await Future<void>.delayed(subscriptions.interval);
    }
  }

  /// 断开连接
  ///
  /// 手动断开 WebSocket 连接。
  /// 设置手动关闭标志，避免触发自动重连。
  @override
  void disconnect() {
    if (hostedList != null) _ingress.close();
    if (_loopbackUrls == null) _jmaDetail.stop();
    _owner?.stop();
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    unawaited(_cleanup());
    onStatusChanged?.call(SourceStatus.disconnected);
    print("Wolfx 链路已手动断开");
  }

  /// 通过适配器转换并发射统一事件
  void _emitUnified(String source, Map<String, dynamic> data) {
    final result = QuakeEventAdapter.convert(source, data, 0);
    if (result != null) {
      emitUnified(result);
    }
  }

  /// 释放资源
  ///
  /// 完全清理所有资源，包括定时器和连接。
  @override
  void dispose() {
    disconnect();
    if (_loopbackUrls == null) _jmaDetail.dispose();
    _reconnectTimer?.cancel();
    super.dispose();
  }
}
