/// Migration 17 — a name for each principal.
///
/// One new stable field, empty on introduction:
///   * `principalNames` — principal → its name and who wrote it last, when
///     (see `Names.mo`). The record type is spelled out here, so a later
///     change to the entry arrives as a migration of its own.
///
/// Output-only, so existing state carries through unchanged.

import Map "mo:core/Map";

module {
	public func migration(_ : {}) : {
		principalNames : Map.Map<Principal, { name : Text; updated_by : Principal; updated_at : Nat64 }>;
	} {
		{
			principalNames = Map.empty<Principal, { name : Text; updated_by : Principal; updated_at : Nat64 }>();
		};
	};
};
