// ignore_for_file: depend_on_referenced_packages, implementation_imports
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/debug/runtime_rendering_probe.dart';
import 'package:maplibre_platform_interface/maplibre_platform_interface.dart';

class _Style implements StyleController, StyleBackend {
  @override
  late final StyleSources sources = StyleSources(this, layers: () => layers);
  @override
  late final StyleLayers layers = StyleLayers(this, sources: sources);
  final calls = <String>[];
  @override
  void setLayerProperty(
    String id,
    String name,
    Object? value, {
    required bool layout,
  }) {
    calls.add('$id:$name:$value:$layout');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
    'isolates exact native layers, restores prior visibility and rejects invalid controls',
    (tester) async {
      final style = _Style();
      style.layers.load([
        for (final id in [
          'dataset0_fill',
          'dataset1_fill',
          'dataset1_border',
          'rq_lyr_fdsn_4_shapes',
          'rq_lyr_fdsn_4_events',
        ])
          {
            'type': 'background',
            'id': id,
            if (id.endsWith('events')) 'layout': {'visibility': 'none'},
          },
      ]);
      RuntimeRenderingProbe.bindBisectStyle(style);
      addTearDown(() {
        RuntimeRenderingProbe.reset();
        RuntimeRenderingProbe.unbindBisectStyle(style);
      });
      if (!RuntimeRenderingProbe.mapBisectEnabled) {
        expect(
          () => RuntimeRenderingProbe.configure({'japanFill': false}),
          throwsFormatException,
        );
        expect(style.calls, isEmpty);
        return;
      }
      expect(
        () => RuntimeRenderingProbe.configure({
          'japanFill': false,
          'fdsnSymbols': 1,
        }),
        throwsFormatException,
      );
      expect(style.calls, isEmpty);
      RuntimeRenderingProbe.configure({
        'japanFill': false,
        'fdsnSymbols': false,
      });
      expect(style.calls, [
        'dataset1_fill:visibility:none:true',
        'rq_lyr_fdsn_4_shapes:visibility:none:true',
      ]);
      expect(style.layers['dataset1_border']!.visible, isTrue);
      expect(style.layers['dataset0_fill']!.visible, isTrue);
      RuntimeRenderingProbe.reset();
      expect(style.layers['rq_lyr_fdsn_4_events']!.visible, isFalse);
      expect(style.calls.skip(2), [
        'dataset1_fill:visibility:null:true',
        'rq_lyr_fdsn_4_shapes:visibility:null:true',
      ]);
    },
  );
}
