import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:mapbox_maps_flutter/mapbox_maps_flutter.dart';
import '../../core/config/app_config.dart';

class PlaceSuggestion {
  final String name;
  final String fullAddress;
  final double longitude;
  final double latitude;

  PlaceSuggestion({
    required this.name,
    required this.fullAddress,
    required this.longitude,
    required this.latitude,
  });
}

class RouteInfo {
  final double distanceMeters;
  final double durationSeconds;
  final List<Position> geometry;

  RouteInfo({
    required this.distanceMeters,
    required this.durationSeconds,
    required this.geometry,
  });

  String get formattedDistance {
    if (distanceMeters < 1000) {
      return '${distanceMeters.toStringAsFixed(0)} m';
    }
    return '${(distanceMeters / 1000).toStringAsFixed(2)} km';
  }

  String get formattedDuration {
    final totalMinutes = (durationSeconds / 60).round();
    if (totalMinutes < 60) {
      return '$totalMinutes min';
    }
    final hours = totalMinutes ~/ 60;
    final mins = totalMinutes % 60;
    return '${hours}h ${mins}m';
  }
}

class MapboxApiService {
  static const _token = AppConfig.mapboxAccessToken;

  /// Busca ubicaciones usando Mapbox Geocoding API v6
  Future<List<PlaceSuggestion>> searchPlaces(
    String query, {
    double? proximityLng,
    double? proximityLat,
  }) async {
    if (query.trim().isEmpty) return [];

    final proximityParam = (proximityLng != null && proximityLat != null)
        ? '&proximity=$proximityLng,$proximityLat'
        : '';

    final uri = Uri.parse(
      'https://api.mapbox.com/search/geocode/v6/forward'
      '?q=${Uri.encodeComponent(query)}'
      '$proximityParam'
      '&language=es&limit=5&access_token=$_token',
    );

    final response = await http.get(uri);
    if (response.statusCode != 200) return [];

    final data = jsonDecode(response.body);
    final features = (data['features'] as List?) ?? [];

    return features.map((f) {
      final props = f['properties'] ?? {};
      final coords = f['geometry']['coordinates'] as List;
      return PlaceSuggestion(
        name: props['name'] ?? 'Ubicación',
        fullAddress: props['full_address'] ?? props['place_formatted'] ?? '',
        longitude: (coords[0] as num).toDouble(),
        latitude: (coords[1] as num).toDouble(),
      );
    }).toList();
  }

  /// Calcula ruta, distancia y tiempo ('driving' o 'walking')
  Future<RouteInfo?> getRoute({
    required double originLng,
    required double originLat,
    required double destLng,
    required double destLat,
    required String profile, // 'driving' o 'walking'
  }) async {
    final uri = Uri.parse(
      'https://api.mapbox.com/directions/v5/mapbox/$profile/'
      '$originLng,$originLat;$destLng,$destLat'
      '?geometries=geojson&overview=full&access_token=$_token',
    );

    final response = await http.get(uri);
    if (response.statusCode != 200) return null;

    final data = jsonDecode(response.body);
    final routes = (data['routes'] as List?) ?? [];
    if (routes.isEmpty) return null;

    final route = routes.first;
    final rawCoords = route['geometry']['coordinates'] as List;
    final positions = rawCoords
        .map((c) => Position((c[0] as num).toDouble(), (c[1] as num).toDouble()))
        .toList();

    return RouteInfo(
      distanceMeters: (route['distance'] as num).toDouble(),
      durationSeconds: (route['duration'] as num).toDouble(),
      geometry: positions,
    );
  }
}