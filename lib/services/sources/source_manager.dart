/// 数据源管理器
///
/// 本模块实现了地震数据源的统一管理和协调。
/// 采用单例模式，负责管理所有数据源服务的生命周期和消息分发。
///
/// ## 主要功能
///
/// - **数据源注册**: 统一注册和管理所有数据源服务
/// - **状态监控**: 实时监控各数据源的连接状态
/// - **消息分发**: 接收并分发地震消息到事件总线
/// - **去重处理**: 防止重复消息的传播
///
/// ## 支持的数据源
///
/// - **Wolfx**: 日本气象厅紧急地震速报
/// - **FAN**: 全球地震数据聚合平台
/// - **P2PQuake**: 日本气象厅地震/海啸情报
/// - **NIED**: 日本强震观测网
/// - **S-net**: 日本海底地震观测网
/// - **KMA**: 韩国气象厅地震情报
/// - **USGS**: 美国地质调查局地震目录
///
/// ## 使用示例
///
/// ```dart
/// final manager = SourceManager();
/// manager.registerSource(WolfxService());
/// manager.registerSource(FanService());
/// manager.startAll();
///
/// // 监听状态更新
/// manager.onStatusUpdate.listen((update) {
///   print('${update.sourceName}: ${update.status}');
/// });
/// ```
library;

import 'package:flutter/foundation.dart' show visibleForTesting;
import '../native_background_api_policy.dart';
import 'dart:async';
import 'base_source.dart';
import 'api_json_decoder.dart';
import 'source_admission_portable.dart'
    if (dart.library.js_interop) 'source_admission_web.dart'
    if (dart.library.io) 'source_admission_io.dart';
import '../event_bus.dart';
import '../../models/quake_message.dart';
import '../../models/source_status.dart';
import '../../models/source_credential_info.dart';

/// 数据源状态更新事件
///
/// 当数据源连接状态发生变化时发出此事件。
/// 包含数据源名称和新的连接状态。
class SourceStatusUpdate {
  /// 数据源名称
  ///
  /// 标识状态发生变化的数据源，如 "Wolfx"、"FAN"、"P2P" 等。
  final String sourceName;

  /// 新的连接状态
  ///
  /// 可能的值：
  /// - [SourceStatus.disconnected]: 已断开
  /// - [SourceStatus.connecting]: 连接中
  /// - [SourceStatus.connected]: 已连接
  /// - [SourceStatus.error]: 连接错误
  final SourceStatus status;
  final String? authenticationStatus;
  final SourceCredentialInfo? credentialInfo;

  /// 构造函数
  ///
  /// 参数：
  /// - [sourceName]: 数据源名称
  /// - [status]: 新的连接状态
  SourceStatusUpdate(this.sourceName, this.status,
    {this.authenticationStatus, this.credentialInfo});
}

/// 数据源管理器
///
/// 单例模式实现，统一管理所有地震数据源服务。
///
/// ## 设计模式
///
/// 采用单例模式确保全局只有一个管理器实例，
/// 所有数据源共享同一个管理器，便于统一协调。
///
/// ## 消息流程
///
/// 1. 数据源服务接收原始数据
/// 2. 数据源服务解析并生成 QuakeMessage
/// 3. SourceManager 接收消息并进行去重
/// 4. 通过 QuakeEventBus 发布给订阅者
///
/// ## 去重机制
///
/// 使用时间+坐标组合作为去重键，防止同一地震事件
/// 被多个数据源重复报告。去重记录保留1小时后自动清理。
class SourceManager {
  /// 单例实例
  ///
  /// 全局唯一的 SourceManager 实例。
  static final SourceManager _instance = SourceManager._internal();

  /// 工厂构造函数
  ///
  /// 返回单例实例，确保全局只有一个管理器。
  factory SourceManager() => _instance;

  /// 私有构造函数
  ///
  /// 内部构造函数，防止外部直接创建实例。
  SourceManager._internal();

  /// 已注册的数据源列表
  ///
  /// 存储所有已注册的数据源服务实例。
  final List<BaseSourceService> _sources = [];

  // Reconnects keep the same admission history until reset().
  SourceAdmission? _admission;

  /// 状态更新流控制器
  ///
  /// 广播模式，允许多个监听者同时订阅状态更新。
  final _statusController = StreamController<SourceStatusUpdate>.broadcast();
  final _eventController = StreamController<QuakeMessage>.broadcast();

  /// 状态更新事件流
  ///
  /// 订阅此流可实时获取各数据源的连接状态变化。
  ///
  /// ## 使用示例
  ///
  /// ```dart
  /// manager.onStatusUpdate.listen((update) {
  ///   if (update.status == SourceStatus.error) {
  ///     print('${update.sourceName} 连接失败');
  ///   }
  /// });
  /// ```
  Stream<SourceStatusUpdate> get onStatusUpdate => _statusController.stream;

  /// 经过去重后的原始统一入口消息，用于 Android 前台服务跨 isolate 转发。
  Stream<QuakeMessage> get onQuakeEvent => _eventController.stream;

  final List<StreamSubscription<QuakeMessage>> _sourceSubscriptions = [];
  bool _started = false;
  bool _nativeSourceStart = false;
  NativeBackgroundStartClock? _nativeStartClock;
  final _nativeStartTokens = <BaseSourceService, int>{};
  final _nativeStartSources = <int, BaseSourceService>{};
  int _nativeStartNextToken = 0;
  bool get isStarted => _started;
  int _startGeneration = 0;
  final Map<BaseSourceService, Timer> _startTimers = {};
  final Set<BaseSourceService> _startedSources = {};
  final Set<String> _disabledSourceNames = {};

  /// 注册数据源服务
  ///
  /// 将数据源服务添加到管理器中进行统一管理。
  /// 注册后会自动绑定状态变化回调。
  ///
  /// 参数：
  /// - [source]: 要注册的数据源服务实例
  ///
  /// ## 使用示例
  ///
  /// ```dart
  /// manager.registerSource(WolfxService());
  /// manager.registerSource(FanService());
  /// ```
  void registerSource(BaseSourceService source) {
    _sources.add(source);
    source.onStatusChanged = (status) {
      if (!_sources.contains(source)) return;
      _statusController.add(SourceStatusUpdate(source.name, status,
        authenticationStatus: source.authenticationStatus,
        credentialInfo: source.credentialInfo));
    };
  }

  void setSourceEnabled(String sourceName, bool enabled) {
    if (isSourceEnabled(sourceName) == enabled) return;
    BaseSourceService? source;
    for (final item in _sources) {
      if (item.name == sourceName) {
        source = item;
        break;
      }
    }
    if (enabled) {
      _disabledSourceNames.remove(sourceName);
      if (_started && source != null) _startSource(source, _startGeneration);
    } else {
      _disabledSourceNames.add(sourceName);
      _cancelStart(source);
      _startedSources.remove(source);
      source?.disconnect();
    }
  }

  bool isSourceEnabled(String sourceName) {
    return !_disabledSourceNames.contains(sourceName);
  }

  /// 启动所有数据源
  ///
  /// 遍历所有已注册的数据源，依次建立连接并开始监听消息。
  /// 每个数据源的消息事件都会被转发到 [_handleIncomingEvent] 处理。
  ///
  /// ## 启动流程
  ///
  /// 1. 调用数据源的 connect() 方法建立连接
  /// 2. 订阅数据源的 onEvent 流接收消息
  /// 3. 消息经过去重后发布到事件总线
  /// 4. 采用 80ms 错峰握手，避免 6 个 WSS/TLS 连接同时发起造成 CPU 瞬时飙升
  void startAll({
    Duration stagger = const Duration(milliseconds: 80),
    @visibleForTesting bool? useNativeStart,
  }) {
    if (_started) return;
    _started = true;
    _nativeSourceStart = useNativeStart ?? nativeBackgroundReloadSupported;
    final generation = ++_startGeneration;
    var delayIndex = 0;
    for (var source in _sources) {
      _sourceSubscriptions.add(source.onEvent.listen(_handleIncomingEvent));
      final automatic = source.autoStart;
      final enabled = automatic && isSourceEnabled(source.name);
      final action = _nativeSourceStart
          ? nativeBackgroundStartStep(
              (automatic ? 1 : 0) | (enabled ? 2 : 0),
              delayIndex,
              stagger == Duration.zero,
            )
          : !enabled
              ? 0
              : delayIndex == 0 || stagger == Duration.zero ? 1 : 2;
      switch (action) {
        case 0:
          continue;
        case 1:
          _startSource(source, generation);
        case 2:
          final delayMs = _nativeSourceStart
              ? nativeBackgroundStartDelay(delayIndex, stagger.inMilliseconds)
              : delayIndex * stagger.inMilliseconds;
          if (_nativeSourceStart) {
            if (_started && generation == _startGeneration) {
              _scheduleNativeSourceStart(source, generation, delayMs);
            }
          } else {
            _startTimers[source] = Timer(Duration(milliseconds: delayMs), () {
              _startTimers.remove(source);
              _startSource(source, generation);
            });
          }
        default:
          throw StateError('Invalid native background source startup action');
      }
      delayIndex++;
    }
  }

  void _scheduleNativeSourceStart(
    BaseSourceService source, int generation, int delayMs,
  ) {
    _cancelStart(source);
    final clock = _nativeStartClock ??= NativeBackgroundStartClock((token) {
      if (generation != _startGeneration) return;
      final due = _nativeStartSources.remove(token);
      if (due == null) return;
      _nativeStartTokens.remove(due);
      _startSource(due, generation);
    });
    final token = ++_nativeStartNextToken;
    _nativeStartTokens[source] = token;
    _nativeStartSources[token] = source;
    try {
      clock.schedule(token, delayMs);
    } catch (_) {
      _nativeStartTokens.remove(source);
      _nativeStartSources.remove(token);
      rethrow;
    }
  }

  void _cancelStart(BaseSourceService? source) {
    if (source == null) return;
    _startTimers.remove(source)?.cancel();
    final token = _nativeStartTokens.remove(source);
    if (token != null) {
      _nativeStartSources.remove(token);
      _nativeStartClock?.cancel(token);
    }
  }

  void _startSource(BaseSourceService source, int generation) {
    if (_nativeSourceStart) {
      final facts = (_started ? 1 : 0) |
          (generation == _startGeneration ? 2 : 0) |
          (_sources.contains(source) ? 4 : 0) |
          (isSourceEnabled(source.name) ? 8 : 0) |
          (!_startedSources.contains(source) ? 16 : 0);
      if (!nativeBackgroundStartAdmit(facts)) return;
      _startedSources.add(source);
    } else if (!_started || generation != _startGeneration ||
        !_sources.contains(source) || !isSourceEnabled(source.name) ||
        !_startedSources.add(source)) {
      return;
    }
    _cancelStart(source);
    source.connect();
  }

  void stopAll() {
    ++_startGeneration;
    for (final timer in _startTimers.values) { timer.cancel(); }
    _startTimers.clear();
    _nativeStartTokens.clear();
    _nativeStartSources.clear();
    _nativeStartClock?.close();
    _nativeStartClock = null;
    _startedSources.clear();
    if (!_started) return;
    _started = false;
    for (final source in _sources) {
      source.disconnect();
    }
    for (final subscription in _sourceSubscriptions) {
      subscription.cancel();
    }
    _sourceSubscriptions.clear();
    disposeApiJsonResources();
  }

  /// 清空当前 isolate 的源实例，供 Android 前台服务重载设置时使用。
  void reset() {
    stopAll();
    _sources.clear();
    _disabledSourceNames.clear();
    _admission?.close();
    _admission = null;
  }

  /// 获取指定类型的数据源实例
  ///
  /// 从已注册的数据源中查找并返回指定类型的实例。
  /// 用于需要直接访问特定数据源的场景。
  ///
  /// 参数：
  /// - [T]: 数据源服务的类型
  ///
  /// 返回：
  /// - 找到的数据源实例，如果不存在则返回 null
  ///
  /// ## 使用示例
  ///
  /// ```dart
  /// final nied = manager.getSource<NiedMonitor>();
  /// if (nied != null) {
  ///   print('NIED 当前状态: ${nied.currentStatus}');
  /// }
  /// ```
  T? getSource<T extends BaseSourceService>() {
    for (final source in _sources) {
      if (source is T) return source;
    }
    return null;
  }

  List<T> getSources<T extends BaseSourceService>() => [
    for (final source in _sources)
      if (source is T) source,
  ];

  /// 实时预警按信源、事件 ID、报次去重，两个出口共用一次判定。
  void _handleIncomingEvent(QuakeMessage event) {
    final admission = _admission ??= openSourceAdmission();
    if (!admission.accept(event)) return;
    QuakeEventBus().publish(event);
    _eventController.add(event);
  }
}
