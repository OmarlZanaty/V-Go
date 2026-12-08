import 'dart:developer';

import 'package:dio/dio.dart';
import 'package:scooter_app/core/maps/csb_map.dart';

import '../../features/map/data/model/place_suggestion_model.dart';
import '../../features/map/data/model/route_result_model.dart';
import '../config/app_config.dart';
import '../helpers/convert_time.dart';
import '../helpers/geo_utils.dart';
import '../utils/model/edit_distance_result_model.dart';
import '../utils/model/location_model.dart';
import 'suez_places.dart';

class MapService {
  final Dio dio;
  // Supplied at build time via --dart-define=MAPS_API_KEY=... (CI / production
  // builds should pass a key restricted by package name + SHA). The literal below
  // is only a dev fallback and should be rotated.
  static const String _apiKey = String.fromEnvironment(
    'MAPS_API_KEY',
    defaultValue: 'AIzaSyDpdwRptK8i3McizINpuE3WmrWQHBQCmbc',
  );
  static const String _routesUrl =
      'https://routes.googleapis.com/directions/v2:computeRoutes';
  static const String _placesAutocompleteUrl =
      'https://places.googleapis.com/v1/places:autocomplete';
  static const String _placeDetailsUrl =
      'https://places.googleapis.com/v1/places/';

  MapService(this.dio);

  static const String _geocodeUrl =
      'https://maps.googleapis.com/maps/api/geocode/json';

  // Leading plus code ("XG6R+PVH، ") and postal codes add noise, not meaning.
  static final RegExp _plusCode = RegExp(r'^[A-Z0-9]{4,}\+[A-Z0-9]{2,}[،,]?\s*');
  static final RegExp _postalCode = RegExp(r'\s*\d{5,}');

  /// Street-level Arabic address for a point, or null if Google has nothing
  /// more specific than the city/governorate. The device geocoder often
  /// returns only "Suez Governorate", which tells the captain nothing.
  Future<String?> reverseGeocode(double lat, double lng) async {
    try {
      final response = await dio.get(
        _geocodeUrl,
        queryParameters: {
          'latlng': '$lat,$lng',
          'language': 'ar',
          'region': 'eg',
          'key': _apiKey,
        },
      );
      final results = (response.data['results'] as List?) ?? const [];
      for (final r in results.cast<Map<String, dynamic>>()) {
        // Names that only say which city/governorate we're in.
        final generic = <String>{'مصر'};
        for (final c in (r['address_components'] as List? ?? const [])) {
          final types = (c['types'] as List).cast<String>();
          if (types.contains('locality') ||
              types.contains('administrative_area_level_1') ||
              types.contains('administrative_area_level_2') ||
              types.contains('country')) {
            generic.add((c['long_name'] as String).trim());
          }
        }
        final parts = (r['formatted_address'] as String? ?? '')
            .replaceFirst(_plusCode, '')
            .replaceAll(_postalCode, '')
            .split(RegExp('[،,]'))
            .map((p) => p.trim())
            .where((p) => p.isNotEmpty && !p.contains('+'))
            .toList();
        bool isGeneric(String p) =>
            generic.contains(p) || p.contains('Governorate') || p == 'Egypt';
        final specific = parts.where((p) => !isGeneric(p)).toList();
        if (specific.isEmpty) continue;
        // Most specific bits first, then the city so it still reads naturally.
        final city = parts.firstWhere(
          (p) => generic.contains(p) && p != 'مصر',
          orElse: () => '',
        );
        return [...specific.take(2), if (city.isNotEmpty) city].join('، ');
      }
      return null;
    } catch (e) {
      log('reverseGeocode failed: $e');
      return null;
    }
  }

  /// Street-level Arabic address from the OpenStreetMap providers, for when
  /// Google answers 403 (billing off). The device geocoder, which is the only
  /// other fallback, returns "Suez Governorate" for every point in the city.
  Future<String?> reverseGeocodeOsm(double lat, double lng) async {
    try {
      final response = await dio
          .get(
            _photonReverseUrl,
            queryParameters: {'lat': lat, 'lon': lng, 'limit': 1},
          )
          .timeout(const Duration(seconds: 6));
      final features = (response.data['features'] as List?) ?? const [];
      if (features.isNotEmpty) {
        final p = (features.first['properties'] as Map).cast<String, dynamic>();
        final label = _joinPlaceParts([
          for (final k in ['name', 'street', 'district', 'city'])
            if (p[k] is String) p[k] as String,
        ]);
        if (label != null) return label;
      }
    } catch (e) {
      log('Photon reverse failed: $e');
    }
    try {
      final response = await dio
          .get(
            _nominatimReverseUrl,
            queryParameters: {
              'lat': lat,
              'lon': lng,
              'format': 'jsonv2',
              'accept-language': 'ar',
              'zoom': 18, // street level
            },
            options: Options(
              headers: {'User-Agent': 'VGo-Rider/1.0 (vgo.almobarmg.com)'},
            ),
          )
          .timeout(const Duration(seconds: 6));
      final address = (response.data['address'] as Map?)?.cast<String, dynamic>();
      if (address != null) {
        final label = _joinPlaceParts([
          for (final k in [
            'amenity',
            'road',
            'neighbourhood',
            'quarter',
            'suburb',
            'city',
            'town',
          ])
            if (address[k] is String) address[k] as String,
        ]);
        if (label != null) return label;
      }
    } catch (e) {
      log('Nominatim reverse failed: $e');
    }
    // Offline last resort: a nearby street, place, or area in Suez.
    return _nearestGazetteerName(lat, lng);
  }

  /// The two most specific parts plus the city, dropping the names that only
  /// say which governorate or country the point is in. Reject city-only labels.
  static String? _joinPlaceParts(List<String> parts) {
    final cleaned = <String>[];
    for (final part in parts) {
      final value = part.trim();
      if (value.isEmpty || cleaned.contains(value)) continue;
      if (_genericPlace.hasMatch(value)) continue;
      cleaned.add(value);
    }
    if (cleaned.isEmpty) return null;
    final label = cleaned.take(3).join('، ');
    return _isCityOnly(label) ? null : label;
  }

  static final RegExp _genericPlace = RegExp(
    r'^(مصر|Egypt|محافظة\s|Suez Governorate$|.*\sGovernorate$)',
  );

  static final RegExp _genericCity = RegExp(
    r'^(?:(?:مدينة\s+)?(?:السويس|سويس)|suez(?:\s+city)?|city\s+of\s+suez)$',
    caseSensitive: false,
  );
  static final RegExp _arabicName = RegExp(r'[\u0621-\u064A]');

  static bool _isCityOnly(String label) => label
      .split(RegExp('[،,]'))
      .every((part) => _genericCity.hasMatch(part.trim()));

  static String? _nearestGazetteerName(double lat, double lng) {
    final point = LatLng(lat, lng);
    final best = <String, String>{};
    final bestMeters = <String, double>{'s': 500, 'p': 250, 'a': 3000};
    for (final place in suezPlaces) {
      final name = place.$1.trim();
      final kind = place.$4;
      final limit = bestMeters[kind];
      if (limit == null || _isCityOnly(name) || !_arabicName.hasMatch(name)) {
        continue;
      }
      final meters = GeoUtils.haversine(point, LatLng(place.$2, place.$3));
      if (meters <= limit) {
        bestMeters[kind] = meters;
        best[kind] = name;
      }
    }
    final street = best['s'];
    final area = best['a'];
    if (street != null) {
      final label = street;
      return area != null && area != street && area != label
          ? '$label، $area'
          : label;
    }
    return best['p'] ?? area;
  }

  Future<List<PlaceSuggestionModel>> getPlaceSuggestions(
    String query,
    String sessionToken, {
    double? originLat,
    double? originLng,
  }) async {
    try {
      final response = await dio.post(
        _placesAutocompleteUrl,
        options: Options(
          headers: {
            'X-Goog-Api-Key': _apiKey,
            // distanceMeters is returned only when `origin` is supplied; we use
            // it to sort the results closest-first.
            'X-Goog-FieldMask':
                'suggestions.placePrediction.placeId,suggestions.placePrediction.text.text,suggestions.placePrediction.distanceMeters',
          },
        ),
        data: {
          'input': query,
          'languageCode': 'ar',
          'sessionToken': sessionToken,
          // Origin = the user's current location, so Google computes the geodesic
          // distance to each suggestion (returned as distanceMeters).
          if (originLat != null && originLng != null)
            'origin': {'latitude': originLat, 'longitude': originLng},
          'locationRestriction': {
            'rectangle': {
              // أقصى جنوب غرب (SW)
              'low': {'latitude': 22.0, 'longitude': 25.0},
              // أقصى شمال شرق (NE)
              'high': {'latitude': 31.27, 'longitude': 34.1},
            },
          },
        },
      );

      if (response.statusCode == 200) {
        final suggestions = response.data['suggestions'] as List;
        // Keep only place predictions (query predictions have no placeId).
        final places = suggestions
            .map((s) => s['placePrediction'])
            .where((p) => p != null && p['placeId'] != null)
            .toList();
        // Closest first: sort by distanceMeters when present (origin supplied).
        // Entries without a distance go last, preserving Google's relevance order.
        places.sort((a, b) {
          final da = a['distanceMeters'] as int?;
          final db = b['distanceMeters'] as int?;
          if (da == null && db == null) return 0;
          if (da == null) return 1;
          if (db == null) return -1;
          return da.compareTo(db);
        });
        return places
            .map(
              (p) => PlaceSuggestionModel(
                placeId: p['placeId'],
                description: p['text']['text'],
              ),
            )
            .toList();
      } else {
        throw Exception('Failed to fetch place suggestions');
      }
    } catch (e) {
      throw Exception('Error fetching place suggestions: $e');
    }
  }

  Future<LocationModel> getPlaceLocation(String placeId) async {
    if (placeId.startsWith(_latLngPlacePrefix)) {
      final ll = placeId.substring(_latLngPlacePrefix.length).split(',');
      return LocationModel(
        latitude: double.parse(ll[0]),
        longitude: double.parse(ll[1]),
      );
    }
    try {
      final response = await dio.get(
        '$_placeDetailsUrl$placeId',
        options: Options(
          headers: {'X-Goog-Api-Key': _apiKey, 'X-Goog-FieldMask': 'location'},
        ),
      );

      if (response.statusCode == 200) {
        final location = response.data['location'];
        return LocationModel(
          latitude: location['latitude'],
          longitude: location['longitude'],
        );
      } else {
        throw Exception('Failed to fetch place details');
      }
    } catch (e) {
      throw Exception('Error fetching place details: $e');
    }
  }

  /// [travelMode]: the app routes as TWO_WHEELER (see MapRepo.getRoute), with
  /// DRIVE as the fallback.
  Future<RouteResultModel> getRouteBetweenLocations(
    LocationModel from,
    LocationModel to, {
    String travelMode = 'DRIVE',
  }) async {
    try {
      final response = await dio.post(
        _routesUrl,
        data: {
          'origin': {
            'location': {
              'latLng': {
                'latitude': from.latitude,
                'longitude': from.longitude,
              },
            },
          },
          'destination': {
            'location': {
              'latLng': {'latitude': to.latitude, 'longitude': to.longitude},
            },
          },
          'travelMode': travelMode,
          'routingPreference': 'TRAFFIC_AWARE',
        },
        options: Options(
          headers: {
            'X-Goog-Api-Key': _apiKey,
            'X-Goog-FieldMask':
                'routes.polyline.encodedPolyline,routes.distanceMeters,routes.duration',
          },
        ),
      );

      if (response.statusCode == 200) {
        log(response.data.toString());
        final routes = response.data['routes'] as List;
        if (routes.isEmpty) throw Exception('No routes found');

        final polyline = routes[0]['polyline']['encodedPolyline'];
        final distanceMeters = routes[0]['distanceMeters'] as int;
        final duration = routes[0]['duration'] as String;
        final points = _decodePolyline(polyline);
        final distanceKm = distanceMeters / 1000.0;
        return RouteResultModel(
          points: points,
          distanceKm: distanceKm,
          duration: formatDuration(duration),
          // Google sends e.g. "754s".
          durationSeconds:
              double.tryParse(duration.replaceAll('s', '')) ?? 0,
        );
      } else {
        throw Exception(
          'Failed to fetch route: ${response.statusCode} - ${response.data['message'] ?? response.data}',
        );
      }
    } on DioException catch (e) {
      if (e.response?.data != null) {
        throw Exception(
          'Routes API error: ${e.response!.data['message'] ?? e.message}',
        );
      } else {
        throw Exception('Network error fetching route: $e');
      }
    } catch (e) {
      throw Exception('Error fetching route: $e');
    }
  }

  // --- Fallbacks when Google rejects the key (e.g. billing disabled) ---

  static const String _osrmUrl =
      'https://router.project-osrm.org/route/v1/driving/';
  static const String _photonUrl = 'https://photon.komoot.io/api/';
  static const String _photonReverseUrl = 'https://photon.komoot.io/reverse';
  static const String _nominatimUrl =
      'https://nominatim.openstreetmap.org/search';
  static const String _nominatimReverseUrl =
      'https://nominatim.openstreetmap.org/reverse';
  static const String _egyptBbox = '25,22,34.1,31.7';
  static const String _suezPhotonBbox = '32.25,29.85,32.65,30.10';
  static const String _suezViewbox = '32.25,30.10,32.65,29.85';
  // Prefix for suggestions that already carry their coordinates (Photon), so
  // getPlaceLocation needs no extra lookup.
  static const String _latLngPlacePrefix = 'latlng:';

  /// True for Photon/curated suggestions whose id already carries lat,lng.
  static bool isLatLngPlaceId(String placeId) =>
      placeId.startsWith(_latLngPlacePrefix);
  // Coordinates taken from OpenStreetMap (checked 2026-10-14).
  static const List<_KnownSuezPlace> _knownSuezPlaces = [
    _KnownSuezPlace('ميدان الأربعين، السويس', 29.9733, 32.5486),
    _KnownSuezPlace('سوق الأربعين، السويس', 29.9718, 32.5521),
    _KnownSuezPlace('ستاد السويس، طريق الكورنيش', 29.9576, 32.5424),
    _KnownSuezPlace('جامعة السويس', 29.9952, 32.4982),
    _KnownSuezPlace('مساكن الصباح، السويس', 29.9859, 32.5223),
    _KnownSuezPlace('السلام 1، السويس', 30.0064, 32.4901),
    _KnownSuezPlace('السلام 2، السويس', 29.9942, 32.4853),
    _KnownSuezPlace('مستشفى التأمين الصحي الشامل، السويس', 29.9693, 32.5176),
  ];

  /// Road route from the free public OSRM server, asked through our server
  /// first: phones on Egyptian networks can't open router.project-osrm.org
  /// (the TLS handshake fails), the server can.
  Future<RouteResultModel> getOsrmRoute(
    LocationModel from,
    LocationModel to,
  ) async {
    Response response;
    try {
      response = await dio
          .get(
            '${AppConfig.apiBaseUrl}Route',
            queryParameters: {
              'fromLat': from.latitude,
              'fromLng': from.longitude,
              'toLat': to.latitude,
              'toLng': to.longitude,
            },
          )
          .timeout(const Duration(seconds: 8));
    } catch (_) {
      response = await dio
          .get(
            '$_osrmUrl${from.longitude},${from.latitude};${to.longitude},${to.latitude}',
            queryParameters: {'overview': 'full', 'geometries': 'polyline'},
          )
          .timeout(const Duration(seconds: 8));
    }
    final routes = response.data['routes'] as List?;
    if (routes == null || routes.isEmpty) throw Exception('No OSRM routes');
    final route = routes[0];
    final seconds = (route['duration'] as num).round();
    return RouteResultModel(
      points: _decodePolyline(route['geometry'] as String),
      distanceKm: (route['distance'] as num) / 1000.0,
      duration: formatDuration('${seconds}s'),
      durationSeconds: seconds.toDouble(),
    );
  }

  /// Last resort when no routing service answers: a straight line, with the
  /// distance scaled up to approximate the road and timed at scooter speed.
  RouteResultModel straightLineRoute(LocationModel from, LocationModel to) {
    final a = LatLng(from.latitude, from.longitude);
    final b = LatLng(to.latitude, to.longitude);
    final meters = GeoUtils.haversine(a, b) * 1.3;
    final seconds = (meters / (25 / 3.6)).round(); // ~25 km/h
    return RouteResultModel(
      points: [a, b],
      distanceKm: meters / 1000.0,
      duration: formatDuration('${seconds}s'),
      durationSeconds: seconds.toDouble(),
    );
  }

  /// Place search via OpenStreetMap providers. Prefer Suez-local results, then
  /// fall back to the old Egypt-wide Photon query.
  Future<List<PlaceSuggestionModel>> getPhotonSuggestions(
    String query, {
    double? originLat,
    double? originLng,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];

    final first = await _getSuezSuggestions(
      trimmed,
      originLat: originLat,
      originLng: originLng,
      includeNominatim: true,
    );
    if (first.isNotEmpty) return first;

    final normalized = _normalizeArabic(trimmed);
    if (normalized != trimmed) {
      final retry = await _getSuezSuggestions(
        normalized,
        originLat: originLat,
        originLng: originLng,
        includeNominatim: false,
      );
      if (retry.isNotEmpty) return retry;
    }

    return _getPhotonSuggestions(
      trimmed,
      bbox: _egyptBbox,
      limit: 10,
      originLat: originLat,
      originLng: originLng,
    );
  }

  Future<List<PlaceSuggestionModel>> _getPhotonSuggestions(
    String query, {
    required String bbox,
    required int limit,
    double? originLat,
    double? originLng,
  }) async {
    final response = await dio
        .get(
          _photonUrl,
          queryParameters: {
            'q': query,
            'limit': limit,
            'bbox': bbox,
            if (originLat != null && originLng != null) ...{
              'lat': originLat,
              'lon': originLng,
            },
          },
        )
        .timeout(const Duration(seconds: 8));
    final features = (response.data['features'] as List?) ?? const [];
    return features.map((f) {
      final p = f['properties'] as Map<String, dynamic>;
      final c = f['geometry']['coordinates'] as List;
      final parts = <String>{
        for (final k in ['name', 'street', 'district', 'city', 'state'])
          if (p[k] is String && (p[k] as String).isNotEmpty) p[k] as String,
      };
      return PlaceSuggestionModel(
        placeId: '$_latLngPlacePrefix${c[1]},${c[0]}',
        description: parts.join('، '),
      );
    }).toList();
  }

  Future<List<PlaceSuggestionModel>> _getSuezSuggestions(
    String query, {
    double? originLat,
    double? originLng,
    required bool includeNominatim,
  }) async {
    final local = _localSuezSuggestions(
      query,
      originLat: originLat,
      originLng: originLng,
    );
    final futures = <Future<List<PlaceSuggestionModel>>>[
      _getPhotonSuggestions(
        query,
        bbox: _suezPhotonBbox,
        limit: 8,
        originLat: originLat,
        originLng: originLng,
      ).catchError((_) => <PlaceSuggestionModel>[]),
      if (includeNominatim)
        _getNominatimSuggestions(query)
            .catchError((_) => <PlaceSuggestionModel>[]),
    ];
    final remote = (await Future.wait(futures)).expand((e) => e).toList();
    return _mergeSuggestions(
      [...local, ...remote],
      originLat: originLat,
      originLng: originLng,
      localCount: local.length,
    );
  }

  Future<List<PlaceSuggestionModel>> _getNominatimSuggestions(
    String query,
  ) async {
    final response = await dio
        .get(
          _nominatimUrl,
          queryParameters: {
            'q': query,
            'format': 'jsonv2',
            'countrycodes': 'eg',
            'accept-language': 'ar',
            'limit': 8,
            'viewbox': _suezViewbox,
            'bounded': 1,
          },
          options: Options(
            headers: {
              'User-Agent': 'VGo-Rider/1.0 (vgo.almobarmg.com)',
            },
          ),
        )
        .timeout(const Duration(seconds: 8));
    final results = (response.data as List?) ?? const [];
    return results.map((r) {
      final item = r as Map;
      final lat = double.tryParse((item['lat'] ?? '').toString());
      final lon = double.tryParse((item['lon'] ?? '').toString());
      final name = (item['display_name'] ?? item['name'] ?? '').toString();
      if (lat == null || lon == null || name.trim().isEmpty) return null;
      return PlaceSuggestionModel(
        placeId: '$_latLngPlacePrefix$lat,$lon',
        description: name.trim(),
      );
    }).whereType<PlaceSuggestionModel>().toList();
  }

  // The OSM gazetteer, normalised once: (normalised name, normalised English, entry).
  static final List<(String, String, (String, double, double, String, String))>
  _gazetteer = [
    for (final p in suezPlaces)
      (_normalizeArabic(p.$1), p.$5.toLowerCase(), p),
  ];

  /// Offline search over curated landmarks + every named place and street in
  /// Suez from OpenStreetMap (works even when Photon / Nominatim return nothing).
  List<PlaceSuggestionModel> _localSuezSuggestions(
    String query, {
    double? originLat,
    double? originLng,
  }) {
    final q = _normalizeArabic(query);
    if (q.length < 2) return const [];
    final qCompact = q.replaceAll(' ', '');
    final curated = _knownSuezPlaces
        .where((place) => _normalizeArabic(place.name).contains(q))
        .map(
          (place) => PlaceSuggestionModel(
            placeId:
                '$_latLngPlacePrefix${place.latitude},${place.longitude}',
            description: place.name,
          ),
        )
        .toList();

    final origin = originLat != null && originLng != null
        ? LatLng(originLat, originLng)
        : null;
    // Best match per name: a street is split into many OSM segments.
    final best = <String, (int, double, (String, double, double, String, String))>{};
    for (final (name, en, p) in _gazetteer) {
      final int rank;
      if (name.startsWith(q) || en.startsWith(q)) {
        rank = 0;
      } else if (name.contains(' $q') || en.contains(' $q')) {
        rank = 1;
      } else if (name.contains(q) ||
          en.contains(q) ||
          name.replaceAll(' ', '').contains(qCompact)) {
        rank = 2;
      } else {
        continue;
      }
      // Areas and landmarks before streets.
      final score = rank * 2 + (p.$4 == 's' ? 1 : 0);
      final dist = origin == null
          ? 0.0
          : GeoUtils.haversine(origin, LatLng(p.$2, p.$3));
      final prev = best[name];
      if (prev == null ||
          score < prev.$1 ||
          (score == prev.$1 && dist < prev.$2)) {
        best[name] = (score, dist, p);
      }
    }
    final ranked = best.values.toList()
      ..sort((a, b) {
        final s = a.$1.compareTo(b.$1);
        return s != 0 ? s : a.$2.compareTo(b.$2);
      });
    final fromOsm = ranked.take(10).map((e) {
      final p = e.$3;
      final kind = p.$4 == 's' && !p.$1.startsWith('شارع') ? 'شارع ' : '';
      return PlaceSuggestionModel(
        placeId: '$_latLngPlacePrefix${p.$2},${p.$3}',
        description: '$kind${p.$1}، السويس',
      );
    });
    return [...curated, ...fromOsm];
  }

  List<PlaceSuggestionModel> _mergeSuggestions(
    List<PlaceSuggestionModel> suggestions, {
    double? originLat,
    double? originLng,
    int localCount = 0,
  }) {
    final unique = <PlaceSuggestionModel>[];
    for (final suggestion in suggestions) {
      final loc = _latLngFromPlaceId(suggestion.placeId);
      final name = _dedupeName(suggestion.description);
      final duplicate = unique.any((existing) {
        final existingLoc = _latLngFromPlaceId(existing.placeId);
        final sameName = _dedupeName(existing.description) == name;
        if (!sameName) return false;
        if (loc == null || existingLoc == null) return true;
        return GeoUtils.haversine(existingLoc, loc) <= 100;
      });
      if (!duplicate) unique.add(suggestion);
    }

    if (originLat != null && originLng != null && unique.length > localCount) {
      final origin = LatLng(originLat, originLng);
      final local = unique.take(localCount).toList();
      final remote = unique.skip(localCount).toList()
        ..sort((a, b) {
          final da = _distanceFrom(origin, a);
          final db = _distanceFrom(origin, b);
          return da.compareTo(db);
        });
      return [...local, ...remote];
    }
    return unique;
  }

  static String _normalizeArabic(String value) => value
      .replaceAll(RegExp('[أإآ]'), 'ا')
      .replaceAll('ة', 'ه')
      .replaceAll('ى', 'ي')
      .trim()
      .toLowerCase();

  static String _dedupeName(String value) =>
      _normalizeArabic(value.split(RegExp('[،,]')).first);

  static LatLng? _latLngFromPlaceId(String placeId) {
    if (!placeId.startsWith(_latLngPlacePrefix)) return null;
    final parts = placeId.substring(_latLngPlacePrefix.length).split(',');
    if (parts.length != 2) return null;
    final lat = double.tryParse(parts[0]);
    final lng = double.tryParse(parts[1]);
    if (lat == null || lng == null) return null;
    return LatLng(lat, lng);
  }

  static double _distanceFrom(LatLng origin, PlaceSuggestionModel suggestion) {
    final loc = _latLngFromPlaceId(suggestion.placeId);
    if (loc == null) return double.infinity;
    return GeoUtils.haversine(origin, loc);
  }

  List<LatLng> _decodePolyline(String encoded) {
    final List<LatLng> points = [];
    int index = 0, len = encoded.length;
    int lat = 0, lng = 0;

    while (index < len) {
      int b, shift = 0, result = 0;
      do {
        b = encoded.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      final int dlat = ((result & 1) != 0 ? ~(result >> 1) : (result >> 1));
      lat += dlat;

      shift = 0;
      result = 0;
      do {
        b = encoded.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      final int dlng = ((result & 1) != 0 ? ~(result >> 1) : (result >> 1));
      lng += dlng;

      points.add(LatLng(lat / 1e5, lng / 1e5));
    }
    return points;
  }

  Future<EtaDistanceResult?> getEstimatedTimeOfArrival(
    LocationModel from,
    LocationModel to, {
    String travelMode = 'DRIVE',
  }) async {
    try {
      final response = await dio.post(
        _routesUrl,
        data: {
          'origin': {
            'location': {
              'latLng': {
                'latitude': from.latitude,
                'longitude': from.longitude,
              },
            },
          },
          'destination': {
            'location': {
              'latLng': {'latitude': to.latitude, 'longitude': to.longitude},
            },
          },
          'travelMode': travelMode,
          'routingPreference': 'TRAFFIC_AWARE',
        },
        options: Options(
          headers: {
            'X-Goog-Api-Key': _apiKey,
            'X-Goog-FieldMask':
                'routes.polyline.encodedPolyline,routes.distanceMeters,routes.duration',
          },
        ),
      );

      if (response.statusCode == 200) {
        log(response.data.toString());
        final routes = response.data['routes'] as List;
        if (routes.isEmpty) throw Exception('No routes found');

        final durationStr = routes[0]['duration'] as String;
        final distanceMeters = routes[0]['distanceMeters'] as int;

        final seconds = int.tryParse(
          durationStr.replaceAll(RegExp(r'[^0-9]'), ''),
        );

        if (seconds == null) {
          throw Exception('Invalid duration format: $durationStr');
        }

        return EtaDistanceResult(
          eta: Duration(seconds: seconds),
          distanceMeters: distanceMeters,
        );
      }
    } catch (e) {
      log('getEstimatedTimeOfArrival error: $e');
      return null;
    }
    return null;
  }
}

class _KnownSuezPlace {
  const _KnownSuezPlace(this.name, this.latitude, this.longitude);

  final String name;
  final double latitude;
  final double longitude;
}
