// ignore_for_file: depend_on_referenced_packages, implementation_imports
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';
import 'package:maplibre_platform_interface/maplibre_platform_interface.dart';
import 'package:maplibre_platform_interface/src/style/style_backend.dart';

class _Style implements StyleController, StyleBackend {
  @override
  late final StyleSources sources = StyleSources(this, layers: () => layers);
  @override
  late final StyleLayers layers = StyleLayers(this, sources: sources);

  final log = <String>[];
  final sourceAck = Completer<void>();
  bool holdSource = false;
  bool rejectLayerB = false;
  bool inBatch = false;

  @override
  void batch(void Function() updates) {
    expect(inBatch, isFalse);
    inBatch = true;
    log.add('begin');
    try {
      updates();
    } finally {
      log.add('end');
      inBatch = false;
    }
  }

  @override
  Future<void> setPlacementTransitions({required bool enabled}) async {
    expect(inBatch, isFalse);
    log.add('placement:$enabled');
  }

  @override
  Future<void> addSource(Source source) async {
    log.add('source+:${source.id}');
    if (holdSource) await sourceAck.future;
  }

  @override
  Future<void> addLayer(
    Map<String, Object?> json, {
    String? belowLayerId,
  }) async {
    log.add('layer+:${json['id']}');
    if (rejectLayerB && json['id'] == 'b') throw StateError('reject');
  }

  @override
  Future<void> removeLayer(String id) async => log.add('layer-:$id');

  @override
  Future<void> removeSource(String id) async => log.add('source-:$id');

  @override
  void setFeatureState(FeatureRef feature, Map<String, Object?> state) =>
      log.add('feature:${feature.id}');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<bool> mount(VectorBasemapGpuOverlayController ctl) =>
    ctl.upsertGeoJsonGroup(
      groupId: 'batch',
      slot: VectorBasemapGpuLayerSlot.stationDots,
      data: const GeoJsonData.json({
        'type': 'FeatureCollection',
        'features': <Object?>[],
      }),
      buildLayers: (sourceId) => [
        CircleStyleLayer(id: 'a', sourceId: sourceId),
        CircleStyleLayer(id: 'b', sourceId: sourceId),
      ],
    );

void main() {
  test('source and ordered layers enter a synchronous group before awaiting acknowledgment', () async {
    final style = _Style()..holdSource = true;
    final ctrl = VectorBasemapGpuOverlayController(style);
    final mounting = mount(ctrl);
    await Future<void>.delayed(Duration.zero);
    expect(style.log, [
      'placement:false',
      'begin',
      'source+:rq_src_batch',
      'layer+:a',
      'layer+:b',
      'end',
    ]);
    expect(ctrl.setGroupFeatureStates('batch', []), isFalse);
    style.sourceAck.complete();
    expect(await mounting, isTrue);
    style.log.clear();
    expect(
      ctrl.setGroupFeatureStates('batch', [
        (id: 12, state: {'fo': .2}),
        (id: 5, state: {'fo': .4}),
      ]),
      isTrue,
    );
    expect(style.log, ['begin', 'feature:12', 'feature:5', 'end']);
    style.log.clear();
    expect(ctrl.setGroupFeatureStates('batch', []), isTrue);
    expect(style.log, isEmpty);
    await ctrl.removeGroup('batch');
    expect(style.log, [
      'begin',
      'layer-:b',
      'layer-:a',
      'source-:rq_src_batch',
      'end',
    ]);
  });

  test('failed structural add waits for all results and cleans up successful prefix', () async {
    final style = _Style()..rejectLayerB = true;
    final ctrl = VectorBasemapGpuOverlayController(style);
    expect(await mount(ctrl), isFalse);
    expect(style.log, [
      'placement:false',
      'begin',
      'source+:rq_src_batch',
      'layer+:a',
      'layer+:b',
      'end',
      'begin',
      'layer-:a',
      'source-:rq_src_batch',
      'end',
    ]);
    expect(style.layers, isEmpty);
    expect(style.sources, isEmpty);
  });
}
