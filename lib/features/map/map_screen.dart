import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart' as geo;
import 'package:image_picker/image_picker.dart';
import 'package:mapbox_maps_flutter/mapbox_maps_flutter.dart' hide ImageSource;
import 'package:supabase_flutter/supabase_flutter.dart';
import '../destinations/mapbox_api_service.dart';

class SavedDestination {
  final String id;
  final String title;
  final String description;
  final String iconName;
  final String? imageUrl;
  final double lng;
  final double lat;

  SavedDestination({
    required this.id,
    required this.title,
    required this.description,
    required this.iconName,
    required this.imageUrl,
    required this.lng,
    required this.lat,
  });

  /// Decodifica coordenadas desde GeoJSON o formato hexadecimal EWKB de PostGIS
  static ({double lng, double lat})? parseLocation(dynamic raw) {
    if (raw is Map && raw['coordinates'] is List) {
      final coords = raw['coordinates'] as List;
      return (
        lng: (coords[0] as num).toDouble(),
        lat: (coords[1] as num).toDouble(),
      );
    }
    if (raw is String && raw.length >= 42) {
      try {
        final bytes = Uint8List(raw.length ~/ 2);
        for (int i = 0; i < bytes.length; i++) {
          bytes[i] = int.parse(raw.substring(i * 2, i * 2 + 2), radix: 16);
        }
        final byteData = ByteData.sublistView(bytes);
        final endian = bytes[0] == 1 ? Endian.little : Endian.big;
        final typeInt = byteData.getUint32(1, endian);
        final hasSrid = (typeInt & 0x20000000) != 0;
        final offset = hasSrid ? 9 : 5;
        if (bytes.length >= offset + 16) {
          return (
            lng: byteData.getFloat64(offset, endian),
            lat: byteData.getFloat64(offset + 8, endian),
          );
        }
      } catch (_) {}
    }
    return null;
  }
}

class MapScreen extends StatefulWidget {
  const MapScreen({super.key});

  @override
  State<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends State<MapScreen> {
  final _api = MapboxApiService();
  final _searchCtrl = TextEditingController();
  final _picker = ImagePicker();

  MapboxMap? _mapboxMap;
  PointAnnotationManager? _pointManager;
  PolylineAnnotationManager? _polylineManager;

  geo.Position? _userPos;
  List<PlaceSuggestion> _suggestions = [];
  List<SavedDestination> _savedDestinations = [];
  bool _searching = false;
  Offset? _doubleTapPosition;

  // Estado del viaje activo
  SavedDestination? _activeDestination;
  RouteInfo? _activeRoute;
  String _activeTransportMode = 'driving'; // 'driving' o 'walking'
  bool _isTripVisible = false;
  bool _loadingTrip = false;

  final Map<String, ({IconData icon, Color color, String label})> _iconCatalog = {
    'place': (icon: Icons.location_on, color: Colors.red, label: 'Pin'),
    'home': (icon: Icons.home, color: Colors.blue, label: 'Casa'),
    'work': (icon: Icons.work, color: Colors.indigo, label: 'Trabajo'),
    'food': (icon: Icons.restaurant, color: Colors.orange, label: 'Comida'),
    'school': (icon: Icons.school, color: Colors.teal, label: 'Estudio'),
    'star': (icon: Icons.star, color: Colors.amber, label: 'Favorito'),
  };

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _initMapLayers(MapboxMap mapboxMap) async {
    _mapboxMap = mapboxMap;
    _pointManager = await mapboxMap.annotations.createPointAnnotationManager();
    _polylineManager = await mapboxMap.annotations.createPolylineAnnotationManager();

    await Future.delayed(const Duration(milliseconds: 800));
    await _enableUserLocation();
    await _loadSavedDestinations();
  }

  Future<void> _enableUserLocation() async {
    if (_mapboxMap == null) return;

    final serviceEnabled = await geo.Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Enciende el GPS (Ubicación) de tu celular.')),
        );
      }
      return;
    }

    var permission = await geo.Geolocator.checkPermission();
    if (permission == geo.LocationPermission.denied) {
      permission = await geo.Geolocator.requestPermission();
      if (permission == geo.LocationPermission.denied) return;
    }
    if (permission == geo.LocationPermission.deniedForever) {
      await geo.Geolocator.openAppSettings();
      return;
    }

    await _mapboxMap!.location.updateSettings(
      LocationComponentSettings(
        enabled: true,
        pulsingEnabled: true,
        showAccuracyRing: true,
      ),
    );

    final lastPos = await geo.Geolocator.getLastKnownPosition();
    if (lastPos != null && mounted) {
      setState(() => _userPos = lastPos);
      _mapboxMap?.flyTo(
        CameraOptions(
          center: Point(coordinates: Position(lastPos.longitude, lastPos.latitude)),
          zoom: 15.5,
        ),
        MapAnimationOptions(duration: 800),
      );
    }

    final pos = await geo.Geolocator.getCurrentPosition(
      locationSettings: const geo.LocationSettings(
        accuracy: geo.LocationAccuracy.high,
      ),
    );
    if (!mounted) return;
    setState(() => _userPos = pos);

    _mapboxMap?.flyTo(
      CameraOptions(
        center: Point(coordinates: Position(pos.longitude, pos.latitude)),
        zoom: 16.0,
      ),
      MapAnimationOptions(duration: 1200),
    );
  }

  Future<Uint8List> _buildMarkerBytes(IconData icon, Color color) async {
    const size = 96.0;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);

    final bgPaint = Paint()..color = color;
    final borderPaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6;

    canvas.drawCircle(const Offset(size / 2, size / 2), size / 2.3, bgPaint);
    canvas.drawCircle(const Offset(size / 2, size / 2), size / 2.3, borderPaint);

    final textPainter = TextPainter(textDirection: TextDirection.ltr);
    textPainter.text = TextSpan(
      text: String.fromCharCode(icon.codePoint),
      style: TextStyle(
        fontSize: 48,
        fontFamily: icon.fontFamily,
        package: icon.fontPackage,
        color: Colors.white,
      ),
    );
    textPainter.layout();
    textPainter.paint(
      canvas,
      Offset((size - textPainter.width) / 2, (size - textPainter.height) / 2),
    );

    final picture = recorder.endRecording();
    final img = await picture.toImage(size.toInt(), size.toInt());
    final byteData = await img.toByteData(format: ui.ImageByteFormat.png);
    return byteData!.buffer.asUint8List();
  }

  Future<void> _loadSavedDestinations() async {
    final supabase = Supabase.instance.client;
    final userId = supabase.auth.currentUser?.id;
    if (userId == null) return;

    final data = await supabase
        .from('marked_destinations')
        .select('id, title, description, icon_name, image_url, location')
        .eq('user_id', userId)
        .order('created_at', ascending: false);

    final parsedList = <SavedDestination>[];
    await _pointManager?.deleteAll();

    for (final item in data) {
      final coords = SavedDestination.parseLocation(item['location']);
      if (coords != null) {
        final dest = SavedDestination(
          id: item['id'].toString(),
          title: item['title'] ?? 'Destino',
          description: item['description'] ?? '',
          iconName: item['icon_name'] ?? 'place',
          imageUrl: item['image_url'],
          lng: coords.lng,
          lat: coords.lat,
        );
        parsedList.add(dest);
        await _addPinToMap(
          lng: dest.lng,
          lat: dest.lat,
          title: dest.title,
          iconKey: dest.iconName,
        );
      }
    }

    if (mounted) {
      setState(() => _savedDestinations = parsedList);
    }
  }

  Future<void> _addPinToMap({
    required double lng,
    required double lat,
    required String title,
    required String iconKey,
  }) async {
    final entry = _iconCatalog[iconKey] ?? _iconCatalog['place']!;
    final bytes = await _buildMarkerBytes(entry.icon, entry.color);

    await _pointManager?.create(
      PointAnnotationOptions(
        geometry: Point(coordinates: Position(lng, lat)),
        image: bytes,
        iconSize: 0.75,
        textField: title,
        textOffset: [0.0, 2.0],
        textSize: 12.0,
        textColor: Colors.black.toARGB32(),
        textHaloColor: Colors.white.toARGB32(),
        textHaloWidth: 1.5,
      ),
    );
  }

  Future<void> _drawRouteOnMap(List<Position> coords, bool isDriving) async {
    await _polylineManager?.deleteAll();
    if (coords.isEmpty) return;

    await _polylineManager?.create(
      PolylineAnnotationOptions(
        geometry: LineString(coordinates: coords),
        lineColor: (isDriving ? Colors.blue : Colors.teal).toARGB32(),
        lineWidth: 5.5,
      ),
    );
  }

  // =========================================================================
  // CONTROLES DE VIAJE: INICIAR VIAJE, VER VIAJE Y OCULTAR VIAJE
  // =========================================================================

  Future<void> _startTrip(SavedDestination dest, {String? mode}) async {
    if (_userPos == null) {
      await _enableUserLocation();
      if (_userPos == null) return;
    }

    final selectedMode = mode ?? _activeTransportMode;
    setState(() {
      _activeDestination = dest;
      _activeTransportMode = selectedMode;
      _isTripVisible = true;
      _loadingTrip = true;
    });

    final route = await _api.getRoute(
      originLng: _userPos!.longitude,
      originLat: _userPos!.latitude,
      destLng: dest.lng,
      destLat: dest.lat,
      profile: selectedMode,
    );

    if (!mounted) return;

    if (route != null) {
      await _drawRouteOnMap(route.geometry, selectedMode == 'driving');
      _focusTripCamera(dest);
    }

    setState(() {
      _activeRoute = route;
      _loadingTrip = false;
    });
  }

  Future<void> _showTrip() async {
    if (_activeDestination == null) return;
    setState(() => _isTripVisible = true);

    if (_activeRoute != null) {
      await _drawRouteOnMap(
        _activeRoute!.geometry,
        _activeTransportMode == 'driving',
      );
      _focusTripCamera(_activeDestination!);
    } else {
      await _startTrip(_activeDestination!);
    }
  }

  Future<void> _hideTrip() async {
    await _polylineManager?.deleteAll();
    setState(() => _isTripVisible = false);
  }

  void _focusTripCamera(SavedDestination dest) {
    if (_userPos != null) {
      final midLng = (_userPos!.longitude + dest.lng) / 2;
      final midLat = (_userPos!.latitude + dest.lat) / 2;
      _mapboxMap?.flyTo(
        CameraOptions(
          center: Point(coordinates: Position(midLng, midLat)),
          zoom: 13.8,
        ),
        MapAnimationOptions(duration: 1000),
      );
    } else {
      _mapboxMap?.flyTo(
        CameraOptions(
          center: Point(coordinates: Position(dest.lng, dest.lat)),
          zoom: 15.0,
        ),
        MapAnimationOptions(duration: 1000),
      );
    }
  }

  // =========================================================================
  // LISTA DE UBICACIONES GUARDADAS
  // =========================================================================

  void _showSavedDestinationsSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            return DraggableScrollableSheet(
              expand: false,
              initialChildSize: 0.6,
              minChildSize: 0.35,
              maxChildSize: 0.9,
              builder: (_, scrollController) {
                return Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            'Ubicaciones Guardadas (${_savedDestinations.length})',
                            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                          ),
                          IconButton(
                            icon: const Icon(Icons.refresh),
                            tooltip: 'Recargar lista',
                            onPressed: () async {
                              await _loadSavedDestinations();
                              setModalState(() {});
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Expanded(
                        child: _savedDestinations.isEmpty
                            ? const Center(
                                child: Text(
                                  'Aún no tienes ubicaciones guardadas.\nBusca un lugar o toca 2 veces el mapa para agregar uno.',
                                  textAlign: TextAlign.center,
                                ),
                              )
                            : ListView.separated(
                                controller: scrollController,
                                itemCount: _savedDestinations.length,
                                separatorBuilder: (_, __) => const SizedBox(height: 10),
                                itemBuilder: (context, index) {
                                  final dest = _savedDestinations[index];
                                  final iconEntry =
                                      _iconCatalog[dest.iconName] ?? _iconCatalog['place']!;
                                  final isCurrentTrip = _activeDestination?.id == dest.id;

                                  return Card(
                                    elevation: 2,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(14),
                                    ),
                                    child: Padding(
                                      padding: const EdgeInsets.all(12),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            children: [
                                              CircleAvatar(
                                                backgroundColor:
                                                    iconEntry.color.withValues(alpha: 0.15),
                                                child: Icon(iconEntry.icon, color: iconEntry.color),
                                              ),
                                              const SizedBox(width: 12),
                                              Expanded(
                                                child: Column(
                                                  crossAxisAlignment: CrossAxisAlignment.start,
                                                  children: [
                                                    Text(
                                                      dest.title,
                                                      style: const TextStyle(
                                                        fontWeight: FontWeight.bold,
                                                        fontSize: 16,
                                                      ),
                                                    ),
                                                    if (dest.description.isNotEmpty)
                                                      Text(
                                                        dest.description,
                                                        style: TextStyle(
                                                          color: Colors.grey.shade700,
                                                          fontSize: 13,
                                                        ),
                                                      ),
                                                  ],
                                                ),
                                              ),
                                              if (dest.imageUrl != null)
                                                ClipRRect(
                                                  borderRadius: BorderRadius.circular(8),
                                                  child: Image.network(
                                                    dest.imageUrl!,
                                                    width: 52,
                                                    height: 52,
                                                    fit: BoxFit.cover,
                                                    errorBuilder: (_, __, ___) =>
                                                        const SizedBox.shrink(),
                                                  ),
                                                ),
                                              IconButton(
                                                icon: const Icon(Icons.delete_outline, color: Colors.red),
                                                tooltip: 'Eliminar destino',
                                                onPressed: () async {
                                                  await Supabase.instance.client
                                                      .from('marked_destinations')
                                                      .delete()
                                                      .eq('id', dest.id);
                                                  if (isCurrentTrip) {
                                                    await _hideTrip();
                                                    setState(() {
                                                      _activeDestination = null;
                                                      _activeRoute = null;
                                                    });
                                                  }
                                                  await _loadSavedDestinations();
                                                  setModalState(() {});
                                                },
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 10),
                                          Wrap(
                                            spacing: 8,
                                            runSpacing: 6,
                                            children: [
                                              FilledButton.icon(
                                                icon: const Icon(Icons.navigation, size: 18),
                                                label: const Text('Iniciar viaje'),
                                                onPressed: () {
                                                  Navigator.pop(ctx);
                                                  _startTrip(dest);
                                                },
                                              ),
                                              if (isCurrentTrip && !_isTripVisible)
                                                OutlinedButton.icon(
                                                  icon: const Icon(Icons.visibility, size: 18),
                                                  label: const Text('Ver viaje'),
                                                  onPressed: () {
                                                    Navigator.pop(ctx);
                                                    _showTrip();
                                                  },
                                                ),
                                              if (isCurrentTrip && _isTripVisible)
                                                OutlinedButton.icon(
                                                  icon: const Icon(Icons.visibility_off, size: 18),
                                                  label: const Text('Ocultar viaje'),
                                                  onPressed: () {
                                                    Navigator.pop(ctx);
                                                    _hideTrip();
                                                  },
                                                ),
                                            ],
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                },
                              ),
                      ),
                    ],
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  // =========================================================================
  // BÚSQUEDA Y CREACIÓN DE DESTINOS
  // =========================================================================

  Future<void> _selectCoordinateFromPixel(Offset localPosition) async {
    if (_mapboxMap == null) return;
    final point = await _mapboxMap!.coordinateForPixel(
      ScreenCoordinate(
        x: localPosition.dx,
        y: localPosition.dy,
      ),
    );
    final coords = point.coordinates;
    _openDestinationSheet(
      destLng: coords.lng.toDouble(),
      destLat: coords.lat.toDouble(),
    );
  }

  Future<void> _onSearchChanged(String value) async {
    if (value.trim().length < 3) {
      setState(() => _suggestions = []);
      return;
    }
    setState(() => _searching = true);
    final results = await _api.searchPlaces(
      value,
      proximityLng: _userPos?.longitude,
      proximityLat: _userPos?.latitude,
    );
    if (mounted) {
      setState(() {
        _suggestions = results;
        _searching = false;
      });
    }
  }

  void _openDestinationSheet({
    required double destLng,
    required double destLat,
    String initialTitle = '',
  }) {
    _mapboxMap?.flyTo(
      CameraOptions(
        center: Point(coordinates: Position(destLng, destLat)),
        zoom: 15.5,
      ),
      MapAnimationOptions(duration: 900),
    );

    final titleCtrl = TextEditingController(text: initialTitle);
    final descCtrl = TextEditingController();
    String selectedIcon = 'place';
    String transportMode = 'driving';
    XFile? selectedPhoto;
    RouteInfo? currentRoute;
    bool loadingRoute = true;
    bool saving = false;

    Future<void> recalculateRoute(StateSetter setModalState) async {
      if (_userPos == null) {
        setModalState(() => loadingRoute = false);
        return;
      }
      setModalState(() => loadingRoute = true);
      final route = await _api.getRoute(
        originLng: _userPos!.longitude,
        originLat: _userPos!.latitude,
        destLng: destLng,
        destLat: destLat,
        profile: transportMode,
      );
      if (route != null) {
        await _drawRouteOnMap(route.geometry, transportMode == 'driving');
      }
      setModalState(() {
        currentRoute = route;
        loadingRoute = false;
      });
    }

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        bool initialized = false;
        return StatefulBuilder(
          builder: (context, setModalState) {
            if (!initialized) {
              initialized = true;
              recalculateRoute(setModalState);
            }

            return Padding(
              padding: EdgeInsets.only(
                left: 20,
                right: 20,
                top: 16,
                bottom: MediaQuery.of(context).viewInsets.bottom + 20,
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Marcar Destino',
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 12),
                    SegmentedButton<String>(
                      segments: const [
                        ButtonSegment(
                          value: 'driving',
                          icon: Icon(Icons.directions_car),
                          label: Text('En auto'),
                        ),
                        ButtonSegment(
                          value: 'walking',
                          icon: Icon(Icons.directions_walk),
                          label: Text('A pie'),
                        ),
                      ],
                      selected: {transportMode},
                      onSelectionChanged: (val) {
                        transportMode = val.first;
                        recalculateRoute(setModalState);
                      },
                    ),
                    const SizedBox(height: 12),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.teal.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: loadingRoute
                          ? const Center(child: LinearProgressIndicator())
                          : currentRoute == null
                              ? const Text('Activa tu GPS para calcular ruta y tiempo.')
                              : Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                                  children: [
                                    Column(
                                      children: [
                                        const Text('Distancia', style: TextStyle(fontSize: 12)),
                                        Text(
                                          currentRoute!.formattedDistance,
                                          style: const TextStyle(
                                            fontSize: 18,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ],
                                    ),
                                    Column(
                                      children: [
                                        const Text('Tiempo estimado', style: TextStyle(fontSize: 12)),
                                        Text(
                                          currentRoute!.formattedDuration,
                                          style: const TextStyle(
                                            fontSize: 18,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: titleCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Nombre del lugar',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: descCtrl,
                      maxLines: 2,
                      decoration: const InputDecoration(
                        labelText: 'Descripción de la ubicación',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    const Text('Elige un ícono:', style: TextStyle(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      children: _iconCatalog.entries.map((entry) {
                        final isSelected = selectedIcon == entry.key;
                        return ChoiceChip(
                          avatar: Icon(entry.value.icon, color: entry.value.color, size: 18),
                          label: Text(entry.value.label),
                          selected: isSelected,
                          onSelected: (_) => setModalState(() => selectedIcon = entry.key),
                        );
                      }).toList(),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        OutlinedButton.icon(
                          icon: const Icon(Icons.photo_camera),
                          label: Text(selectedPhoto == null ? 'Agregar foto' : 'Cambiar foto'),
                          onPressed: () async {
                            final photo = await _picker.pickImage(
                              source: ImageSource.gallery,
                              imageQuality: 75,
                            );
                            if (photo != null) {
                              setModalState(() => selectedPhoto = photo);
                            }
                          },
                        ),
                        const SizedBox(width: 12),
                        if (selectedPhoto != null)
                          ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: Image.file(
                              File(selectedPhoto!.path),
                              width: 48,
                              height: 48,
                              fit: BoxFit.cover,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        icon: const Icon(Icons.bookmark_add),
                        label: Text(saving ? 'Guardando...' : 'Guardar Destino en Mapa'),
                        onPressed: saving
                            ? null
                            : () async {
                                setModalState(() => saving = true);
                                final supabase = Supabase.instance.client;
                                final userId = supabase.auth.currentUser!.id;
                                final title = titleCtrl.text.trim().isEmpty
                                    ? 'Destino marcado'
                                    : titleCtrl.text.trim();

                                String? uploadedUrl;
                                if (selectedPhoto != null) {
                                  final bytes = await selectedPhoto!.readAsBytes();
                                  final fileName =
                                      '$userId/${DateTime.now().millisecondsSinceEpoch}.jpg';
                                  await supabase.storage
                                      .from('destination-photos')
                                      .uploadBinary(fileName, bytes);
                                  uploadedUrl = supabase.storage
                                      .from('destination-photos')
                                      .getPublicUrl(fileName);
                                }

                                await supabase.from('marked_destinations').insert({
                                  'user_id': userId,
                                  'title': title,
                                  'description': descCtrl.text.trim(),
                                  'icon_name': selectedIcon,
                                  'image_url': uploadedUrl,
                                  'location': 'SRID=4326;POINT($destLng $destLat)',
                                });

                                await _loadSavedDestinations();
                                if (!_isTripVisible) {
                                  await _polylineManager?.deleteAll();
                                }

                                if (ctx.mounted) Navigator.pop(ctx);
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text('Destino "$title" guardado')),
                                  );
                                }
                              },
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final double fabBottomOffset = _activeDestination != null
        ? (_isTripVisible ? 195.0 : 80.0)
        : 24.0;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Destinos y Rutas'),
        actions: [
          TextButton.icon(
            onPressed: _showSavedDestinationsSheet,
            icon: const Icon(Icons.bookmarks),
            label: Text('Guardados (${_savedDestinations.length})'),
          ),
          IconButton(
            icon: const Icon(Icons.logout),
            onPressed: () => Supabase.instance.client.auth.signOut(),
          ),
        ],
      ),
      body: Stack(
        children: [
          GestureDetector(
            onDoubleTapDown: (details) => _doubleTapPosition = details.localPosition,
            onDoubleTap: () {
              if (_doubleTapPosition != null) {
                _selectCoordinateFromPixel(_doubleTapPosition!);
              }
            },
            onLongPressStart: (details) => _selectCoordinateFromPixel(details.localPosition),
            child: MapWidget(
              textureView: true,
              styleUri: MapboxStyles.MAPBOX_STREETS,
              onMapCreated: _initMapLayers,
            ),
          ),

          // Barra de búsqueda flotante arriba
          Positioned(
            top: 12,
            left: 12,
            right: 12,
            child: Column(
              children: [
                Material(
                  elevation: 4,
                  borderRadius: BorderRadius.circular(12),
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: _onSearchChanged,
                    decoration: InputDecoration(
                      hintText: 'Buscar lugar o toca 2 veces el mapa...',
                      prefixIcon: const Icon(Icons.search),
                      suffixIcon: _searching
                          ? const Padding(
                              padding: EdgeInsets.all(12),
                              child: SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              ),
                            )
                          : _searchCtrl.text.isNotEmpty
                              ? IconButton(
                                  icon: const Icon(Icons.clear),
                                  onPressed: () {
                                    _searchCtrl.clear();
                                    setState(() => _suggestions = []);
                                  },
                                )
                              : null,
                      border: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                  ),
                ),
                if (_suggestions.isNotEmpty)
                  Material(
                    elevation: 4,
                    borderRadius: BorderRadius.circular(12),
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: _suggestions.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final place = _suggestions[index];
                        return ListTile(
                          leading: const Icon(Icons.place, color: Colors.teal),
                          title: Text(place.name),
                          subtitle: Text(
                            place.fullAddress,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () {
                            FocusScope.of(context).unfocus();
                            setState(() => _suggestions = []);
                            _searchCtrl.text = place.name;
                            _openDestinationSheet(
                              destLng: place.longitude,
                              destLat: place.latitude,
                              initialTitle: place.name,
                            );
                          },
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),

          // Botón flotante de centrar ubicación ajustado dinámicamente
          Positioned(
            right: 16,
            bottom: fabBottomOffset,
            child: FloatingActionButton(
              onPressed: _enableUserLocation,
              child: const Icon(Icons.my_location),
            ),
          ),

          // Tarjeta de viaje activo (visible) o píldora "Ver viaje" (oculto)
          if (_activeDestination != null && _isTripVisible)
            Positioned(
              left: 12,
              right: 12,
              bottom: 16,
              child: Card(
                elevation: 6,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Icon(
                            (_iconCatalog[_activeDestination!.iconName] ??
                                    _iconCatalog['place']!)
                                .icon,
                            color: (_iconCatalog[_activeDestination!.iconName] ??
                                    _iconCatalog['place']!)
                                .color,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Viaje a: ${_activeDestination!.title}',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 15,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          OutlinedButton.icon(
                            icon: const Icon(Icons.visibility_off, size: 16),
                            label: const Text('Ocultar viaje'),
                            onPressed: _hideTrip,
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          SegmentedButton<String>(
                            segments: const [
                              ButtonSegment(
                                value: 'driving',
                                icon: Icon(Icons.directions_car, size: 16),
                                label: Text('Auto'),
                              ),
                              ButtonSegment(
                                value: 'walking',
                                icon: Icon(Icons.directions_walk, size: 16),
                                label: Text('A pie'),
                              ),
                            ],
                            selected: {_activeTransportMode},
                            onSelectionChanged: (val) =>
                                _startTrip(_activeDestination!, mode: val.first),
                          ),
                          const Spacer(),
                          if (_loadingTrip)
                            const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          else if (_activeRoute != null)
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Text(
                                  _activeRoute!.formattedDistance,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 16,
                                  ),
                                ),
                                Text(
                                  _activeRoute!.formattedDuration,
                                  style: TextStyle(
                                    color: Colors.teal.shade700,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),

          if (_activeDestination != null && !_isTripVisible)
            Positioned(
              left: 16,
              bottom: 20,
              child: FilledButton.icon(
                icon: const Icon(Icons.visibility),
                label: Text('Ver viaje (${_activeDestination!.title})'),
                onPressed: _showTrip,
              ),
            ),
        ],
      ),
    );
  }
}