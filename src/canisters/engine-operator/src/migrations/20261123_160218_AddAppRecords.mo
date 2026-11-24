/// Migration 18: app records.
///
/// One new stable field, empty on introduction:
///   * `appRecords`: which canisters form an app, its name, main canister,
///     links and icon, and what canisters' `__META_*` variables ask for when
///     the operator could not accept it, and the suites that show apps
///     together (see `AppRecords.mo`). The types are
///     spelled out here, so a later change to them arrives as a migration of
///     its own.
///
/// Output-only, so existing state carries through unchanged.

import Map "mo:core/Map";

module {
	type Claim = {
		key : ?Text;
		project : ?Text;
		name : ?Text;
		main : Bool;
		base_url : ?Text;
		open_url : ?Text;
		icon_path : ?Text;
		site_protection_secret_path : ?Text;
		caffeine_chat_url : ?Text;
		description : ?Text;
	};

	type App = {
		name : Text;
		main_canister : ?Principal;
		base_url : ?Text;
		open_url : ?Text;
		icon_path : ?Text;
		site_protection_secret_path : ?Text;
		caffeine_chat_url : ?Text;
		description : ?Text;
		source : { #direct; #imported };
		updated_by : Principal;
		updated_at : Nat64;
	};

	type Entry = { app : ?Text; name : ?Text; claim : ?Claim };

	type Suite = {
		name : Text;
		apps : [Text];
		base_url : ?Text;
		icon_path : ?Text;
		updated_by : Principal;
		updated_at : Nat64;
	};

	type Request = { claim : Claim; reason : Text; denied : Bool; seen_at : Nat64 };

	public func migration(_ : {}) : {
		appRecords : {
			suites : Map.Map<Text, Suite>;
			apps : Map.Map<Text, App>;
			canisters : Map.Map<Principal, Entry>;
			requests : Map.Map<Principal, Request>;
		};
	} {
		{
			appRecords = {
				suites = Map.empty<Text, Suite>();
				apps = Map.empty<Text, App>();
				canisters = Map.empty<Principal, Entry>();
				requests = Map.empty<Principal, Request>();
			};
		};
	};
};
