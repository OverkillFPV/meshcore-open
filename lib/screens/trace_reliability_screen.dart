import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../connector/meshcore_connector.dart';
import '../connector/meshcore_protocol.dart';
import '../helpers/path_helper.dart';
import '../helpers/path_trace_input.dart';
import '../helpers/trace_reliability.dart';
import '../l10n/l10n.dart';
import '../theme/mesh_theme.dart';
import '../widgets/app_bar.dart';
import '../widgets/mesh_ui.dart';
import '../widgets/path_editor_sheet.dart';

class TraceReliabilityScreen extends StatefulWidget {
  final String? initialText;

  const TraceReliabilityScreen({super.key, this.initialText});

  static void open(BuildContext context, {String? initialText}) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => TraceReliabilityScreen(initialText: initialText),
      ),
    );
  }

  @override
  State<TraceReliabilityScreen> createState() => _TraceReliabilityScreenState();
}

class _TraceReliabilityScreenState extends State<TraceReliabilityScreen> {
  static const int defaultAttempts = 10;

  late final TextEditingController _routeController;
  late final TextEditingController _attemptsController;

  StreamSubscription<Uint8List>? _frameSubscription;
  Completer<TraceAttemptResult>? _pending;

  bool _running = false;
  int _currentAttempt = 0;
  int _totalAttempts = 0;
  final List<TraceAttemptResult> _results = [];

  // Tag of the in-flight attempt, used to match its response frames.
  int _pendingTag = -1;
  // Latency clock for the in-flight attempt, started at send.
  final Stopwatch _stopwatch = Stopwatch();
  // Response window (ms) for the in-flight attempt; the normal command delay
  // plus 50%, re-armed from the firmware estimate when the ack arrives.
  int _pendingWindowMs = 0;
  Timer? _windowTimer;

  @override
  void initState() {
    super.initState();
    _routeController = TextEditingController(text: widget.initialText ?? '');
    _attemptsController = TextEditingController(
      text: defaultAttempts.toString(),
    );
    _frameSubscription = Provider.of<MeshCoreConnector>(
      context,
      listen: false,
    ).receivedFrames.listen(_onFrame);
  }

  @override
  void dispose() {
    _windowTimer?.cancel();
    _frameSubscription?.cancel();
    _routeController.dispose();
    _attemptsController.dispose();
    super.dispose();
  }

  int _attemptsCount() {
    final parsed = int.tryParse(_attemptsController.text.trim());
    if (parsed == null || parsed < 1) return defaultAttempts;
    return parsed.clamp(1, 100).toInt();
  }

  String _example(int width) => width == 1
      ? 'A1,B2,C3'
      : width == 2
      ? 'A1B2,C3D4'
      : 'A1B2C3,D4E5F6';

  String? _errorText(PathTraceInputError error) {
    final l10n = context.l10n;
    switch (error) {
      case PathTraceInputError.empty:
        return null;
      case PathTraceInputError.invalidHex:
        return l10n.manualTrace_errorInvalidHex;
      case PathTraceInputError.oddLength:
        return l10n.manualTrace_errorOddLength;
      case PathTraceInputError.mixedWidths:
        return l10n.manualTrace_errorMixedWidths;
      case PathTraceInputError.unsupportedWidth:
        return l10n.manualTrace_errorUnsupportedWidth;
      case PathTraceInputError.tooManyHops:
        return l10n.manualTrace_errorTooManyHops(maxPathSize);
    }
  }

  int _traceFlagsForHashWidth(int traceHashByteWidth) {
    if (traceHashByteWidth <= 1) return 0;
    if (traceHashByteWidth == 2) return 1;
    return 2;
  }

  Uint8List? _tracePayload(PathTraceInput input, MeshCoreConnector connector) {
    final traceWidth = traceHashWidthFor(input.hopWidth);
    final bytes = <int>[];
    for (final hop in input.hops) {
      if (hop.length == traceWidth) {
        bytes.addAll(hop);
        continue;
      }
      final full = connector.allContactsUnfiltered
          .where((c) => c.publicKey.length >= traceWidth)
          .where((c) => listEquals(c.publicKey.sublist(0, hop.length), hop))
          .firstOrNull;
      if (full == null) return null;
      bytes.addAll(full.publicKey.sublist(0, traceWidth));
    }
    return Uint8List.fromList(bytes);
  }

  // Normal command delay for this path, scaled by reliabilityDelayMs (plus 50%).
  int _normalDelayMs(MeshCoreConnector connector, int pathLength) =>
      connector.calculateTimeout(pathLength: pathLength);

  Future<void> _pickRepeaters(
    MeshCoreConnector connector,
    PathTraceInput? input,
  ) async {
    final width = input?.hopWidth ?? connector.pathHashByteWidth;
    final result = await PathEditorSheet.show(
      context,
      availableContacts: connector.allContactsUnfiltered,
      initialPath: input?.bytes ?? const <int>[],
      pathHashByteWidth: width,
    );
    if (result == null || !mounted) return;
    _routeController.text = PathHelper.splitPathBytes(
      result,
      width,
    ).map(PathHelper.formatHopHex).join(',');
    setState(() {});
  }

  Future<void> _run() async {
    final connector = Provider.of<MeshCoreConnector>(context, listen: false);
    if (!connector.isConnected || _running) return;

    final parsed = PathTraceInputParser.parse(
      _routeController.text,
      connector.pathHashByteWidth,
    );
    final input = parsed.input;
    if (input == null) return;

    final traceWidth = traceHashWidthFor(input.hopWidth);
    final payload = _tracePayload(input, connector);
    if (payload == null) return;
    if (traceRequestHeaderBytes + payload.length > maxFrameSize) return;

    setState(() {
      _running = true;
      _results.clear();
      _totalAttempts = _attemptsCount();
      _currentAttempt = 0;
    });

    final baseTag = DateTime.now().millisecondsSinceEpoch & 0x7FFFFFFF;
    final flags = _traceFlagsForHashWidth(traceWidth);
    final normalDelayMs = _normalDelayMs(connector, input.hops.length);

    for (int i = 0; i < _totalAttempts && _running; i++) {
      setState(() => _currentAttempt = i + 1);
      final tag = (baseTag + i) & 0xFFFFFFFF;
      _pendingTag = tag;
      _pendingWindowMs = reliabilityDelayMs(normalDelayMs);
      final completer = Completer<TraceAttemptResult>();
      _pending = completer;

      _stopwatch
        ..reset()
        ..start();
      _armWindow();
      await connector.sendFrame(buildTraceReq(tag, 0, flags, payload: payload));

      late TraceAttemptResult result;
      try {
        result = await completer.future;
      } finally {
        _windowTimer?.cancel();
      }
      setState(() => _results.add(result));
    }

    setState(() {
      _running = false;
      _pending = null;
      _pendingTag = -1;
    });
  }

  void _stop() {
    setState(() => _running = false);
  }

  void _armWindow() {
    _windowTimer?.cancel();
    _windowTimer = Timer(Duration(milliseconds: _pendingWindowMs), () {
      _resolve(TraceAttemptResult(attempt: _currentAttempt, success: false));
    });
  }

  void _onFrame(Uint8List frame) {
    if (frame.isEmpty || _pendingTag < 0 || _pending == null) return;
    final code = frame[0];

    // RESP_CODE_SENT: [code][is_flood][ack hash x4][timeout x4]. The echoed ack
    // hash is the tag we sent; the timeout is the firmware's normal command
    // delay for this path, which becomes the response window once scaled.
    if (code == respCodeSent) {
      if (frame.length >= 10 && _tagAt(frame, 2)) {
        final reader = BufferReader(frame);
        reader.skipBytes(6);
        _pendingWindowMs = reliabilityDelayMs(reader.readUInt32LE());
        _armWindow();
      }
      return;
    }

    if (code == respCodeErr) {
      _resolve(TraceAttemptResult(attempt: _currentAttempt, success: false));
      return;
    }

    if (code == pushCodeTraceData && frame.length >= 12 && _tagAt(frame, 4)) {
      _resolve(
        TraceAttemptResult(
          attempt: _currentAttempt,
          success: true,
          latencyMs: _stopwatch.elapsedMilliseconds,
        ),
      );
    }
  }

  bool _tagAt(Uint8List frame, int offset) {
    for (var i = 0; i < 4; i++) {
      if (frame[offset + i] != ((_pendingTag >> (i * 8)) & 0xFF)) return false;
    }
    return true;
  }

  void _resolve(TraceAttemptResult result) {
    final completer = _pending;
    if (completer == null || completer.isCompleted) return;
    _windowTimer?.cancel();
    _stopwatch.stop();
    _pending = null;
    _pendingTag = -1;
    completer.complete(result);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final connector = context.watch<MeshCoreConnector>();
    final scheme = Theme.of(context).colorScheme;
    final parse = PathTraceInputParser.parse(
      _routeController.text,
      connector.pathHashByteWidth,
    );
    final errorText = parse.error != null ? _errorText(parse.error!) : null;
    final canRun = parse.isValid && connector.isConnected && !_running;

    return Scaffold(
      appBar: AppBar(
        title: AppBarTitle(l10n.traceReliability_menuItem),
        centerTitle: true,
        actions: [
          if (_running)
            IconButton(
              icon: const Icon(Icons.stop_circle_outlined),
              onPressed: _stop,
              tooltip: l10n.traceReliability_stop,
            ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            TextField(
              controller: _routeController,
              enabled: !_running,
              minLines: 2,
              maxLines: 4,
              autocorrect: false,
              enableSuggestions: false,
              textCapitalization: TextCapitalization.characters,
              keyboardType: TextInputType.visiblePassword,
              style: MeshTheme.mono(
                fontSize: 19,
                fontWeight: FontWeight.w700,
                color: scheme.onSurface,
              ),
              decoration: InputDecoration(
                labelText: l10n.traceReliability_inputLabel,
                helperText: l10n.traceReliability_helper(
                  _example(connector.pathHashByteWidth),
                ),
                helperMaxLines: 2,
                errorText: errorText,
                errorMaxLines: 3,
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _running
                  ? null
                  : () => _pickRepeaters(connector, parse.input),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size.fromHeight(48),
              ),
              icon: const Icon(Icons.route_outlined),
              label: Text(l10n.manualTrace_pickRepeaters),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _attemptsController,
                    enabled: !_running,
                    keyboardType: TextInputType.number,
                    style: MeshTheme.mono(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                    decoration: InputDecoration(
                      labelText: l10n.traceReliability_attemptsLabel,
                      helperText: l10n.traceReliability_attemptsHelper,
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              '${l10n.traceReliability_delayLabel}: '
              '${l10n.traceReliability_delayHelper}',
              style: TextStyle(fontSize: 14, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
            if (_running)
              Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Text(
                  l10n.traceReliability_running(
                    _currentAttempt,
                    _totalAttempts,
                  ),
                  style: TextStyle(fontSize: 15, color: scheme.onSurface),
                ),
              ),
            FilledButton.icon(
              onPressed: canRun ? _run : null,
              style: FilledButton.styleFrom(minimumSize: const Size(48, 52)),
              icon: const Icon(Icons.radar),
              label: Text(
                l10n.traceReliability_run,
                style: const TextStyle(fontSize: 16),
              ),
            ),
            if (!connector.isConnected) ...[
              const SizedBox(height: 8),
              Text(
                l10n.traceReliability_notConnected,
                style: TextStyle(fontSize: 14, color: scheme.error),
              ),
            ],
            if (_results.isNotEmpty) ...[
              const SizedBox(height: 24),
              _summaryCard(context, summarizeTraceResults(_results)),
              const SizedBox(height: 16),
              _resultsTable(context),
            ],
          ],
        ),
      ),
    );
  }

  Widget _summaryCard(BuildContext context, TraceReliabilitySummary summary) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    return MeshCard(
      margin: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.traceReliability_summaryTitle,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(height: 12),
          _summaryRow(
            context,
            l10n.traceReliability_successRate,
            l10n.traceReliability_countOf(summary.successes, summary.attempts),
          ),
          _summaryRow(
            context,
            l10n.traceReliability_averageLatency,
            summary.averageLatencyMs == null
                ? l10n.traceReliability_noLatencyData
                : l10n.traceReliability_latencyMs(summary.averageLatencyMs!),
          ),
          _summaryRow(
            context,
            l10n.traceReliability_minLatency,
            summary.minLatencyMs == null
                ? '—'
                : l10n.traceReliability_latencyMs(summary.minLatencyMs!),
          ),
          _summaryRow(
            context,
            l10n.traceReliability_maxLatency,
            summary.maxLatencyMs == null
                ? '—'
                : l10n.traceReliability_latencyMs(summary.maxLatencyMs!),
          ),
        ],
      ),
    );
  }

  Widget _summaryRow(BuildContext context, String label, String value) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(fontSize: 15, color: scheme.onSurfaceVariant),
            ),
          ),
          Text(
            value,
            style: MeshTheme.mono(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: scheme.onSurface,
            ),
          ),
        ],
      ),
    );
  }

  Widget _resultsTable(BuildContext context) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    return MeshCard(
      margin: EdgeInsets.zero,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.traceReliability_resultsTitle,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(height: 8),
          DataTable(
            columns: [
              DataColumn(label: Text(l10n.traceReliability_colAttempt)),
              DataColumn(label: Text(l10n.traceReliability_colLatency)),
              DataColumn(label: Text(l10n.traceReliability_colResult)),
            ],
            rows: [
              for (final r in _results)
                DataRow(
                  cells: [
                    DataCell(Text('${r.attempt}')),
                    DataCell(
                      Text(
                        r.latencyMs == null
                            ? '—'
                            : l10n.traceReliability_latencyMs(r.latencyMs!),
                        style: MeshTheme.mono(
                          fontSize: 14,
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                    DataCell(
                      Row(
                        children: [
                          Icon(
                            r.success ? Icons.check : Icons.close,
                            size: 18,
                            color: r.success
                                ? MeshPalette.signal
                                : MeshPalette.alert,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            r.success
                                ? l10n.traceReliability_resultSuccess
                                : l10n.traceReliability_resultTimeout,
                            style: TextStyle(
                              fontSize: 14,
                              color: r.success
                                  ? MeshPalette.signal
                                  : MeshPalette.alert,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ],
      ),
    );
  }
}
