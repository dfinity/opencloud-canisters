/// Migration 22 — which engines each principal is on.
///
/// One new store, empty: `memberCache`, the members each engine's operator
/// last reported (`reportMembers`) with the operator that reported them, and
/// its reverse index, member → engines, which `listMyEngines` reads. Empty, so
/// until an operator reports, `listMyEngines` answers a principal only the
/// engines it owns.
///
/// Output-only, so existing state carries through unchanged.

import Map "mo:core/Map";
import Set "mo:core/Set";

module {
	type Report = { operator : Principal; members : [Principal] };

	public func migration(_ : {}) : {
		var memberCache : {
			reports : Map.Map<Text, Report>;
			engines : Map.Map<Principal, Set.Set<Text>>;
		};
	} {
		{
			var memberCache = {
				reports = Map.empty<Text, Report>();
				engines = Map.empty<Principal, Set.Set<Text>>();
			};
		};
	};
};
