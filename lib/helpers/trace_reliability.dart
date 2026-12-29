import 'dart:math';

/// Pure logic for the trace reliability tool: the per-attempt response delay
/// and the run aggregation. Kept free of Flutter so it can be unit tested.

/// Per-attempt response window: the normal command delay, plus 50%.
int reliabilityDelayMs(int normalDelayMs) => (normalDelayMs * 1.5).round();

class TraceAttemptResult {
  final int attempt;
  final bool success;

  /// Wall-clock milliseconds from send to reply; null when no reply arrived.
  final int? latencyMs;

  const TraceAttemptResult({
    required this.attempt,
    required this.success,
    this.latencyMs,
  });
}

class TraceReliabilitySummary {
  final int attempts;
  final int successes;
  final int? averageLatencyMs;
  final int? minLatencyMs;
  final int? maxLatencyMs;

  const TraceReliabilitySummary({
    required this.attempts,
    required this.successes,
    this.averageLatencyMs,
    this.minLatencyMs,
    this.maxLatencyMs,
  });
}

/// Aggregates run results. Latency statistics cover successful attempts only;
/// a timed-out attempt has no latency to average.
TraceReliabilitySummary summarizeTraceResults(
  List<TraceAttemptResult> results,
) {
  final successes = results.where((r) => r.success).toList();
  final latencies = successes.map((r) => r.latencyMs).whereType<int>().toList();

  if (latencies.isEmpty) {
    return TraceReliabilitySummary(
      attempts: results.length,
      successes: successes.length,
    );
  }

  final total = latencies.fold(0, (sum, l) => sum + l);
  return TraceReliabilitySummary(
    attempts: results.length,
    successes: successes.length,
    averageLatencyMs: (total / latencies.length).round(),
    minLatencyMs: latencies.reduce(min),
    maxLatencyMs: latencies.reduce(max),
  );
}
