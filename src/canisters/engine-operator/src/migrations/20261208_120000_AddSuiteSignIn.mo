/// Migration 23: a sign-in app per suite.
///
/// Reshapes `appRecords`: each suite gains `sign_in_app`, the app of the suite
/// the others sign in through. Every suite carries over with none, so no
/// one's identity changes. Both suites are spelled out here, the new one
/// since `AddSuiteSubdomain` changed it again; the parts this step does not
/// touch keep `AppRecords`' types.

import Map "mo:core/Map";
import AppRecords "../AppRecords";

module {
	type OldSuite = {
		name : Text;
		apps : [Text];
		base_url : ?Text;
		icon_path : ?Text;
		updated_by : Principal;
		updated_at : Nat64;
	};

	type Suite = {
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
		appRecords : {
			suites : Map.Map<Text, Suite>;
			apps : Map.Map<Text, AppRecords.App>;
			canisters : Map.Map<Principal, AppRecords.Entry>;
			requests : Map.Map<Principal, AppRecords.Request>;
		};
	} {
		let suites = Map.map<Text, OldSuite, Suite>(old.appRecords.suites, func(_, s) = { s with sign_in_app = null });
		{ appRecords = { old.appRecords with suites } };
	};
};
