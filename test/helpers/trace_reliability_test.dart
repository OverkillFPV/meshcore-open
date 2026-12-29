import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/helpers/trace_reliability.dart';

void main() {
  group('reliabilityDelayMs', () {
    test('is the normal command delay plus 50%', () {
      expect(reliabilityDelayMs(1000), 1500);
      expect(reliabilityDelayMs(0), 0);
      expect(reliabilityDelayMs(200), 300);
    });

    test('rounds the scaled delay to a whole millisecond', () {
      expect(reliabilityDelayMs(101), 152); // 151.5
    });
  });

  group('summarizeTraceResults', () {
    test('averages latency over successful attempts only', () {
      final summary = summarizeTraceResults([
        TraceAttemptResult(attempt: 1, success: true, latencyMs: 1000),
        TraceAttemptResult(attempt: 2, success: true, latencyMs: 2000),
        TraceAttemptResult(attempt: 3, success: false),
        TraceAttemptResult(attempt: 4, success: true, latencyMs: 3000),
      ]);
      expect(summary.attempts, 4);
      expect(summary.successes, 3);
      expect(summary.averageLatencyMs, 2000);
      expect(summary.minLatencyMs, 1000);
      expect(summary.maxLatencyMs, 3000);
    });

    test('reports success count of zero with no latency data', () {
      final summary = summarizeTraceResults([
        TraceAttemptResult(attempt: 1, success: false),
        TraceAttemptResult(attempt: 2, success: false),
      ]);
      expect(summary.attempts, 2);
      expect(summary.successes, 0);
      expect(summary.averageLatencyMs, isNull);
      expect(summary.minLatencyMs, isNull);
      expect(summary.maxLatencyMs, isNull);
    });

    test('rounds the average', () {
      final summary = summarizeTraceResults([
        TraceAttemptResult(attempt: 1, success: true, latencyMs: 1000),
        TraceAttemptResult(attempt: 2, success: true, latencyMs: 1001),
      ]);
      expect(summary.averageLatencyMs, 1001);
    });
  });
}
