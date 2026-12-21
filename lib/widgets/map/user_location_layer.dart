import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../../core/utils/world_wrap.dart';
import '../../services/location_service.dart';
import 'station_gpu_overlay_layers.dart';
import 'vector_basemap_gpu_overlays.dart';

class UserLocationLayer extends StatelessWidget {
  const UserLocationLayer({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: LocationService().positionListenable,
    builder: (context, pos, _) {
      if (pos == null || !pos.latitude.isFinite || !pos.longitude.isFinite) {
        return const SizedBox.shrink();
      }
      final coordinate = LatLng(pos.latitude, pos.longitude);
      return GpuBadgeMarkerLayer(
        slot: VectorBasemapGpuLayerSlot.userLocation,
        traceLabel: 'userLocation',
        markers: [
          GpuBadgeMarker(
            coordinate: coordinate,
            spriteKey: 'user_location_original_v1',
            logicalSize: const Size.square(36),
            // Bake exactly the original four draw operations once into an atlas.
            // The 2dp pad retains the outer edge antialiasing.
            paintSprite: (canvas, size) => UserLocationPainter(
              center: size.center(Offset.zero),
              zoom: 0,
            ).paint(canvas, size),
          ),
        ],
        fallbackBuilder: (context) {
          final camera = MapCamera.of(context);
          final latLng = WorldWrap.latLngClosestToCamera(coordinate, camera);
          final center = camera.getOffsetFromOrigin(latLng);
          final size = MediaQuery.of(context).size;
          if (center.dx < -50 ||
              center.dx > size.width + 50 ||
              center.dy < -50 ||
              center.dy > size.height + 50) {
            return const SizedBox.shrink();
          }
          return CustomPaint(
            painter: UserLocationPainter(center: center, zoom: camera.zoom),
            size: Size.infinite,
          );
        },
      );
    },
  );
}

class UserLocationPainter extends CustomPainter {
  final Offset center;
  final double zoom;

  UserLocationPainter({required this.center, required this.zoom});

  @override
  void paint(Canvas canvas, Size size) {
    final outerGlow = Paint()
      ..color = Colors.white.withValues(alpha: 0.08)
      ..style = PaintingStyle.fill;
    canvas.drawCircle(center, 16, outerGlow);

    final outerRing = Paint()
      ..color = Colors.white.withValues(alpha: 0.25)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0;
    canvas.drawCircle(center, 14, outerRing);

    final centerDot = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.fill;
    canvas.drawCircle(center, 3.5, centerDot);

    final centerBorder = Paint()
      ..color = Colors.black.withValues(alpha: 0.4)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    canvas.drawCircle(center, 3.5, centerBorder);
  }

  @override
  bool shouldRepaint(covariant UserLocationPainter oldDelegate) {
    return oldDelegate.center != center || oldDelegate.zoom != zoom;
  }
}
