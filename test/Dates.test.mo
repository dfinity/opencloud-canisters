/// Pins the UTC day and month a nanosecond timestamp falls on: what a
/// top-up's one-attempt-a-day key and the monthly cap are keyed on. Driven
/// by `payment_processor_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";

import Dates "../src/Dates";

assert Dates.utcDay(0) == "1970-01-01";
assert Dates.utcMonth(0) == "1970-01";
// The last second of a leap day.
assert Dates.utcDay(951_868_799_000_000_000) == "2000-02-29";
assert Dates.utcDay(1_791_307_800_000_000_000) == "2026-10-06";
assert Dates.utcMonth(1_791_307_800_000_000_000) == "2026-10";
assert Dates.utcDay(1_735_689_599_000_000_000) == "2024-12-31";
// Before the epoch, the day floors backwards.
assert Dates.utcDay(-3_600_000_000_000) == "1969-12-31";
// A century year that is not a leap year.
assert Dates.utcDay(4_107_542_400_000_000_000) == "2100-03-01";
assert Dates.utcDay(4_107_542_400_000_000_000 - 1) == "2100-02-28";

// Midnight, and the day count.
assert Dates.dayStart(1_791_307_800_000_000_000) == 1_791_244_800_000_000_000;
assert Dates.daysSinceEpoch(Dates.NANOS_PER_DAY - 1) == 0;
assert Dates.daysSinceEpoch(Dates.NANOS_PER_DAY) == 1;
assert Dates.daysSinceEpoch(-1) == -1;

Debug.print("PAYMENT PROCESSOR DATES OK");
