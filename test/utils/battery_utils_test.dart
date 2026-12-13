import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/utils/battery_utils.dart';

void main() {
  group('battery utils', () {
    test('nmc range maps 3.0V to 0% and 4.2V to 100%', () {
      expect(estimateBatteryPercentFromVolts(3.0, 'nmc'), 0);
      expect(estimateBatteryPercentFromVolts(4.2, 'nmc'), 100);
    });

    test('lifepo4 range maps 2.6V to 0% and 3.65V to 100%', () {
      expect(estimateBatteryPercentFromVolts(2.6, 'lifepo4'), 0);
      expect(estimateBatteryPercentFromVolts(3.65, 'lifepo4'), 100);
    });

    test('lead acid range maps 1.75V to 0% and 2.13V to 100%', () {
      expect(estimateBatteryPercentFromVolts(1.75, 'lead_acid'), 0);
      expect(estimateBatteryPercentFromVolts(2.13, 'lead_acid'), 100);
    });

    test('nimh and lto ranges map to their cell limits', () {
      expect(estimateBatteryPercentFromVolts(1.0, 'nimh'), 0);
      expect(estimateBatteryPercentFromVolts(1.4, 'nimh'), 100);
      expect(estimateBatteryPercentFromVolts(1.5, 'lto'), 0);
      expect(estimateBatteryPercentFromVolts(2.85, 'lto'), 100);
    });

    test('12V lead acid pack resolves to six cells', () {
      final reading = batteryReadingFromMillivolts(12600, 'lead_acid');
      expect(reading.cellCount, 6);
      expect(reading.averageCellMillivolts, 2100);
      expect(reading.percent, 93);
    });

    test('unknown chemistry falls back to the lipo mapping', () {
      expect(
        estimateBatteryPercentFromMillivolts(3600, 'unknown'),
        estimateBatteryPercentFromMillivolts(3600, 'lipo'),
      );
      expect(
        batteryCellCount(11000, 'unknown'),
        batteryCellCount(11000, 'lipo'),
      );
      expect(batteryVoltageRange('unknown'), batteryVoltageRange('lipo'));
    });

    test('voltage at or below nominal cell voltage is one cell', () {
      expect(batteryCellCount(3600, 'nmc'), 1);
      expect(batteryCellCount(3800, 'nmc'), 1);
      expect(batteryCellCount(4200, 'nmc'), 1);
    });

    test('multi-cell packs resolve to the nearest plausible cell count', () {
      expect(batteryCellCount(7400, 'lipo'), 2);
      expect(batteryCellCount(8400, 'lipo'), 2);
      expect(batteryCellCount(6000, 'lipo'), 2);
      expect(batteryCellCount(12600, 'lipo'), 3);
      expect(batteryCellCount(16800, 'lipo'), 4);
      expect(batteryCellCount(14600, 'lifepo4'), 4);
    });

    test('percent is computed from the average cell voltage', () {
      final reading = batteryReadingFromMillivolts(8400, 'lipo');
      expect(reading.cellCount, 2);
      expect(reading.averageCellMillivolts, 4200);
      expect(reading.percent, 100);
    });

    test('mid-range 2S lipo maps to per-cell percent', () {
      final reading = batteryReadingFromMillivolts(8000, 'lipo');
      expect(reading.cellCount, 2);
      expect(reading.averageCellMillivolts, 4000);
      // 4.00 V/cell is 78% on the table, not the 83% a line reports.
      expect(reading.percent, 78);
    });

    test('single-cell readings match the single-cell estimate', () {
      expect(
        batteryReadingFromMillivolts(3600, 'nmc').percent,
        estimateBatteryPercentFromMillivolts(3600, 'nmc'),
      );
    });

    test('lipo follows the discharge table and interpolates', () {
      expect(estimateBatteryPercentFromMillivolts(4200, 'lipo'), 100);
      expect(estimateBatteryPercentFromMillivolts(3840, 'lipo'), 50);
      // Halfway between 3850 (55%) and 3870 (60%).
      expect(estimateBatteryPercentFromMillivolts(3860, 'lipo'), 58);
      expect(estimateBatteryPercentFromMillivolts(3270, 'lipo'), 0);
      expect(estimateBatteryPercentFromMillivolts(3000, 'lipo'), 0);
    });

    test('nmc follows its discharge curve, not the straight line', () {
      // 3600 mV is 20% on the table; a 3.0-4.2 V line calls it 50%.
      expect(estimateBatteryPercentFromMillivolts(3600, 'nmc'), 19);
      expect(estimateBatteryPercentFromMillivolts(3800, 'nmc'), 50);
      expect(estimateBatteryPercentFromMillivolts(4060, 'nmc'), 90);
    });

    test('lipo_hv follows its discharge curve', () {
      expect(estimateBatteryPercentFromMillivolts(4350, 'lipo_hv'), 100);
      expect(estimateBatteryPercentFromMillivolts(3950, 'lipo_hv'), 50);
      // 3820 mV is 20% on the table; the 3.0-4.35 V line calls it 61%.
      expect(estimateBatteryPercentFromMillivolts(3820, 'lipo_hv'), 20);
    });

    test('lifepo4 plateau reads as plateau', () {
      expect(estimateBatteryPercentFromMillivolts(3300, 'lifepo4'), 50);
      // 20 mV of plateau covers most of the usable range.
      expect(estimateBatteryPercentFromMillivolts(3310, 'lifepo4'), 60);
      expect(estimateBatteryPercentFromMillivolts(3290, 'lifepo4'), 40);
      // A 2.6-3.65 V line calls the 3.30 V plateau 67%.
      expect(estimateBatteryPercentFromMillivolts(3200, 'lifepo4'), 5);
    });

    test('nimh plateau reads as plateau', () {
      expect(estimateBatteryPercentFromMillivolts(1210, 'nimh'), 50);
      expect(estimateBatteryPercentFromMillivolts(1230, 'nimh'), 70);
      expect(estimateBatteryPercentFromMillivolts(1180, 'nimh'), 20);
    });

    test('lto plateau reads as plateau', () {
      expect(estimateBatteryPercentFromMillivolts(2380, 'lto'), 50);
      // 2.31 V is 20% on the table; the 1.5-2.85 V line calls it 60%.
      expect(estimateBatteryPercentFromMillivolts(2310, 'lto'), 20);
      expect(estimateBatteryPercentFromMillivolts(2550, 'lto'), 90);
    });

    test('lead acid follows its discharge curve', () {
      expect(estimateBatteryPercentFromMillivolts(1950, 'lead_acid'), 50);
      expect(estimateBatteryPercentFromMillivolts(2090, 'lead_acid'), 90);
      expect(estimateBatteryPercentFromMillivolts(1860, 'lead_acid'), 20);
    });

    test('pack readings are resolved per cell for every chemistry', () {
      expect(estimateBatteryPercentFromMillivolts(7600, 'nmc'), 50);
      expect(estimateBatteryPercentFromMillivolts(11400, 'nmc'), 50);
      expect(estimateBatteryPercentFromMillivolts(7680, 'lipo'), 50);
      expect(estimateBatteryPercentFromMillivolts(15800, 'lipo_hv'), 50);
      expect(estimateBatteryPercentFromMillivolts(6600, 'lifepo4'), 50);
      expect(estimateBatteryPercentFromMillivolts(13200, 'lifepo4'), 50);
      expect(estimateBatteryPercentFromMillivolts(7260, 'nimh'), 50);
      expect(estimateBatteryPercentFromMillivolts(11700, 'lead_acid'), 50);
      expect(estimateBatteryPercentFromMillivolts(4760, 'lto'), 50);
    });

    test('a full pack reads 100% and a sagging pack is not full', () {
      expect(estimateBatteryPercentFromMillivolts(12780, 'lead_acid'), 100);
      // 12.6 V is 2.10 V/cell: 93%, not the 100% a min-max line reports.
      expect(estimateBatteryPercentFromMillivolts(12600, 'lead_acid'), 93);
      expect(estimateBatteryPercentFromMillivolts(8400, 'lipo'), 100);
      // 7.4 V is 3.70 V/cell, 13% on the table, not the 58% a line reports.
      expect(estimateBatteryPercentFromMillivolts(7400, 'lipo'), 13);
    });

    test('fullMv reference scales a pack reading', () {
      // A 2S board that reports 8160 mV when full shows 100% with the
      // reference and its mid reading scales with it.
      expect(
        estimateBatteryPercentFromMillivolts(8160, 'lipo', fullMv: 8160),
        100,
      );
      expect(
        estimateBatteryPercentFromMillivolts(7680, 'lipo', fullMv: 8160),
        71,
      );
      expect(
        estimateBatteryPercentFromMillivolts(12300, 'lead_acid', fullMv: 12300),
        100,
      );
    });

    test('fullMv reference scales the reading up to the top voltage', () {
      // A board that reads 4080 mV when full shows 100% with the reference.
      expect(
        estimateBatteryPercentFromMillivolts(4080, 'lipo', fullMv: 4080),
        100,
      );
      // Without the reference the same reading is 85% on the curve.
      expect(estimateBatteryPercentFromMillivolts(4080, 'lipo'), 85);
    });
  });
}
