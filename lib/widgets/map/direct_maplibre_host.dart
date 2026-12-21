import 'package:flutter/widgets.dart';
import 'package:flutter_map/flutter_map.dart';

/// Provides the existing programmatic camera API to the native map without
/// mounting FlutterMap or a second interactive viewer. Viewport bookkeeping
/// here is layout-only; the MapLibre widget owns the live gesture camera.
class DirectMapLibreHost extends StatefulWidget {
  const DirectMapLibreHost({
    super.key,
    required this.controller,
    required this.options,
    required this.child,
  });

  final MapControllerImpl controller;
  final MapOptions options;
  final Widget child;

  @override
  State<DirectMapLibreHost> createState() => _DirectMapLibreHostState();
}

class _DirectMapLibreHostState extends State<DirectMapLibreHost>
    with TickerProviderStateMixin {
  @override
  void initState() {
    super.initState();
    _attach();
  }

  void _attach() {
    widget.controller.interactiveViewerState = null;
    widget.controller.vsync = this;
    widget.controller.options = widget.options;
  }

  @override
  void didUpdateWidget(DirectMapLibreHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.stopAnimationRaw();
      _attach();
    } else if (!identical(oldWidget.options, widget.options)) {
      widget.controller.options = widget.options;
    }
  }

  @override
  void deactivate() {
    widget.controller.stopAnimationRaw();
    super.deactivate();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final controller = widget.controller;
        final size = constraints.biggest;
        final oldCamera = controller.camera;
        if (size.isFinite &&
            controller.setNonRotatedSizeWithoutEmittingEvent(size)) {
          final newCamera = controller.camera;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted &&
                identical(widget.controller, controller) &&
                controller.camera.nonRotatedSize == size) {
              controller.nonRotatedSizeChange(
                MapEventSource.nonRotatedSizeChange,
                oldCamera,
                newCamera,
              );
            }
          });
        }
        // This is a read-only projection compatibility scope, not a renderer
        // or a gesture recognizer. Do not listen to controller moves here.
        return MapInheritedModel(
          controller: controller,
          options: widget.options,
          camera: controller.camera,
          child: widget.child,
        );
      },
    );
  }
}
