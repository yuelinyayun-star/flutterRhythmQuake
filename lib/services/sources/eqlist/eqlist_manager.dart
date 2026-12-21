import 'dart:async';
import 'package:flutter/foundation.dart';
import '../../../core/utils/quake_time.dart';
import '../../web_catalogue_projection_stub.dart'
    if (dart.library.js_interop) '../../web_catalogue_projection_web.dart';
import '../../../core/utils/catalog_event_identity.dart';
import '../../../core/utils/information_report_order.dart';
import '../../../models/quake_message.dart';
import '../../../models/whews_catalog.dart';
import 'jma_eqlist_service.dart';
import 'cenc_eqlist_service.dart';
import 'cwa_eqlist_service.dart';
import '../cenc_cmt_service.dart';
import '../usgs_cmt_service.dart';
import '../jma_cmt_service.dart';
import '../fnet_cmt_service.dart';
import '../hinet_aqua_cmt_service.dart';
import '../usgs_eqlist_service.dart';
import '../emsc_eqlist_service.dart';

/// 地震列表管理器
///
/// 该类统一管理多个数据源的地震列表。
/// 聚合JMA、CENC、USGS、FSSN、KMA、CWA等数据源。
///
/// 主要功能：
/// - 管理多个地震列表服务
/// - 聚合各数据源的地震列表
/// - 提供统一的列表访问接口
/// - 列表更新回调通知
///
/// 数据源说明：
/// - JMA: 日本气象厅，通过HTTP轮询获取
/// - CENC: 中国地震台网中心，通过FAN推送+Wolfx WS获取，HTTP轮询作为备用
/// - USGS: 美国地质调查局，通过HTTP轮询获取
/// - EMSC: 欧洲地中海地震中心，通过官方 WebSocket 推送，连接时补取历史
/// - FSSN: 中国地震速报，通过FAN推送获取（列表订阅+实时推送）
/// - KMA: 韩国气象厅，通过FAN实时推送获取
/// - CWA: 台湾中央气象署，通过ExpTech v2 HTTP轮询获取，FAN推送作为备用
class EqlistManager {
  static final EqlistManager _instance = EqlistManager._internal();
  factory EqlistManager() => _instance;
  EqlistManager._internal()
    : fnetCmt = FnetCmtService(),
      hinetAquaCmt = HinetAquaCmtService();
  @visibleForTesting
  EqlistManager.forFnetHostTest({
    required this.fnetCmt,
    required this.hinetAquaCmt,
  });

  /// JMA地震列表服务
  final JmaEqlistService jma = JmaEqlistService();

  /// CENC地震列表服务
  final CencEqlistService cenc = CencEqlistService();

  /// CWA地震列表服务
  final CwaEqlistService cwa = CwaEqlistService();

  /// USGS地震列表服务
  final UsgsEqlistService usgs = UsgsEqlistService();

  /// EMSC地震列表服务
  final EmscEqlistService emsc = EmscEqlistService();

  /// CENC 震源机制解（CMT）服务
  final CencCmtService cencCmt = CencCmtService();

  /// USGS 震源机制解（CMT）服务
  final UsgsCmtService usgsCmt = UsgsCmtService();

  /// JMA 震源机制解（CMT）服务
  final JmaCmtService jmaCmt = JmaCmtService();

  /// F-net 震源机制解（CMT）服务
  final FnetCmtService fnetCmt;

  /// Hi-net AQUA 震源机制解（CMT）服务
  final HinetAquaCmtService hinetAquaCmt;

  /// JMA地震列表缓存
  final List<QuakeMessage> _jmaList = [];

  /// CENC地震列表缓存
  final List<QuakeMessage> _cencList = [];

  /// USGS地震列表缓存
  final List<QuakeMessage> _usgsList = [];

  /// FSSN地震列表缓存
  final List<QuakeMessage> _fssnList = [];

  /// KMA地震列表缓存
  final List<QuakeMessage> _kmaList = [];

  /// CWA地震列表缓存
  final List<QuakeMessage> _cwaList = [];

  /// EMSC地震列表缓存
  final List<QuakeMessage> _emscList = [];
  final Map<String, List<QuakeMessage>> _whewsCatalogLists = {};
  final Map<String, Map<String, String>> _catalogIdAliases = {};

  /// CENC CMT 震源机制解缓存
  final List<QuakeMessage> _cencCmtList = [];

  final List<QuakeMessage> _fssnCmtList = [];

  /// USGS CMT 震源机制解缓存
  final List<QuakeMessage> _usgsCmtList = [];

  /// JMA CMT 震源机制解缓存
  final List<QuakeMessage> _jmaCmtList = [];

  /// F-net CMT 震源机制解缓存
  final List<QuakeMessage> _fnetCmtList = [];

  /// Hi-net AQUA CMT 震源机制解缓存
  final List<QuakeMessage> _hinetAquaCmtList = [];

  /// 获取JMA列表（只读）
  List<QuakeMessage> get jmaList => List.unmodifiable(_jmaList);

  /// 获取CENC列表（只读）
  List<QuakeMessage> get cencList => List.unmodifiable(_cencList);

  /// 获取USGS列表（只读）
  List<QuakeMessage> get usgsList => List.unmodifiable(_usgsList);

  /// 获取FSSN列表（只读）
  List<QuakeMessage> get fssnList => List.unmodifiable(_fssnList);

  /// 获取KMA列表（只读）
  List<QuakeMessage> get kmaList => List.unmodifiable(_kmaList);

  /// 获取CWA列表（只读）
  List<QuakeMessage> get cwaList => List.unmodifiable(_cwaList);

  /// 获取EMSC列表（只读）
  List<QuakeMessage> get emscList => List.unmodifiable(_emscList);

  /// 获取 CENC CMT 列表（只读）
  List<QuakeMessage> get cencCmtList => List.unmodifiable(_cencCmtList);

  /// 获取 USGS CMT 列表（只读）
  List<QuakeMessage> get usgsCmtList => List.unmodifiable(_usgsCmtList);

  /// 获取 JMA CMT 列表（只读）
  List<QuakeMessage> get jmaCmtList => List.unmodifiable(_jmaCmtList);

  /// 获取 F-net CMT 列表（只读）
  List<QuakeMessage> get fnetCmtList => List.unmodifiable(_fnetCmtList);

  /// 获取 Hi-net AQUA CMT 列表（只读）
  List<QuakeMessage> get hinetAquaCmtList =>
      List.unmodifiable(_hinetAquaCmtList);

  /// 任意列表更新时的回调
  void Function()? onAnyUpdated;

  /// For each summary, the reported map payload index selected by Rust.
  List<int?> Function(List<QuakeMessage> summaries, List<QuakeMessage> reports)?
      onJmaObservedMapBindings;
  /// Native policy returns references to the original rows for UI binding.
  ({List<QuakeMessage> rows, int notifications}) Function(
    String bucket, List<QuakeMessage> current, QuakeMessage incoming, bool replayOnly
  )? onBucketUpsert;
  Future<({List<QuakeMessage> rows,int notifications})> Function(
    String bucket,List<QuakeMessage> current,QuakeMessage incoming,bool replayOnly
  )? onBucketUpsertAsync;
  final _bucketBindings=<String,Future<void>>{};

  Future<void> waitForBucketBindings() async {
    while(_bucketBindings.isNotEmpty){await Future.wait(List.of(_bucketBindings.values));}
  }

  void _queueBucketBinding(String bucket,List<QuakeMessage> list,QuakeMessage incoming,bool replayOnly) {
    final policy=onBucketUpsertAsync!;
    final previous=_bucketBindings[bucket]??Future<void>.value();
    late final Future<void> task;
    task=previous.then((_) async {
      while(identical(policy,onBucketUpsertAsync)){
        final before=List<QuakeMessage>.of(list);
        final result=await policy(bucket,before,incoming,replayOnly);
        if(!identical(policy,onBucketUpsertAsync)){return;}
        // A source snapshot can replace the bound rows while the native task
        // runs. Submit that newer UI snapshot before applying its index plan.
        if(!listEquals(list,before)){continue;}
        list..clear()..addAll(result.rows);
        for(var i=0;i<result.notifications;i++){onAnyUpdated?.call();}
        return;
      }
    }).catchError((Object error,StackTrace stack){
      if(identical(policy,onBucketUpsertAsync)){
        FlutterError.reportError(FlutterErrorDetails(exception:error,stack:stack,library:'native unified catalog binding'));
      }
    }).whenComplete((){if(identical(_bucketBindings[bucket],task)){_bucketBindings.remove(bucket);}});
    _bucketBindings[bucket]=task;
  }

  /// USGS 官方源最新事件回调，用于进入统一 UI。
  void Function(Map<String, dynamic>)? onUsgsCurrentUpdated;

  /// EMSC 官方源最新事件回调，用于进入统一 UI。
  void Function(Map<String, dynamic>)? onEmscCurrentUpdated;

  /// CWA 官方源最新事件回调，用于进入统一 UI。
  void Function(Map<String, dynamic>)? onCwaCurrentUpdated;
  void Function(bool connected)? onHttpStatusChanged;
  void Function(bool connected)? onEmscStatusChanged;
  void Function(bool connected)? onCmtStatusChanged;

  final Map<String, bool> _httpStatusByService = <String, bool>{};
  final Map<String, bool> _cmtStatusByService = <String, bool>{};
  bool _running = false;

  void _setHttpServiceStatus(String name, bool connected) {
    _httpStatusByService[name] = connected;
    final anyConnected = _httpStatusByService.values.any((state) => state);
    onHttpStatusChanged?.call(anyConnected);
  }

  void _setCmtServiceStatus(String name, bool connected) {
    _cmtStatusByService[name] = connected;
    final anyConnected = _cmtStatusByService.values.any((state) => state);
    onCmtStatusChanged?.call(anyConnected);
  }

  /// 启动官方列表服务
  ///
  /// JMA、USGS、CWA通过HTTP轮询获取数据，EMSC通过官方WS推送
  /// CENC、FSSN、KMA通过FAN推送获取数据
  void start({
    bool jmaHttpEnabled = true,
    bool cencHttpEnabled = true,
    bool usgsHttpEnabled = true,
    bool emscWsEnabled = true,
    bool cwaHttpEnabled = true,
    bool cencCmtEnabled = true,
    bool usgsCmtEnabled = true,
    bool jmaCmtEnabled = true,
    bool fnetCmtEnabled = true,
    bool hinetAquaCmtEnabled = true,
  }) {
    if (_running) return;
    _running = true;
    _httpStatusByService
      ..clear()
      ..addAll({'JMA': false, 'CENC': false, 'USGS': false, 'CWA': false});
    _cmtStatusByService
      ..clear()
      ..addAll({
        'CENC_CMT': false,
        'USGS_CMT': false,
        'JMA_CMT': false,
        'FNET_CMT': false,
        'HINET_AQUA_CMT': false,
      });
    onHttpStatusChanged?.call(false);
    onCmtStatusChanged?.call(false);
    if (jmaHttpEnabled) {
      jma.onStatusChanged = (connected) =>
          _setHttpServiceStatus('JMA', connected);
    }
    if (cencHttpEnabled) {
      cenc.onStatusChanged = (connected) =>
          _setHttpServiceStatus('CENC', connected);
    }
    if (usgsHttpEnabled) {
      usgs.onStatusChanged = (connected) =>
          _setHttpServiceStatus('USGS', connected);
    }
    if (emscWsEnabled) {
      emsc.onStatusChanged = (connected) =>
          onEmscStatusChanged?.call(connected);
    }
    if (cwaHttpEnabled) {
      cwa.onStatusChanged = (connected) =>
          _setHttpServiceStatus('CWA', connected);
    }
    cencCmt.onStatusChanged = (connected) =>
        _setCmtServiceStatus('CENC_CMT', connected);
    usgsCmt.onStatusChanged = (connected) =>
        _setCmtServiceStatus('USGS_CMT', connected);
    jmaCmt.onStatusChanged = (connected) =>
        _setCmtServiceStatus('JMA_CMT', connected);
    fnetCmt.onStatusChanged = (connected) =>
        _setCmtServiceStatus('FNET_CMT', connected);
    hinetAquaCmt.onStatusChanged = (connected) =>
        _setCmtServiceStatus('HINET_AQUA_CMT', connected);
    jma.onListUpdated = (items) {
      _jmaList
        ..clear()
        ..addAll(items);
      _trim(_jmaList);
      onAnyUpdated?.call();
    };
    cenc.onListUpdated = (items) {
      _cencList
        ..clear()
        ..addAll(items);
      _trim(_cencList);
      onAnyUpdated?.call();
    };
    cwa.onListUpdated = (items) {
      mergeCwaList(items, externalUpdate: false);
    };
    usgs.onListUpdated = (items) {
      _usgsList
        ..clear()
        ..addAll(items);
      _trim(_usgsList);
      onAnyUpdated?.call();
    };
    usgs.onCurrentUpdated = (data) => onUsgsCurrentUpdated?.call(data);
    emsc.onCurrentUpdated = (data) => onEmscCurrentUpdated?.call(data);
    cwa.onCurrentUpdated = (data) => onCwaCurrentUpdated?.call(data);
    emsc.onListUpdated = (items) {
      _emscList
        ..clear()
        ..addAll(items);
      _trim(_emscList);
      onAnyUpdated?.call();
    };
    if (jmaHttpEnabled) jma.start();
    if (cencHttpEnabled) cenc.start();
    if (usgsHttpEnabled) usgs.start();
    if (emscWsEnabled) emsc.start();
    if (cwaHttpEnabled) cwa.start();
    if (cencCmtEnabled) cencCmt.startHosted();
    if (usgsCmtEnabled) usgsCmt.start();
    if (jmaCmtEnabled) jmaCmt.start();
    if (fnetCmtEnabled) fnetCmt.startHosted();
    if (hinetAquaCmtEnabled) hinetAquaCmt.startHosted();
    debugPrint(
      'EqlistManager: JMA+USGS+CWA HTTP poll, EMSC official WS, CENC+FSSN+KMA via FAN push, CENC CMT + USGS CMT + JMA CMT + F-net CMT + Hi-net AQUA CMT via HTTP poll',
    );
  }

  /// 停止所有官方列表服务
  void stop() {
    if (!_running) return;
    _running = false;
    _httpStatusByService.clear();
    _cmtStatusByService.clear();
    onHttpStatusChanged?.call(false);
    onCmtStatusChanged?.call(false);
    jma.stop();
    cenc.stop();
    usgs.stop();
    usgs.onCurrentUpdated = null;
    emsc.stop();
    emsc.onCurrentUpdated = null;
    cwa.stop();
    cwa.onCurrentUpdated = null;
    cencCmt.stop();
    usgsCmt.stop();
    jmaCmt.stop();
    fnetCmt.stop();
    hinetAquaCmt.stop();
    jma.onStatusChanged = null;
    cenc.onStatusChanged = null;
    usgs.onStatusChanged = null;
    emsc.onStatusChanged = null;
    cwa.onStatusChanged = null;
    cencCmt.onStatusChanged = null;
    usgsCmt.onStatusChanged = null;
    jmaCmt.onStatusChanged = null;
    fnetCmt.onStatusChanged = null;
    hinetAquaCmt.onStatusChanged = null;
  }

  /// Android 前台服务关闭后恢复主 isolate 的官方列表连接。
  void startOfficialServices() {
    if (!_running) return;
    jma.onStatusChanged = (connected) =>
        _setHttpServiceStatus('JMA', connected);
    usgs.onStatusChanged = (connected) =>
        _setHttpServiceStatus('USGS', connected);
    emsc.onStatusChanged = (connected) => onEmscStatusChanged?.call(connected);
    cwa.onStatusChanged = (connected) =>
        _setHttpServiceStatus('CWA', connected);
    cenc.onStatusChanged = (connected) =>
        _setHttpServiceStatus('CENC', connected);
    jma.start();
    usgs.start();
    emsc.start();
    cwa.start();
    cenc.start();
  }

  /// 启动主 isolate 的 CMT 轮询。
  ///
  /// Android 前台服务停止后由设置页按现有开关恢复，避免主 isolate
  /// 与前台服务同时请求同一组 CMT 端点。
  void startCmtServices({
    bool cencCmtEnabled = true,
    bool usgsCmtEnabled = true,
    bool jmaCmtEnabled = true,
    bool fnetCmtEnabled = true,
    bool hinetAquaCmtEnabled = true,
  }) {
    if (!_running) return;
    if (cencCmtEnabled) cencCmt.startHosted();
    if (usgsCmtEnabled) usgsCmt.start();
    if (jmaCmtEnabled) jmaCmt.start();
    if (fnetCmtEnabled) fnetCmt.startHosted();
    if (hinetAquaCmtEnabled) hinetAquaCmt.startHosted();
  }

  /// 停止主 isolate 的 CMT 轮询并清除首次加载状态。
  void stopCmtServices() {
    if (!_running) return;
    cencCmt.stop();
    usgsCmt.stop();
    jmaCmt.stop();
    fnetCmt.stop();
    hinetAquaCmt.stop();
  }

  /// Android 前台服务接管官方列表时停止主 isolate 的重复连接。
  void stopOfficialServices() {
    if (!_running) return;
    jma.stop();
    usgs.stop();
    emsc.stop();
    cwa.stop();
    cenc.stop();
    _setHttpServiceStatus('USGS', false);
    _setHttpServiceStatus('JMA', false);
    _setHttpServiceStatus('CWA', false);
    _setHttpServiceStatus('CENC', false);
  }

  /// 更新FSSN列表
  ///
  /// 由FanService推送触发
  void updateFssnList(List<QuakeMessage> items) {
    _fssnList
      ..clear()
      ..addAll(items);
    _trim(_fssnList);
    onAnyUpdated?.call();
  }

  /// Independent FSSN CMT catalogue; retain tensor and nodal-plane fields.
  void updateFssnCmtList(List<QuakeMessage> items) {
    _fssnCmtList
      ..clear()
      ..addAll(items);
    _trim(_fssnCmtList);
    onAnyUpdated?.call();
  }

  /// 更新KMA列表
  ///
  /// 由FanService推送触发
  void updateKmaList(List<QuakeMessage> items) {
    _kmaList
      ..clear()
      ..addAll(items);
    _trim(_kmaList);
    onAnyUpdated?.call();
  }

  /// 显式替换 CWA 整桶；信源快照使用 [mergeCwaList] 保留跨通道记录。
  void updateCwaList(List<QuakeMessage> items) {
    cwa.noteExternalUpdate();
    _cwaList
      ..clear()
      ..addAll(items);
    _trim(_cwaList);
    onAnyUpdated?.call();
  }

  /// Merge transport snapshots into the same CWA catalogue. A shorter HTTP
  /// response must not discard the remaining reports delivered by Jian/FAN.
  void mergeCwaList(List<QuakeMessage> items, {bool externalUpdate = true}) {
    if (externalUpdate) cwa.noteExternalUpdate();
    for (final item in items) {
      upsertBucketItem(
        'cwaEqlist',
        item,
        replayOnly: true,
        noteExternalUpdate: false,
      );
    }
  }

  /// 更新CENC列表
  ///
  /// 由FanService推送触发
  void updateCencList(List<QuakeMessage> items) {
    cenc.noteExternalUpdate();
    _cencList
      ..clear()
      ..addAll(items);
    _trim(_cencList);
    onAnyUpdated?.call();
  }

  void updateJmaList(List<QuakeMessage> items) {
    jma.noteExternalUpdate();
    final rows = List<QuakeMessage>.of(items);
    _trim(rows);
    // A summary refresh owns the rows and their ordering. Its arrival must not
    // discard the observed regions already received for the same event.
    final summaryIndices = [
      for (var index = 0; index < rows.length; index++)
        if (rows[index].isInfoEvent &&
            !rows[index].isCanceled &&
            rows[index].informationMap == null &&
            _isJmaHistorySource(rows[index].source))
          index,
    ];
    if (summaryIndices.isNotEmpty) {
      final reports = _jmaList.where((row) {
        final data = row.informationMap;
        return row.isInfoEvent &&
            !row.isCanceled &&
            _isJmaHistorySource(row.source) &&
            data != null &&
            data.lpgm == null &&
            data.warnArea.isNotEmpty;
      }).toList(growable: false);
      if (reports.isNotEmpty) {
        final summaries = [for (final index in summaryIndices) rows[index]];
        final nativeBindings = onJmaObservedMapBindings?.call(summaries, reports);
        final bindings = nativeBindings ??
            (WebCatalogueProjection.enabled
                ? WebCatalogueProjection.attempt('observed JMA map', () {
                    final result = WebCatalogueProjection.observed(summaries, reports);
                    if (result.length != summaries.length ||
                        result.any((i) => i != null && (i < 0 || i >= reports.length))) {
                      throw const FormatException('Invalid Rust JMA map binding');
                    }
                    return result;
                  })
                : [
                    for (final summary in summaries)
                      _portableJmaObservedMapIndex(summary, reports),
                  ]);
        if (bindings == null) return;
        for (var index = 0; index < summaryIndices.length; index++) {
          final reportIndex = bindings[index];
          if (reportIndex == null) continue;
          final rowIndex = summaryIndices[index];
          rows[rowIndex] = rows[rowIndex].copyWith(
            informationMap: reports[reportIndex].informationMap,
          );
        }
      }
    }
    _jmaList
      ..clear()
      ..addAll(rows);
    onAnyUpdated?.call();
  }

  int? _portableJmaObservedMapIndex(
    QuakeMessage summary,
    List<QuakeMessage> reports,
  ) {
    final id = summary.eventId;
    if (id.isNotEmpty) {
      final exact = reports.indexWhere((report) => report.eventId == id);
      if (exact >= 0) return exact;
    }
    final officialId = RegExp(r'^[0-9]{14}$');
    final summaryHasOfficialId = officialId.hasMatch(id);
    int second(QuakeMessage row) =>
        _toComparableUtc(row).millisecondsSinceEpoch ~/
        Duration.millisecondsPerSecond;
    final origin = second(summary);
    int? match;
    for (final (index, report) in reports.indexed) {
      if ((summaryHasOfficialId && officialId.hasMatch(report.eventId)) ||
          origin != second(report) ||
          summary.location.isEmpty ||
          summary.location != report.location ||
          !summary.latitude.isFinite ||
          !summary.longitude.isFinite ||
          !summary.magnitude.isFinite ||
          !summary.depth.isFinite ||
          summary.latitude != report.latitude ||
          summary.longitude != report.longitude ||
          summary.magnitude != report.magnitude ||
          summary.depth != report.depth) {
        continue;
      }
      if (match != null) return null;
      match = index;
    }
    return match;
  }

  /// 更新USGS列表
  ///
  /// 由HTTP轮询触发
  void updateUsgsList(List<QuakeMessage> items) {
    _usgsList
      ..clear()
      ..addAll(items);
    _trim(_usgsList);
    onAnyUpdated?.call();
  }

  /// 更新EMSC列表
  ///
  /// 由HTTP轮询触发
  void updateEmscList(List<QuakeMessage> items) {
    _emscList
      ..clear()
      ..addAll(items);
    _trim(_emscList);
    onAnyUpdated?.call();
  }

  /// 添加单个FSSN条目
  void addFssnItem(QuakeMessage e) {
    _fssnList.insert(0, e);
    _trim(_fssnList);
    onAnyUpdated?.call();
  }

  /// 添加单个KMA条目
  void addKmaItem(QuakeMessage e) {
    _kmaList.insert(0, e);
    _trim(_kmaList);
    onAnyUpdated?.call();
  }

  /// 添加单个CWA条目
  void addCwaItem(QuakeMessage e) {
    upsertBucketItem('cwaEqlist', e);
  }

  /// 添加单个CENC条目
  void addCencItem(QuakeMessage e) {
    cenc.noteExternalUpdate();
    _cencList.insert(0, e);
    _trim(_cencList);
    onAnyUpdated?.call();
  }

  void upsertBucketItem(
    String bucket,
    QuakeMessage e, {
    bool replayOnly = false,
    bool noteExternalUpdate = true,
  }) {
    if (bucket == 'jmaEqlist') {
      jma.noteExternalUpdate();
    } else if (bucket == 'cencEqlist') {
      cenc.noteExternalUpdate();
    } else if (bucket == 'cwaEqlist' && noteExternalUpdate) {
      cwa.noteExternalUpdate();
    }
    final list = switch (bucket) {
      'jmaEqlist' => _jmaList,
      'cencEqlist' => _cencList,
      'usgsEqlist' => _usgsList,
      'fssnEqlist' => _fssnList,
      'kmaEqlist' => _kmaList,
      'cwaEqlist' => _cwaList,
      'emscEqlist' => _emscList,
      'cencCmt' => _cencCmtList,
      'fssnCmt' => _fssnCmtList,
      'usgsCmt' => _usgsCmtList,
      'jmaCmt' => _jmaCmtList,
      'fnetCmt' => _fnetCmtList,
      'hinetAquaCmt' => _hinetAquaCmtList,
      _ =>
        unifiedCatalogSources.containsKey(bucket)
            ? _whewsCatalogLists.putIfAbsent(bucket, () => [])
            : null,
    };
    if (list == null) return;
    if(onBucketUpsertAsync!=null){_queueBucketBinding(bucket,list,e,replayOnly);return;}
    final nativePolicy = onBucketUpsert;
    if (nativePolicy != null) {
      final result = nativePolicy(bucket, list, e, replayOnly);
      list..clear()..addAll(result.rows);
      for (var i = 0; i < result.notifications; i++) {
        onAnyUpdated?.call();
      }
      return;
    }

    if (WebCatalogueProjection.enabled) {
      if (!WebCatalogueProjection.ready()) return;
      final aliases =
          bucket == 'cencEqlist' || internationalCatalogSource(bucket) != null
              ? _catalogIdAliases.putIfAbsent(bucket, () => {})
              : null;
      final agency = unifiedCatalogSources[bucket] ??
          switch (bucket) {
            'usgsEqlist' => QuakeSourceType.usgs,
            'cwaEqlist' => QuakeSourceType.cwa,
            'emscEqlist' => QuakeSourceType.emsc,
            'kmaEqlist' => QuakeSourceType.kma_eq,
            _ => null,
          };
      final plan = WebCatalogueProjection.attempt('bucket upsert', () =>
          WebCatalogueProjection.upsert(
            bucket, list, e, replayOnly, aliases,
            unifiedCatalogSources.containsKey(bucket), agency,
          ));
      if (plan == null) return;
      // Replay both legacy notifications. The first observer sees the pruned
      // old bucket; it never sees the incoming replacement early.
      if (plan.pruned case final pruned?) {
        list..clear()..addAll(pruned);
        onAnyUpdated?.call();
      }
      if (aliases != null) {
        aliases..clear()..addAll(plan.aliases);
      }
      if (plan.updated case final updated?) {
        list..clear()..addAll(updated);
        onAnyUpdated?.call();
      }
      return;
    }
    final aliases =
        bucket == 'cencEqlist' || internationalCatalogSource(bucket) != null
        ? _catalogIdAliases.putIfAbsent(bucket, () => {})
        : null;
    String identity(QuakeMessage item) {
      final id = catalogEventId(bucket, item.eventId);
      return aliases?[id] ?? id;
    }

    final ambiguousCencPrecision =
        bucket == 'cencEqlist' &&
        list
                .where(
                  (item) =>
                      catalogEventId(bucket, item.eventId) !=
                          catalogEventId(bucket, e.eventId) &&
                      compareCencHistoryOriginPrecision(item, e) != null,
                )
                .map((item) => catalogEventId(bucket, item.eventId))
                .toSet()
                .length >
            1;
    bool sameEvent(QuakeMessage item) =>
        item.eventId == e.eventId ||
        (aliases != null &&
            identity(item).isNotEmpty &&
            identity(item) == identity(e)) ||
        (sameCatalogHistoryEvent(bucket, item, e) &&
            (!ambiguousCencPrecision ||
                compareCencHistoryOriginPrecision(item, e) == null)) ||
        (bucket == 'jmaEqlist' && _sameJmaHistoryEvent(item, e));
    var oldIndex = list.indexWhere(sameEvent);
    if ((bucket == 'earlyEst' ||
            bucket == 'cencEqlist' ||
            bucket == 'cwaEqlist') &&
        oldIndex >= 0) {
      // Existing rows may predate cross-transport ID normalization. Compare
      // every matching report before accepting or rejecting the incoming one.
      for (var index = oldIndex + 1; index < list.length; index++) {
        if (!sameEvent(list[index])) continue;
        final old = list[oldIndex];
        final candidate = list[index];
        final order = bucket == 'cencEqlist'
            ? compareCencHistoryOriginPrecision(old, candidate)
            : compareInformationReportOrder(
                currentNumber: informationReportNumber(old.reportNumText),
                incomingNumber: informationReportNumber(
                  candidate.reportNumText,
                ),
                currentTime: old.reportTime == null
                    ? null
                    : QuakeTime.eventInstantUtc(old, value: old.reportTime),
                incomingTime: candidate.reportTime == null
                    ? null
                    : QuakeTime.eventInstantUtc(
                        candidate,
                        value: candidate.reportTime,
                      ),
              );
        if (order == 1) {
          oldIndex = index;
        }
      }
      final retained = list[oldIndex];
      final length = list.length;
      list.removeWhere((item) => !identical(item, retained) && sameEvent(item));
      oldIndex = list.indexOf(retained);
      if (length != list.length) onAnyUpdated?.call();
    }
    if (oldIndex >= 0) {
      final old = list[oldIndex];
      const reviewed = {'reviewed', 'formal', '正式测定'};
      const automatic = {'automatic', 'auto', '自动测定'};
      if (reviewed.contains(old.reviewType) &&
          automatic.contains(e.reviewType)) {
        return;
      }
      final reviewUpgrade =
          automatic.contains(old.reviewType) && reviewed.contains(e.reviewType);
      final cencPrecisionOrder = bucket == 'cencEqlist'
          ? compareCencHistoryOriginPrecision(old, e)
          : null;
      if (aliases != null) {
        // Retain both proven IDs so later parameter revisions still update
        // the same row, whichever transport supplies them.
        final root = identity(old);
        final incomingRoot = identity(e);
        if (root.isNotEmpty && incomingRoot.isNotEmpty) {
          aliases.updateAll((_, value) => value == incomingRoot ? root : value);
          aliases[catalogEventId(bucket, old.eventId)] = root;
          aliases[catalogEventId(bucket, e.eventId)] = root;
          while (aliases.length > 1000) {
            aliases.remove(aliases.keys.first);
          }
        }
      }
      if (cencPrecisionOrder == -1) return;
      final oldReport = old.reportTime == null
          ? null
          : QuakeTime.eventInstantUtc(old, value: old.reportTime);
      final newReport = e.reportTime == null
          ? null
          : QuakeTime.eventInstantUtc(e, value: e.reportTime);
      final numberedOrder = bucket == 'earlyEst'
          ? compareInformationReportOrder(
              currentNumber: informationReportNumber(old.reportNumText),
              incomingNumber: informationReportNumber(e.reportNumText),
              currentTime: oldReport,
              incomingTime: newReport,
            )
          : null;
      if (numberedOrder == -1) return;
      if (numberedOrder != 1 &&
          cencPrecisionOrder != 1 &&
          !reviewUpgrade &&
          replayOnly &&
          (newReport == null ||
              (oldReport != null && !newReport.isAfter(oldReport)))) {
        return;
      }
      if (numberedOrder != 1 &&
          cencPrecisionOrder != 1 &&
          !reviewUpgrade &&
          oldReport != null &&
          (newReport == null || newReport.isBefore(oldReport))) {
        return;
      }
    }
    list.removeWhere(sameEvent);
    list.insert(0, e);
    // A history response can arrive newest-first after a live update. Sort
    // before trimming so replay cannot evict recent observations.
    list.sort((a, b) => _toComparableUtc(b).compareTo(_toComparableUtc(a)));
    _trim(list);
    if (aliases != null) {
      final retained = list.map(identity).toSet();
      aliases.removeWhere((_, root) => !retained.contains(root));
    }
    onAnyUpdated?.call();
  }

  bool _sameJmaHistoryEvent(QuakeMessage a, QuakeMessage b) {

    if (!_isJmaHistorySource(a.source) || !_isJmaHistorySource(b.source)) {
      return false;
    }
    final secondA =
        _toComparableUtc(a).millisecondsSinceEpoch ~/
        Duration.millisecondsPerSecond;
    final secondB =
        _toComparableUtc(b).millisecondsSinceEpoch ~/
        Duration.millisecondsPerSecond;
    if (secondA == secondB) return true;

    final keyA = _jmaHistoryDedupeKey(a);
    final keyB = _jmaHistoryDedupeKey(b);
    return keyA != null && keyA == keyB;
  }

  String? _jmaHistoryDedupeKey(QuakeMessage event) {
    if (!_isJmaHistorySource(event.source)) return null;
    final location = event.location.trim().replaceAll(RegExp(r'\s+'), '');
    if (location.isEmpty) return null;
    final originMinute =
        _toComparableUtc(event).millisecondsSinceEpoch ~/
        Duration.millisecondsPerMinute;
    final magnitude = (event.magnitude * 10).round();
    final depth = event.depth.round();
    return '$originMinute|$location|$magnitude|$depth';
  }

  bool _isJmaHistorySource(QuakeSourceType source) {
    return source == QuakeSourceType.wolfx ||
        source == QuakeSourceType.jma_fan ||
        source == QuakeSourceType.p2p;
  }

  DateTime _toComparableUtc(QuakeMessage event) {
    final t = event.originTime;
    final offset = QuakeTime.isJapanSource(event.source)
        ? const Duration(hours: 9)
        : const Duration(hours: 8);
    return DateTime.utc(
      t.year,
      t.month,
      t.day,
      t.hour,
      t.minute,
      t.second,
      t.millisecond,
      t.microsecond,
    ).subtract(offset);
  }

  /// 裁剪列表长度
  ///
  /// 保持每个列表最多50条记录
  void _trim(List<QuakeMessage> list) {
    if (list.length > 50) list.removeRange(50, list.length);
  }

  /// 获取所有数据源的列表映射
  ///
  /// 返回格式: {'jmaEqlist': [...], 'cencEqlist': [...], ...}
  Map<String, List<QuakeMessage>> getAllBuckets() => {
    'jmaEqlist': _jmaList,
    'cencEqlist': _cencList,
    'usgsEqlist': _usgsList,
    'fssnEqlist': _fssnList,
    'kmaEqlist': _kmaList,
    'cwaEqlist': _cwaList,
    'emscEqlist': _emscList,
    'cencCmt': _cencCmtList,
    'fssnCmt': _fssnCmtList,
    'usgsCmt': _usgsCmtList,
    'jmaCmt': _jmaCmtList,
    'fnetCmt': _fnetCmtList,
    'hinetAquaCmt': _hinetAquaCmtList,
    ..._whewsCatalogLists,
  };
}
