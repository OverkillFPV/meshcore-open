typedef BatteryVoltageRange = ({int minMv, int maxMv});

typedef BatteryCellReading = ({
  int cellCount,
  int averageCellMillivolts,
  int percent,
});

BatteryVoltageRange batteryVoltageRange(String chemistry) {
  switch (chemistry) {
    case 'lifepo4':
      return (minMv: 2600, maxMv: 3650);
    case 'lipo':
    case 'lipo_curve':
      return (minMv: 3000, maxMv: 4200);
    case 'lipo_hv':
      return (minMv: 3000, maxMv: 4350);
    case 'lead_acid':
      return (minMv: 1750, maxMv: 2130);
    case 'nimh':
      return (minMv: 1000, maxMv: 1400);
    case 'lto':
      return (minMv: 1500, maxMv: 2850);
    case 'nmc':
    default:
      return (minMv: 3000, maxMv: 4200);
  }
}

// Resting voltage of a 1-cell LiPo against charge left, from a generic
// discharge table. A LiPo spends most of its charge between about 3.7 and
// 4.0 V, so a straight 3.0-4.2 V line reads far too high in the middle and
// drops off a cliff at the end. Points are (millivolts, percent), high to low.
const List<(int, int)> _lipoCurve = [
  (4200, 100),
  (4150, 95),
  (4110, 90),
  (4080, 85),
  (4020, 80),
  (3980, 75),
  (3950, 70),
  (3910, 65),
  (3870, 60),
  (3850, 55),
  (3840, 50),
  (3820, 45),
  (3800, 40),
  (3790, 35),
  (3770, 30),
  (3750, 25),
  (3730, 20),
  (3710, 15),
  (3690, 10),
  (3610, 5),
  (3270, 0),
];

int _percentFromCurve(int millivolts) {
  if (millivolts >= _lipoCurve.first.$1) return 100;
  if (millivolts <= _lipoCurve.last.$1) return 0;
  for (var i = 1; i < _lipoCurve.length; i++) {
    final (hiMv, hiPct) = _lipoCurve[i - 1];
    final (loMv, loPct) = _lipoCurve[i];
    if (millivolts >= loMv) {
      return (loPct + (millivolts - loMv) * (hiPct - loPct) / (hiMv - loMv))
          .round();
    }
  }
  return 0;
}

/// Estimate the charge left from a voltage reading.
///
/// [fullMv] is an optional per-device "this reading means full" reference.
/// Board voltage dividers often read a few percent low, so a full cell can
/// report e.g. 4080 mV. When set, readings are scaled so that [fullMv] lands
/// on the chemistry's top voltage. Scaling (not a fixed offset) matches how
/// an ADC gain error behaves across the range.
int estimateBatteryPercentFromMillivolts(
  int millivolts,
  String chemistry, {
  int? fullMv,
}) {
  final range = batteryVoltageRange(chemistry);
  var mv = millivolts;
  if (fullMv != null && fullMv > 0) {
    mv = (millivolts * range.maxMv / fullMv).round();
  }
  if (chemistry == 'lipo_curve') return _percentFromCurve(mv);
  if (mv <= range.minMv) return 0;
  if (mv >= range.maxMv) return 100;
  return (((mv - range.minMv) * 100) / (range.maxMv - range.minMv)).round();
}

int nominalCellMillivolts(String chemistry) {
  switch (chemistry) {
    case 'lifepo4':
      return 3200;
    case 'lipo_hv':
      return 3800;
    case 'lipo':
    case 'lipo_curve':
      return 3700;
    case 'lead_acid':
      return 2000;
    case 'nimh':
      return 1200;
    case 'lto':
      return 2400;
    case 'nmc':
    default:
      return 3600;
  }
}

/// Number of series cells a reported pack voltage implies for [chemistry].
/// A voltage at or below the nominal cell voltage is a single cell; above it,
/// the count is the nearest cell multiple, biased so a full pack never
/// rounds up into the next cell count.
int batteryCellCount(int millivolts, String chemistry) {
  final nominal = nominalCellMillivolts(chemistry);
  if (millivolts <= nominal) return 1;
  final range = batteryVoltageRange(chemistry);
  final byNominal = (millivolts / nominal).round();
  final byMax = (millivolts / range.maxMv).ceil();
  final count = byNominal < byMax ? byNominal : byMax;
  return count < 1 ? 1 : count;
}

/// Reads a pack voltage as [cellCount] series cells: the average cell
/// voltage and the remaining capacity percent for that cell count.
BatteryCellReading batteryReadingFromMillivolts(
  int millivolts,
  String chemistry,
) {
  final cellCount = batteryCellCount(millivolts, chemistry);
  final averageCellMillivolts = (millivolts / cellCount).round();
  return (
    cellCount: cellCount,
    averageCellMillivolts: averageCellMillivolts,
    percent: estimateCellPercentFromMillivolts(
      averageCellMillivolts,
      chemistry,
    ),
  );
}

int estimateCellPercentFromMillivolts(int cellMillivolts, String chemistry) {
  return estimateBatteryPercentFromMillivolts(cellMillivolts, chemistry);
}

int estimateBatteryPercentFromVolts(double volts, String chemistry) {
  final millivolts = (volts * 1000).round();
  return estimateBatteryPercentFromMillivolts(millivolts, chemistry);
}
