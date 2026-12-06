import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';

import '../l10n/contact_localization.dart';
import '../l10n/l10n.dart';
import '../models/app_settings.dart';
import '../models/contact.dart';
import '../models/rssi_triangulation.dart';
import '../screens/channels_screen.dart';
import '../screens/contacts_screen.dart';
import '../services/app_settings_service.dart';
import '../services/building_awareness_service.dart';
import '../services/map_tile_cache_service.dart';
import '../services/rssi_triangulation_service.dart';
import '../services/storage_service.dart';
import '../theme/mesh_theme.dart';
import '../utils/route_transitions.dart';
import '../connector/meshcore_connector.dart';
import '../widgets/app_bar.dart';
import '../widgets/map_location_picker.dart';
import '../widgets/mesh_ui.dart';
import '../widgets/path_map_scaffold.dart';
import '../widgets/quick_switch_bar.dart';

/// RSSI triangulation survey: walk to test points, ping the target several
/// times, average the RSSI, and solve for the target's likely location on a
/// terrain- and building-aware likelihood grid (the location-lab model).
/// Every point is saved as it is captured.
class RssiTriangulationScreen extends StatefulWidget {
  final String title;

  const RssiTriangulationScreen({super.key, required this.title});

  @override
  State<RssiTriangulationScreen> createState() =>
      _RssiTriangulationScreenState();
}

class _RssiTriangulationScreenState extends State<RssiTriangulationScreen> {
  static const List<int> _gridSizes = [21, 41, 61];
  static const List<double> _halfWidthKilometers = [0.5, 1, 2, 5];
  static const List<int> _pingCounts = [3, 5, 8];
  static const double _labelZoomThreshold = kPathMapLabelZoomThreshold;
  static const Color _regionCoreColor = Color(0xFFFBB935);
  static const Color _regionWideColor = Color(0xFF467CF5);
  static const Color _peakColor = Color(0xFFE74C3C);

  final RssiTriangulationService _service = RssiTriangulationService(
    buildingService: BuildingAwarenessService(),
  );
  final StorageService _storage = StorageService();
  final MapController _mapController = MapController();
  final DraggableScrollableController _panelController =
      DraggableScrollableController();

  RssiTriangulationSession? _session;
  TriangulationResult? _result;
  TriangulationSettings _settings = const TriangulationSettings();
  int _gridSize = 41;
  double _halfWidthKm = 2;
  int _pingCount = 5;

  bool _solving = false;
  bool _pinging = false;
  int _pingRound = 0;
  String? _error;
  bool _networkError = false;
  bool _showHud = true;
  bool _showMarkerLabels = true;
  bool _didReceivePositionUpdate = false;
  bool _showTerrainLayer = true;
  List<RssiTriangulationSession> _savedSessions = [];

  @override
  void initState() {
    super.initState();
    _loadSavedSessions();
  }

  @override
  void dispose() {
    _mapController.dispose();
    _panelController.dispose();
    _service.dispose();
    super.dispose();
  }

  Future<void> _loadSavedSessions() async {
    final sessions = await _storage.loadRssiTriangulationSessions();
    if (!mounted) return;
    setState(() => _savedSessions = sessions);
  }

  LatLng? get _mapCenter {
    final points = _session?.points ?? const <RssiTestPoint>[];
    if (points.isNotEmpty) return points.last.latLng;
    final peak = _result?.peak;
    if (peak != null) return peak;
    return null;
  }

  Future<void> _pickTarget() async {
    final contacts = context.read<MeshCoreConnector>().contacts;
    final selected = await showModalBottomSheet<Contact>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: Text(
                contacts.isEmpty
                    ? context.l10n.rssiTriNoContacts
                    : context.l10n.rssiTriPickTarget,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            for (final contact in contacts)
              ListTile(
                leading: const Icon(Icons.center_focus_weak),
                title: Text(contact.name),
                subtitle: Text(
                  '${contact.typeLabel(context.l10n)} • '
                  '${contact.publicKeyHex.substring(0, math.min(8, contact.publicKeyHex.length)).toUpperCase()}',
                ),
                onTap: () => Navigator.pop(sheetContext, contact),
              ),
          ],
        ),
      ),
    );
    if (selected == null || !mounted) return;
    final session = RssiTriangulationSession(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      targetKeyHex: selected.publicKeyHex,
      targetName: selected.name,
    );
    setState(() {
      _session = session;
      _result = null;
      _error = null;
    });
    await _storage.saveRssiTriangulationSession(session);
    _loadSavedSessions();
  }

  Future<List<int>> _pingTarget() async {
    final session = _session;
    if (session == null) return [];
    final connector = context.read<MeshCoreConnector>();
    final samples = <int>[];
    for (int round = 0; round < _pingCount; round++) {
      if (!mounted) break;
      setState(() => _pingRound = round + 1);
      final stream = connector.discoverNearbyNodes(
        timeout: const Duration(seconds: 10),
      );
      await for (final response in stream) {
        if (session.targetKeyHex.startsWith(response.publicKeyHex)) {
          samples.add(response.rssi);
        }
      }
    }
    return samples;
  }

  Future<void> _addPointAtCurrentLocation() async {
    if (_pinging) return;
    final position = await fetchPhonePosition();
    if (!mounted) return;
    if (position == null) {
      setState(() => _error = context.l10n.rssiTriLocationFailed);
      return;
    }
    setState(() {
      _pinging = true;
      _pingRound = 0;
      _error = null;
    });
    List<int> samples;
    try {
      samples = await _pingTarget();
    } catch (e) {
      if (mounted) {
        setState(() {
          _pinging = false;
          _networkError = _isNetworkError(e);
          _error = _networkError
              ? context.l10n.losErrorNoInternet
              : context.l10n.rssiTriRunFailed(e.toString());
        });
      }
      return;
    }
    if (!mounted) return;
    final session = _session;
    if (session == null) return;
    if (samples.isEmpty) {
      setState(() {
        _pinging = false;
        _error = context.l10n.rssiTriPingNoReply;
      });
      return;
    }
    final point = RssiTestPoint(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      label: context.l10n.rssiTriPointLabel(session.points.length + 1),
      latitude: position.latitude,
      longitude: position.longitude,
      rssiSamples: samples,
    );
    session.points.add(point);
    setState(() => _pinging = false);
    await _storage.saveRssiTriangulationSession(session);
    if (!mounted) return;
    _loadSavedSessions();
    _solve();
  }

  Future<void> _addManualPoint(LatLng mapPoint) async {
    final session = _session;
    if (session == null) return;
    final rssi = await showDialog<int>(
      context: context,
      builder: (dialogContext) => _ManualRssiDialog(
        title: context.l10n.rssiTriMeasuredRssiTitle,
        hint: context.l10n.rssiTriMeasuredRssiHint,
      ),
    );
    if (rssi == null || !mounted || !identical(_session, session)) return;
    final point = RssiTestPoint(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      label: context.l10n.rssiTriPointLabel(session.points.length + 1),
      latitude: mapPoint.latitude,
      longitude: mapPoint.longitude,
      rssiSamples: [rssi],
      manual: true,
    );
    session.points.add(point);
    setState(() => _error = null);
    await _storage.saveRssiTriangulationSession(session);
    if (!mounted) return;
    _loadSavedSessions();
    _solve();
  }

  Future<void> _repintPoint(RssiTestPoint point) async {
    if (_pinging) return;
    setState(() {
      _pinging = true;
      _pingRound = 0;
      _error = null;
    });
    List<int> samples;
    try {
      samples = await _pingTarget();
    } catch (e) {
      if (mounted) {
        setState(() {
          _pinging = false;
          _networkError = _isNetworkError(e);
          _error = _networkError
              ? context.l10n.losErrorNoInternet
              : context.l10n.rssiTriRunFailed(e.toString());
        });
      }
      return;
    }
    if (!mounted) return;
    final session = _session;
    if (session == null) return;
    if (samples.isNotEmpty) {
      session.points[session.points.indexOf(point)] = RssiTestPoint(
        id: point.id,
        label: point.label,
        latitude: point.latitude,
        longitude: point.longitude,
        rssiSamples: samples,
        measuredAt: point.measuredAt,
      );
    }
    setState(() => _pinging = false);
    await _storage.saveRssiTriangulationSession(session);
    if (!mounted) return;
    _loadSavedSessions();
    _solve();
  }

  void _deletePoint(RssiTestPoint point) {
    final session = _session;
    if (session == null) return;
    session.points.remove(point);
    setState(() => _error = null);
    _storage.saveRssiTriangulationSession(session);
    _loadSavedSessions();
    _solve();
  }

  Future<void> _saveCurrentSession() async {
    final session = _session;
    if (session == null) return;
    await _storage.saveRssiTriangulationSession(session);
    if (!mounted) return;
    _loadSavedSessions();
  }

  Future<void> _solve() async {
    final session = _session;
    if (session == null) return;
    if (session.measuredPointCount < 3) {
      setState(() => _error = context.l10n.rssiTriNeedPoints);
      return;
    }
    final center = _mapCenter ?? session.points.last.latLng;
    setState(() {
      _solving = true;
      _error = null;
    });
    try {
      final result = await _service.solve(
        points: session.points,
        center: center,
        halfWidthMeters: _halfWidthKm * 1000.0,
        gridSize: _gridSize,
        settings: _settings,
      );
      if (!mounted) return;
      setState(() {
        _result = result;
        _networkError = false;
      });
    } catch (e) {
      if (!mounted) return;
      final isNetwork = _isNetworkError(e);
      setState(() {
        _networkError = isNetwork;
        _error = isNetwork
            ? context.l10n.losErrorNoInternet
            : context.l10n.rssiTriRunFailed(e.toString());
      });
    } finally {
      if (mounted) setState(() => _solving = false);
    }
  }

  static bool _isNetworkError(Object error) {
    if (error is http.ClientException || error is TimeoutException) {
      return true;
    }
    final text = '${error.runtimeType} $error';
    return text.contains('SocketException') ||
        text.contains('Failed host lookup') ||
        text.contains('Network is unreachable');
  }

  @override
  Widget build(BuildContext context) {
    final tileCache = context.watch<MapTileCacheService>();
    final session = _session;
    final mapPoints = <LatLng>[
      for (final p in session?.points ?? const <RssiTestPoint>[]) p.latLng,
      if (_result?.peak != null) _result!.peak!,
    ];
    final initialCenter = mapPoints.isNotEmpty
        ? mapPoints.first
        : plausibleSelfPoint(context.read<MeshCoreConnector>()) ??
              const LatLng(0, 0);
    final bounds = mapPoints.length > 1
        ? LatLngBounds.fromPoints(mapPoints)
        : null;
    final initialZoom = mapPoints.length > 1 ? 13.0 : 10.0;
    if (!_didReceivePositionUpdate) {
      _showMarkerLabels = initialZoom >= _labelZoomThreshold;
    }

    return Scaffold(
      appBar: AppBar(
        title: AppBarTitle(widget.title),
        centerTitle: true,
        actions: [
          PopupMenuButton<String>(
            onSelected: (value) {
              if (value == 'new') _pickTarget();
              if (value == 'clear') {
                setState(() {
                  _session = null;
                  _result = null;
                  _error = null;
                });
              }
            },
            itemBuilder: (context) => [
              PopupMenuItem(
                value: 'new',
                child: MeshMenuItemRow(
                  icon: Icons.center_focus_weak,
                  label: context.l10n.rssiTriNewSurvey,
                ),
              ),
              PopupMenuItem(
                value: 'clear',
                enabled: _session != null,
                child: MeshMenuItemRow(
                  icon: Icons.delete_outline,
                  label: context.l10n.losClearAllPoints,
                ),
              ),
            ],
          ),
        ],
      ),
      floatingActionButton: session == null
          ? null
          : FloatingActionButton.extended(
              onPressed: _pinging ? null : _addPointAtCurrentLocation,
              icon: const Icon(Icons.add_location_alt),
              label: Text(context.l10n.rssiTriAddFromGps),
            ),
      body: Stack(
        children: [
          FlutterMap(
            mapController: _mapController,
            options: buildPathMapOptions(
              initialCenter: initialCenter,
              initialZoom: initialZoom,
              bounds: bounds,
              onLongPress: (_, point) => _addManualPoint(point),
              onSecondaryTap: (_, point) => _addManualPoint(point),
              onPositionChanged: (camera, hasGesture) {
                final shouldShow = camera.zoom >= _labelZoomThreshold;
                if (!_didReceivePositionUpdate ||
                    shouldShow != _showMarkerLabels) {
                  setState(() {
                    _didReceivePositionUpdate = true;
                    _showMarkerLabels = shouldShow;
                  });
                }
              },
            ),
            children: [
              tileCache.buildTileLayer(
                context,
                opacity: _showTerrainLayer ? 1 : 0.72,
              ),
              PolygonLayer(polygons: _buildOverlays()),
              MarkerLayer(markers: _buildMarkers()),
            ],
          ),
          _buildStatusBanner(),
          _buildMapControlRail(),
          if (_showHud)
            DraggableScrollableSheet(
              controller: _panelController,
              initialChildSize: 0.43,
              minChildSize: 0.14,
              maxChildSize: 0.88,
              snap: true,
              snapSizes: const [0.14, 0.43, 0.88],
              builder: (context, scrollController) => Theme(
                data: MeshTheme.dark(),
                child: _buildControlPanel(scrollController),
              ),
            ),
          if (_solving || _pinging)
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: LinearProgressIndicator(
                color: LosPalette.selected,
                backgroundColor: LosPalette.chartBackground,
              ),
            ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        top: false,
        child: QuickSwitchBar(
          selectedIndex: 2,
          onDestinationSelected: (index) => _handleQuickSwitch(index, context),
          contactsUnreadCount: context
              .read<MeshCoreConnector>()
              .getTotalContactsUnreadCount(),
          channelsUnreadCount: context
              .read<MeshCoreConnector>()
              .getTotalChannelsUnreadCount(),
          highContrast: true,
        ),
      ),
    );
  }

  Widget _buildStatusBanner() {
    return Positioned(
      top: 10,
      left: 12,
      right: 12,
      child: Material(
        color: LosPalette.panelDark,
        borderRadius: BorderRadius.circular(MeshRadii.md),
        shadowColor: LosPalette.shadow,
        elevation: 4,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              const Icon(
                Icons.location_searching,
                color: LosPalette.selected,
                size: 20,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _statusText(),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: LosPalette.text,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (_networkError && !_solving && !_pinging) ...[
                const SizedBox(width: 6),
                TextButton(
                  onPressed: _solve,
                  style: TextButton.styleFrom(
                    foregroundColor: LosPalette.selected,
                    minimumSize: const Size(48, 48),
                  ),
                  child: Text(context.l10n.common_retry),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  String _statusText() {
    if (_pinging) {
      return context.l10n.rssiTriPinging(_pingRound, _pingCount);
    }
    if (_solving) return context.l10n.rssiTriSolving;
    if (_error != null) return _error!;
    final session = _session;
    if (session == null) return context.l10n.rssiTriPickTarget;
    final peak = _result?.peak;
    if (peak == null) return context.l10n.rssiTriAddHint;
    return context.l10n.rssiTriPeak(
      peak.latitude.toStringAsFixed(5),
      peak.longitude.toStringAsFixed(5),
    );
  }

  Widget _buildMapControlRail() {
    return Positioned(
      right: 12,
      top: 92,
      child: Material(
        color: LosPalette.panelDark,
        borderRadius: BorderRadius.circular(MeshRadii.md),
        clipBehavior: Clip.antiAlias,
        elevation: 4,
        shadowColor: LosPalette.shadow,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              color: LosPalette.text,
              icon: const Icon(Icons.add),
              tooltip: context.l10n.map_zoomIn,
              onPressed: () => zoomMapBy(_mapController, 1),
            ),
            IconButton(
              color: LosPalette.text,
              icon: const Icon(Icons.remove),
              tooltip: context.l10n.map_zoomOut,
              onPressed: () => zoomMapBy(_mapController, -1),
            ),
            IconButton(
              color: LosPalette.text,
              icon: const Icon(Icons.center_focus_strong),
              tooltip: context.l10n.map_centerMap,
              onPressed: () => resetMapView(
                _mapController,
                bounds: null,
                center: _mapCenter,
                zoom: 12,
              ),
            ),
            IconButton(
              color: _showTerrainLayer
                  ? LosPalette.selected
                  : LosPalette.textMuted,
              icon: const Icon(Icons.layers_outlined),
              tooltip: context.l10n.losMapDetailTooltip,
              onPressed: () =>
                  setState(() => _showTerrainLayer = !_showTerrainLayer),
            ),
            IconButton(
              color: _showHud ? LosPalette.selected : LosPalette.text,
              icon: Icon(
                _showHud ? Icons.keyboard_arrow_down : Icons.analytics_outlined,
              ),
              tooltip: _showHud
                  ? context.l10n.coverageHidePanelTooltip
                  : context.l10n.coverageShowPanelTooltip,
              onPressed: () => setState(() => _showHud = !_showHud),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildControlPanel(ScrollController scrollController) {
    final session = _session;
    return Material(
      color: LosPalette.panelDark,
      borderRadius: const BorderRadius.vertical(
        top: Radius.circular(MeshRadii.lg),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListView(
        controller: scrollController,
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
        children: [
          Center(
            child: Container(
              width: 44,
              height: 5,
              decoration: BoxDecoration(
                color: LosPalette.textMuted.withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(99),
              ),
            ),
          ),
          const SizedBox(height: 10),
          _buildLegend(),
          const SizedBox(height: 10),
          if (session == null)
            FilledButton.icon(
              onPressed: _pickTarget,
              icon: const Icon(Icons.center_focus_weak),
              label: Text(context.l10n.rssiTriPickTarget),
            )
          else ...[
            _buildTargetRow(session),
            const SizedBox(height: 10),
            _buildSettings(),
            const SizedBox(height: 10),
            for (final point in session.points) _buildPointRow(point),
            const SizedBox(height: 10),
            FilledButton.icon(
              onPressed: _solving || _pinging ? null : _solve,
              icon: const Icon(Icons.calculate_outlined),
              label: Text(context.l10n.rssiTriSolve),
            ),
            const SizedBox(height: 6),
            TextButton.icon(
              onPressed: _saveCurrentSession,
              icon: const Icon(Icons.save_outlined),
              label: Text(context.l10n.common_save),
            ),
          ],
          const SizedBox(height: 10),
          _buildSavedSessions(),
          const SizedBox(height: 6),
          Text(
            context.l10n.losElevationAttribution,
            style: const TextStyle(color: LosPalette.textMuted, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _buildLegend() {
    return Wrap(
      spacing: 14,
      runSpacing: 6,
      children: [
        _legendEntry(_peakColor, context.l10n.rssiTriLegendPeak),
        _legendEntry(_regionCoreColor, context.l10n.rssiTriLegendCore),
        _legendEntry(_regionWideColor, context.l10n.rssiTriLegendWide),
        _legendEntry(LosPalette.clear, context.l10n.rssiTriLegendPoints),
      ],
    );
  }

  Widget _legendEntry(Color color, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 12,
          height: 12,
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(2),
            border: Border.all(color: color),
          ),
        ),
        const SizedBox(width: 6),
        Text(
          label,
          style: const TextStyle(color: LosPalette.text, fontSize: 12),
        ),
      ],
    );
  }

  Widget _buildTargetRow(RssiTriangulationSession session) {
    return Row(
      children: [
        const Icon(Icons.center_focus_weak, color: LosPalette.selected),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                session.targetName,
                style: const TextStyle(
                  color: LosPalette.text,
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                ),
              ),
              Text(
                context.l10n.rssiTriMeasuredPoints(session.measuredPointCount),
                style: const TextStyle(
                  color: LosPalette.textMuted,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
        IconButton(
          icon: const Icon(Icons.swap_horiz),
          tooltip: context.l10n.rssiTriNewSurvey,
          onPressed: _pickTarget,
        ),
      ],
    );
  }

  Widget _buildSettings() {
    final isImperial =
        context.watch<AppSettingsService>().settings.unitSystem ==
        UnitSystem.imperial;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: _dropdownTile<int>(
                value: _pingCount,
                items: {
                  for (final c in _pingCounts)
                    c: context.l10n.rssiTriPingCountValue(c),
                },
                onChanged: (v) => setState(() => _pingCount = v),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _dropdownTile<int>(
                value: _gridSize,
                items: {for (final g in _gridSizes) g: '$g x $g'},
                onChanged: (v) => setState(() => _gridSize = v),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: _dropdownTile<double>(
                value: _halfWidthKm,
                items: {
                  for (final km in _halfWidthKilometers)
                    km: isImperial
                        ? '${(km * 0.621371).toStringAsFixed(1)} mi'
                        : '$km km',
                },
                onChanged: (v) => setState(() => _halfWidthKm = v),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Slider(
                value: _settings.txPowerDbm,
                min: 5,
                max: 30,
                divisions: 25,
                label: '${_settings.txPowerDbm.round()} dBm',
                onChanged: (v) => setState(
                  () => _settings = TriangulationSettings(
                    frequencyMHz: _settings.frequencyMHz,
                    txPowerDbm: v,
                    sigmaDb: _settings.sigmaDb,
                    antennaHeightMeters: _settings.antennaHeightMeters,
                    useTerrain: _settings.useTerrain,
                    useBuildings: _settings.useBuildings,
                    terrainResolutionMeters: _settings.terrainResolutionMeters,
                    pathStepMeters: _settings.pathStepMeters,
                    buildingLossPerMeterDb: _settings.buildingLossPerMeterDb,
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
        Row(
          children: [
            Expanded(
              child: Text(
                context.l10n.rssiTriTxPower(_settings.txPowerDbm.round()),
                style: const TextStyle(
                  color: LosPalette.textMuted,
                  fontSize: 12,
                ),
              ),
            ),
          ],
        ),
        Row(
          children: [
            Expanded(
              child: Slider(
                value: _settings.sigmaDb,
                min: 3,
                max: 15,
                divisions: 12,
                label: '${_settings.sigmaDb.round()} dB',
                onChanged: (v) => setState(
                  () => _settings = TriangulationSettings(
                    frequencyMHz: _settings.frequencyMHz,
                    txPowerDbm: _settings.txPowerDbm,
                    sigmaDb: v,
                    antennaHeightMeters: _settings.antennaHeightMeters,
                    useTerrain: _settings.useTerrain,
                    useBuildings: _settings.useBuildings,
                    terrainResolutionMeters: _settings.terrainResolutionMeters,
                    pathStepMeters: _settings.pathStepMeters,
                    buildingLossPerMeterDb: _settings.buildingLossPerMeterDb,
                  ),
                ),
              ),
            ),
            SizedBox(
              width: 90,
              child: Text(
                context.l10n.rssiTriSigma(_settings.sigmaDb.round()),
                style: const TextStyle(
                  color: LosPalette.textMuted,
                  fontSize: 12,
                ),
              ),
            ),
          ],
        ),
        Row(
          children: [
            Expanded(
              child: SwitchListTile(
                value: _settings.useTerrain,
                title: Text(
                  context.l10n.rssiTriTerrainToggle,
                  style: const TextStyle(fontSize: 13),
                ),
                activeThumbColor: LosPalette.selected,
                contentPadding: EdgeInsets.zero,
                onChanged: (v) => setState(
                  () => _settings = TriangulationSettings(
                    frequencyMHz: _settings.frequencyMHz,
                    txPowerDbm: _settings.txPowerDbm,
                    sigmaDb: _settings.sigmaDb,
                    antennaHeightMeters: _settings.antennaHeightMeters,
                    useTerrain: v,
                    useBuildings: _settings.useBuildings,
                    terrainResolutionMeters: _settings.terrainResolutionMeters,
                    pathStepMeters: _settings.pathStepMeters,
                    buildingLossPerMeterDb: _settings.buildingLossPerMeterDb,
                  ),
                ),
              ),
            ),
            Expanded(
              child: SwitchListTile(
                value: _settings.useBuildings,
                title: Text(
                  context.l10n.rssiTriBuildingsToggle,
                  style: const TextStyle(fontSize: 13),
                ),
                activeThumbColor: LosPalette.selected,
                contentPadding: EdgeInsets.zero,
                onChanged: (v) => setState(
                  () => _settings = TriangulationSettings(
                    frequencyMHz: _settings.frequencyMHz,
                    txPowerDbm: _settings.txPowerDbm,
                    sigmaDb: _settings.sigmaDb,
                    antennaHeightMeters: _settings.antennaHeightMeters,
                    useTerrain: _settings.useTerrain,
                    useBuildings: v,
                    terrainResolutionMeters: _settings.terrainResolutionMeters,
                    pathStepMeters: _settings.pathStepMeters,
                    buildingLossPerMeterDb: _settings.buildingLossPerMeterDb,
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _dropdownTile<T>({
    required T value,
    required Map<T, String> items,
    required ValueChanged<T> onChanged,
  }) {
    return DropdownButtonHideUnderline(
      child: DropdownButton<T>(
        value: value,
        isExpanded: true,
        dropdownColor: LosPalette.panelDark,
        style: const TextStyle(color: LosPalette.text, fontSize: 13),
        items: [
          for (final entry in items.entries)
            DropdownMenuItem(value: entry.key, child: Text(entry.value)),
        ],
        onChanged: (v) {
          if (v != null) onChanged(v);
        },
      ),
    );
  }

  Widget _buildPointRow(RssiTestPoint point) {
    final avg = point.avgRssiDbm;
    final coords =
        '${point.latitude.toStringAsFixed(5)}, ${point.longitude.toStringAsFixed(5)}';
    final subtitle = point.manual
        ? context.l10n.rssiTriPointManual(
            coords,
            avg?.toStringAsFixed(0) ?? '--',
          )
        : context.l10n.rssiTriPointStats(
            coords,
            avg?.toStringAsFixed(1) ?? '--',
            point.sampleCount,
            (point.spreadDb ?? 0).toStringAsFixed(1),
          );
    return Row(
      children: [
        Container(
          width: 12,
          height: 12,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: MeshTheme.rssiColor(avg?.round()),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                point.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: LosPalette.text,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
              Text(
                subtitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: LosPalette.textMuted,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
        IconButton(
          icon: const Icon(Icons.wifi_tethering),
          tooltip: context.l10n.rssiTriRepintTooltip,
          onPressed: point.manual ? null : () => _repintPoint(point),
        ),
        IconButton(
          icon: const Icon(Icons.delete_outline),
          tooltip: context.l10n.common_delete,
          onPressed: () => _deletePoint(point),
        ),
      ],
    );
  }

  Widget _buildSavedSessions() {
    if (_savedSessions.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          context.l10n.rssiTriSavedSessions,
          style: const TextStyle(
            color: LosPalette.text,
            fontSize: 13,
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 4),
        for (final session in _savedSessions)
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.terrain_outlined, size: 20),
            title: Text(
              session.targetName,
              style: const TextStyle(fontSize: 13),
            ),
            subtitle: Text(
              context.l10n.rssiTriSessionSummary(
                session.points.length,
                session.updatedAt.toLocal().toString().substring(0, 16),
              ),
              style: const TextStyle(fontSize: 12),
            ),
            trailing: IconButton(
              icon: const Icon(Icons.delete_outline, size: 20),
              tooltip: context.l10n.common_delete,
              onPressed: () async {
                await context
                    .read<StorageService>()
                    .deleteRssiTriangulationSession(session.id);
                if (!mounted) return;
                _loadSavedSessions();
              },
            ),
            onTap: () {
              setState(() {
                _session = session;
                _result = null;
                _error = null;
              });
              _solve();
            },
          ),
      ],
    );
  }

  List<Polygon> _buildOverlays() {
    final result = _result;
    if (result == null) return const [];
    final polygons = <Polygon>[];
    for (final region in result.regions) {
      if (region.outline.length < 3) continue;
      final color = region.rank == 1 ? _regionCoreColor : _regionWideColor;
      polygons.add(
        Polygon(
          points: region.outline,
          color: color.withValues(alpha: region.rank == 1 ? 0.30 : 0.18),
          borderStrokeWidth: 2,
          borderColor: color,
        ),
      );
    }
    final session = _session;
    if (session != null) {
      for (final point in session.points) {
        final avg = point.avgRssiDbm;
        if (avg == null) continue;
        final radius = RssiTriangulationService.freeSpaceDistanceMeters(
          rssiDbm: avg,
          txPowerDbm: _settings.txPowerDbm,
          frequencyMHz: _settings.frequencyMHz,
        );
        polygons.add(
          Polygon(
            points: _circleRing(point.latLng, radius, 48),
            color: LosPalette.clear.withValues(alpha: 0.04),
            borderStrokeWidth: 1,
            borderColor: LosPalette.clear.withValues(alpha: 0.45),
          ),
        );
      }
    }
    return polygons;
  }

  List<Marker> _buildMarkers() {
    final markers = <Marker>[];
    final session = _session;
    if (session == null) return markers;
    for (final point in session.points) {
      final avg = point.avgRssiDbm;
      markers.add(
        Marker(
          point: point.latLng,
          width: 44,
          height: 44,
          child: IgnorePointer(
            child: Center(
              child: Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: LosPalette.panelDark.withValues(alpha: 0.9),
                  border: Border.all(
                    color: MeshTheme.rssiColor(avg?.round()),
                    width: 2.5,
                  ),
                ),
                child: Icon(
                  point.manual ? Icons.edit_note : Icons.wifi_tethering,
                  color: MeshTheme.rssiColor(avg?.round()),
                  size: 17,
                ),
              ),
            ),
          ),
        ),
      );
      if (_showMarkerLabels) {
        markers.add(
          Marker(
            point: point.latLng,
            width: 130,
            height: 24,
            alignment: Alignment.topCenter,
            child: IgnorePointer(
              child: Transform.translate(
                offset: const Offset(0, -20),
                child: FittedBox(
                  fit: BoxFit.contain,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: LosPalette.panelDark,
                      borderRadius: BorderRadius.circular(MeshRadii.xs),
                      border: Border.all(color: LosPalette.border),
                    ),
                    alignment: Alignment.center,
                    child: Text(
                      '${point.label} • ${avg?.toStringAsFixed(0) ?? '--'} dBm',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MeshTheme.mono(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: LosPalette.text,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      }
    }
    final peak = _result?.peak;
    if (peak != null) {
      markers.add(
        Marker(
          point: peak,
          width: 56,
          height: 56,
          child: IgnorePointer(
            child: Center(
              child: Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: _peakColor.withValues(alpha: 0.92),
                  border: Border.all(color: LosPalette.text, width: 2),
                  boxShadow: const [
                    BoxShadow(
                      color: LosPalette.shadow,
                      blurRadius: 8,
                      offset: Offset(0, 2),
                    ),
                  ],
                ),
                child: const Icon(
                  Icons.center_focus_strong,
                  color: LosPalette.text,
                  size: 22,
                ),
              ),
            ),
          ),
        ),
      );
    }
    return markers;
  }

  static List<LatLng> _circleRing(
    LatLng center,
    double radiusMeters,
    int steps,
  ) {
    const earthRadius = 6371000.0;
    final ring = <LatLng>[];
    final angular = radiusMeters / earthRadius;
    final lat1 = center.latitude * math.pi / 180;
    final lon1 = center.longitude * math.pi / 180;
    for (int i = 0; i < steps; i++) {
      final bearing = i * 2 * math.pi / steps;
      final sinLat2 =
          math.sin(lat1) * math.cos(angular) +
          math.cos(lat1) * math.sin(angular) * math.cos(bearing);
      final lat2 = math.asin(sinLat2.clamp(-1.0, 1.0));
      final y = math.sin(bearing) * math.sin(angular) * math.cos(lat1);
      final x = math.cos(angular) - math.sin(lat1) * sinLat2;
      final lon2 = lon1 + math.atan2(y, x);
      ring.add(
        LatLng(
          lat2 * 180 / math.pi,
          ((lon2 * 180 / math.pi) + 540) % 360 - 180,
        ),
      );
    }
    return ring;
  }

  void _handleQuickSwitch(int index, BuildContext context) {
    FocusManager.instance.primaryFocus?.unfocus();
    if (index == 2) {
      Navigator.pop(context);
      return;
    }
    switch (index) {
      case 0:
        Navigator.pushReplacement(
          context,
          buildQuickSwitchRoute(const ContactsScreen(hideBackButton: true)),
        );
        break;
      case 1:
        Navigator.pushReplacement(
          context,
          buildQuickSwitchRoute(const ChannelsScreen(hideBackButton: true)),
        );
        break;
    }
  }
}

class _ManualRssiDialog extends StatefulWidget {
  final String title;
  final String hint;

  const _ManualRssiDialog({required this.title, required this.hint});

  @override
  State<_ManualRssiDialog> createState() => _ManualRssiDialogState();
}

class _ManualRssiDialogState extends State<_ManualRssiDialog> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        keyboardType: const TextInputType.numberWithOptions(signed: true),
        decoration: InputDecoration(labelText: widget.hint),
        autofocus: true,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(context.l10n.common_cancel),
        ),
        TextButton(
          onPressed: () {
            final value = int.tryParse(_controller.text.trim());
            Navigator.pop(context, value);
          },
          child: Text(context.l10n.common_save),
        ),
      ],
    );
  }
}
