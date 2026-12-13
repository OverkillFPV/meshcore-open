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
    case 'lipo_hv':
      return (minMv: 3000, maxMv: 4350);
    case 'lead_acid':
      return (minMv: 1750, maxMv: 2130);
    case 'nimh':
      return (minMv: 1000, maxMv: 1400);
    case 'lto':
      return (minMv: 1500, maxMv: 2850);
    case 'lipo':
    case 'nmc':
    default:
      return (minMv: 3000, maxMv: 4200);
  }
}

// Resting (no-load) cell voltage against charge left, one table per chemistry.
// Points are (millivolts, percent), high to low, and endpoints match
// [batteryVoltageRange] so the full charge reference keeps scaling correctly.
//
// Curves matter because no chemistry is linear in voltage. Li-ion holds most
// of its charge between 3.7 and 4.0 V, LiFePO4 plateaus at about 3.3 V for
// half its capacity, NiMH holds within 50 mV from 20% to 80%, and LTO is
// nearly flat from 10% to 90%. A straight min-max line on those tables reads
// far too high in the middle and drops off a cliff at the end.
//
// Unknown chemistry ids follow the LiPo table, matching [batteryVoltageRange]
// and [nominalCellMillivolts].
const Map<String, List<(int, int)>> _dischargeCurves = {
  'nmc': [
    (4200, 100),
    (4110, 95),
    (4060, 90),
    (3980, 80),
    (3920, 70),
    (3860, 60),
    (3800, 50),
    (3740, 40),
    (3680, 30),
    (3610, 20),
    (3550, 15),
    (3500, 10),
    (3400, 5),
    (3000, 0),
  ],
  'lipo': [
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
  ],
  'lipo_hv': [
    (4350, 100),
    (4250, 95),
    (4180, 90),
    (4100, 80),
    (4040, 70),
    (3990, 60),
    (3950, 50),
    (3910, 40),
    (3870, 30),
    (3820, 20),
    (3770, 15),
    (3700, 10),
    (3550, 5),
    (3000, 0),
  ],
  'lifepo4': [
    (3650, 100),
    (3400, 95),
    (3350, 90),
    (3330, 80),
    (3320, 70),
    (3310, 60),
    (3300, 50),
    (3290, 40),
    (3280, 30),
    (3270, 20),
    (3250, 10),
    (3200, 5),
    (3000, 1),
    (2600, 0),
  ],
  'lead_acid': [
    (2130, 100),
    (2090, 90),
    (2050, 80),
    (2010, 70),
    (1980, 60),
    (1950, 50),
    (1920, 40),
    (1890, 30),
    (1860, 20),
    (1810, 10),
    (1750, 0),
  ],
  'nimh': [
    (1400, 100),
    (1320, 95),
    (1280, 90),
    (1260, 85),
    (1250, 80),
    (1240, 75),
    (1230, 70),
    (1225, 65),
    (1220, 60),
    (1215, 55),
    (1210, 50),
    (1205, 45),
    (1200, 40),
    (1195, 35),
    (1190, 30),
    (1185, 25),
    (1180, 20),
    (1160, 15),
    (1140, 10),
    (1120, 5),
    (1000, 0),
  ],
  'lto': [
    (2850, 100),
    (2700, 95),
    (2550, 90),
    (2470, 80),
    (2430, 70),
    (2400, 60),
    (2380, 50),
    (2360, 40),
    (2340, 30),
    (2310, 20),
    (2280, 15),
    (2230, 10),
    (2100, 5),
    (1900, 2),
    (1500, 0),
  ],
};

int _percentFromCurve(List<(int, int)> curve, int millivolts) {
  if (millivolts >= curve.first.$1) return 100;
  if (millivolts <= curve.last.$1) return 0;
  for (var i = 1; i < curve.length; i++) {
    final (hiMv, hiPct) = curve[i - 1];
    final (loMv, loPct) = curve[i];
    if (millivolts >= loMv) {
      return (loPct + (millivolts - loMv) * (hiPct - loPct) / (hiMv - loMv))
          .round();
    }
  }
  return 0;
}

int _percentFromCell(int cellMillivolts, String chemistry) {
  return _percentFromCurve(
    _dischargeCurves[chemistry] ?? _dischargeCurves['lipo']!,
    cellMillivolts,
  );
}

/// Estimate the charge left from a voltage reading.
///
/// The reading may be a single cell or a series pack: the cell count implied by
/// the voltage is resolved first and the curve is applied to the average cell
/// voltage, so a 12.6 V lead-acid pack reads 93% instead of 100%.
///
/// [fullMv] is an optional per-device "this reading means full" reference,
/// taken at the same scale as [millivolts] (cell or pack). Board voltage
/// dividers often read a few percent low, so a full cell can report e.g.
/// 4080 mV. When set, readings are scaled so that [fullMv] lands on the
/// chemistry's top voltage for its cell count. Scaling (not a fixed offset)
/// matches how an ADC gain error behaves across the range.
int estimateBatteryPercentFromMillivolts(
  int millivolts,
  String chemistry, {
  int? fullMv,
}) {
  final cellCount = batteryCellCount(millivolts, chemistry);
  final range = batteryVoltageRange(chemistry);
  var packMv = millivolts;
  if (fullMv != null && fullMv > 0) {
    packMv = (millivolts * range.maxMv * cellCount / fullMv).round();
  }
  return _percentFromCell((packMv / cellCount).round(), chemistry);
}

int nominalCellMillivolts(String chemistry) {
  switch (chemistry) {
    case 'lifepo4':
      return 3200;
    case 'lipo_hv':
      return 3800;
    case 'lead_acid':
      return 2000;
    case 'nimh':
      return 1200;
    case 'lto':
      return 2400;
    case 'nmc':
      return 3600;
    case 'lipo':
    default:
      return 3700;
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
  return _percentFromCell(cellMillivolts, chemistry);
}

int estimateBatteryPercentFromVolts(double volts, String chemistry) {
  final millivolts = (volts * 1000).round();
  return estimateBatteryPercentFromMillivolts(millivolts, chemistry);
}
