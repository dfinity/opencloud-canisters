/// Migration 9 — each engine's top-up keeps how its attempts went.
///
/// The processor decides and charges the automatic top-ups again, one attempt
/// a UTC day an engine (`topup-<engine>-<YYYY-MM-DD>`), and the console shows
/// the owner how they go: how many days in a row the attempt failed, when the
/// last one was made, and when the next is. Every top-up record gains
/// `failed_days` (0), `last_attempt_at` and `next_attempt_at` (null): nothing
/// is known of the attempts the backend made before, and the first attempt
/// here fills them in. Everything else about a record is carried as it was.
///
/// It reads `ProcessorApi.V1TopupRecord`, the shape every release since the
/// processor API stored, and writes `V2TopupRecord`, **frozen** here as every
/// step of the chain is: widen `Topups.Record` again and the actor's `topups`
/// no longer matches what this step produces, so the build fails here.

import Map "mo:core/Map";

import ProcessorApi "20261016_000000_ProcessorApi";

module {

	public type V2TopupRecord = {
		engine_id : Text;
		owner : Principal;
		enabled : Bool;
		trigger_days : Nat;
		amount_days : Nat;
		cap_cents : ?Nat;
		last_order : ?Text;
		last_funded : ?Text;
		blocked : ?{
			code : { #cap_reached; #no_payment_method; #other };
			message : Text;
			since : Int64;
		};
		failed_days : Nat;
		last_attempt_at : ?Int64;
		next_attempt_at : ?Int64;
		created_at : Int64;
		updated_at : Int64;
	};

	public func migration(old : { var topups : Map.Map<Text, ProcessorApi.V1TopupRecord> }) : {
		var topups : Map.Map<Text, V2TopupRecord>;
	} {
		{
			var topups = Map.map<Text, ProcessorApi.V1TopupRecord, V2TopupRecord>(
				old.topups,
				func(_, r) = {
					r with failed_days = 0;
					last_attempt_at = null : ?Int64;
					next_attempt_at = null : ?Int64;
				}
			);
		};
	};
};
