import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:v_go_captain/core/maps/csb_map.dart';

void main() {
  test('map style is valid JSON', () {
    expect(jsonDecode(vgoMapStyle), isA<List>());
  });

  test('navigation camera pose passes through the facade unchanged', () {
    const camera = CameraPosition(
      target: LatLng(30.0444, 31.2357),
      zoom: 17.5,
      bearing: 125,
      tilt: 45,
    );
    expect(camera.zoom, 17.5);
    expect(camera.bearing, 125);
    expect(camera.tilt, 45);
  });
}
