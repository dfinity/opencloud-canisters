/// Migration 24: a subdomain switch per suite.
///
/// Reshapes `appRecords`: each suite gains `subdomain`, whether its apps ask
/// for a platform subdomain made from their key and the suite's. Every suite
/// carries over with it off, so no app gets a name it did not ask for. The
/// old suite is spelled out here; the parts this step does not touch keep
/// `AppRecords`' types.

import Map "mo:core/Map";
import AppRecords "../AppRecords";

module {
	type OldSuite = {
		name : Text;
		apps : [Text];
		base_url : ?Text;
		icon_path : ?Text;
		sign_in_app : ?Text;
		updated_by : Principal;
		updated_at : Nat64;
	};

	public func migration(
		old : {
			appRecords : {
				suites : Map.Map<Text, OldSuite>;
				apps : Map.Map<Text, AppRecords.App>;
				canisters : Map.Map<Principal, AppRecords.Entry>;
				requests : Map.Map<Principal, AppRecords.Request>;
			};
		}
	) : {
		appRecords : AppRecords.State;
	} {
		let suites = Map.map<Text, OldSuite, AppRecords.Suite>(old.appRecords.suites, func(_, s) = { s with subdomain = false });
		{ appRecords = { old.appRecords with suites } };
	};
};
