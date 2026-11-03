/// Typed reference to the IC management canister, for the proxies and the
/// engine-operators this canister creates and controls. Only the methods and
/// fields used here are declared: candid decodes a reply's record by field
/// name, so the fields left out are skipped.

module {

	/// `#upgrade`'s options are left `null`: the proxy has no `pre_upgrade`
	/// to skip and no Wasm memory to keep.
	public type InstallMode = {
		#install;
		#reinstall;
		#upgrade : ?{ skip_pre_upgrade : ?Bool };
	};

	public type InstallCodeArgs = {
		mode : InstallMode;
		canister_id : Principal;
		wasm_module : Blob;
		arg : Blob;
		sender_canister_version : ?Nat64;
	};

	public type CanisterIdRecord = { canister_id : Principal };

	public type CanisterStatus = {
		module_hash : ?Blob;
		cycles : Nat;
		reserved_cycles : Nat;
		idle_cycles_burned_per_day : Nat;
		settings : { freezing_threshold : Nat };
	};

	public type EnvironmentVariable = { name : Text; value : Text };

	/// Only `environment_variables` is set; the settings left out keep their
	/// values.
	public type UpdateSettingsArgs = {
		canister_id : Principal;
		settings : { environment_variables : ?[EnvironmentVariable] };
		sender_canister_version : ?Nat64;
	};

	public type Management = actor {
		install_code : InstallCodeArgs -> async ();
		update_settings : UpdateSettingsArgs -> async ();
		canister_status : CanisterIdRecord -> async CanisterStatus;
		stop_canister : CanisterIdRecord -> async ();
		start_canister : CanisterIdRecord -> async ();
		delete_canister : CanisterIdRecord -> async ();
	};

	public func ic() : Management = actor ("aaaaa-aa");
};
