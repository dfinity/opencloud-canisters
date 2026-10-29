/// UTC calendar arithmetic on nanosecond timestamps: the day an attempt is
/// keyed on (`<order>:<day>`), the month a cap counts, midnight.
///
/// The civil-date conversion is Howard Hinnant's days-to-civil algorithm,
/// valid for every date the proleptic Gregorian calendar names.

import Int "mo:core/Int";

module {

	public let NANOS_PER_SECOND : Int = 1_000_000_000;
	public let NANOS_PER_DAY : Int = 86_400_000_000_000;

	/// Floor division: `-1 / 2` is `-1`, as the calendar needs it.
	func floorDiv(a : Int, b : Int) : Int {
		let q = a / b;
		if ((a % b != 0) and ((a < 0) != (b < 0))) q - 1 else q;
	};

	/// Days since 1970-01-01, floored.
	public func daysSinceEpoch(nanos : Int) : Int = floorDiv(nanos, NANOS_PER_DAY);

	/// Midnight UTC of the day `nanos` falls on.
	public func dayStart(nanos : Int) : Int = daysSinceEpoch(nanos) * NANOS_PER_DAY;

	/// `(year, month, day)` of a day count since the epoch.
	public func civil(days : Int) : (Int, Int, Int) {
		let z = days + 719_468;
		let era = floorDiv(z, 146_097);
		let doe = z - era * 146_097;
		let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
		let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
		let mp = (5 * doy + 2) / 153;
		let d = doy - (153 * mp + 2) / 5 + 1;
		let m = if (mp < 10) mp + 3 else mp - 9;
		let y = yoe + era * 400 + (if (m <= 2) 1 else 0);
		(y, m, d);
	};

	func pad2(n : Int) : Text = if (n < 10) "0" # Int.toText(n) else Int.toText(n);

	/// `YYYY-MM-DD` of the UTC day `nanos` falls on.
	public func utcDay(nanos : Int) : Text {
		let (y, m, d) = civil(daysSinceEpoch(nanos));
		Int.toText(y) # "-" # pad2(m) # "-" # pad2(d);
	};

	/// `YYYY-MM` of the UTC month `nanos` falls in.
	public func utcMonth(nanos : Int) : Text {
		let (y, m, _) = civil(daysSinceEpoch(nanos));
		Int.toText(y) # "-" # pad2(m);
	};
};
