/// The engine-operator canister of each engine, installed by this canister
/// once the engine runs.
///
/// Only an NNS canister may create a canister on another subnet, so the shell
/// creates the operator on the engine's subnet (`Controller.createCanister`).
/// This canister, one of its controllers, then installs the uploaded wasm
/// (`setOperatorWasm`), with the inference settings
/// (`setOperatorInference`), records it on the engine and makes it a subnet
/// admin. Each step lands before the next one starts, so a step that failed
/// is taken up again by the next attempt ([Service.install]):
///
///   1. create: the canister is kept in `creations`, with the platform admin
///      it was created for, as soon as the shell answers, so an attempt after
///      a later failure installs onto it rather than creating a second;
///   2. install: only onto a canister that runs no module yet;
///   3. record: the engine's `engine_operator_id`;
///   4. subnet admin: the subnet's admins, read off the registry, plus the
///      owner and the operator, become the subnet's and the ACL's set
///      through the shell, and the creation is forgotten.
///
/// This canister is the operator's only controller. The platform admin named
/// for new operators (`setOperatorPlatformAdmin`) is its `#PlatformAdmin` and
/// drives it through its methods, not as a controller. A cloud-engine subnet's
/// admins can still install into any canister on it, the operator included,
/// so the controller list alone does not limit who changes its code.
/// Every call into the engine's subnet is bounded-wait and carries no cycles,
/// as a cloud engine requires.
///
/// An operator recorded some other way (`setEngineOperator`) wins over one
/// this canister is installing: the install stops at its next step, and its
/// canister, empty or not, is left alone.

import Array "mo:core/Array";
import Char "mo:core/Char";
import Error "mo:core/Error";
import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Acl "./Acl";
import Controller "./Controller";
import Engines "./Engines";
import Management "./Management";
import Operator "./Operator";
import Registry "./Registry";
import Subscriptions "./Subscriptions";
import Types "./Types";

module {

	/// The wasm installed on new operators, and their platform admin.
	public type Wasm = { wasm : Blob; platform_admin : Principal };

	/// An operator canister created for an engine, and the platform admin it
	/// was created for: the operator's `#PlatformAdmin`.
	public type Creation = { canister_id : Principal; platform_admin : Principal };

	/// Engine → its operator canister, from its creation until it is a subnet
	/// admin.
	public type Creations = Map.Map<Types.EngineId, Creation>;

	/// How long the operator pass waits to create an engine's canister again
	/// after a create failed, doubling with each failure up to
	/// [MAX_CREATE_BACKOFF_NS]. The controller's create is bounded-wait, so
	/// one can fail after the subnet made the canister, which nothing then
	/// tracks: a create every minute through an outage could leave one behind
	/// each time.
	public let FIRST_CREATE_BACKOFF_NS : Nat = 60_000_000_000;
	public let MAX_CREATE_BACKOFF_NS : Nat = 86_400_000_000_000;

	/// How long the operator pass leaves an engine alone after it first finds
	/// it due. Its subnet may have been created moments before, and until the
	/// network routes to it a create there is rejected ("No route to
	/// canister"), a failed controller call that raises an alert: about a
	/// minute on mainnet.
	public let NEW_ENGINE_GRACE_NS : Nat = 120_000_000_000;

	/// `base_url` is OpenAI's style, the API version included
	/// (`https://host/v1`). `default_model` is the model the operator puts in a
	/// request that names none (`class/default`, `router`). With `null` the
	/// operator sends such a request as it is.
	public type InferenceProvider = { id : Text; name : Text; base_url : Text; default_model : ?Text };

	/// What new operators are installed with: `engine-operator.did`'s
	/// `InitArgs.iig_canister` and `inference_providers`.
	public type Inference = {
		iig_canister : ?Principal;
		providers : [InferenceProvider];
	};

	// --- the inference settings the operator takes ----------------------------
	//
	// The engine-operator's `Inference.configure` traps its install on anything
	// else, so these mirror it; keep the two in step.

	let ID_CHARS : Text = "abcdefghijklmnopqrstuvwxyz0123456789-";
	let AUTHORITY_CHARS : Text = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-:";
	let BASE_PATH_CHARS : Text = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-:_~/";

	func allIn(t : Text, alphabet : Text) : Bool {
		for (c in t.chars()) {
			if (not alphabet.contains(#char c)) return false;
		};
		true;
	};

	/// 1 to 32 lowercase letters, digits and `-`, not starting with `-`.
	public func isProviderId(id : Text) : Bool {
		id.size() > 0 and id.size() <= 32 and not id.startsWith(#char '-') and allIn(id, ID_CHARS);
	};

	/// 1 to 64 characters, not all whitespace.
	public func isProviderName(name : Text) : Bool {
		name.size() <= 64 and Text.trim(name, #predicate(Char.isWhitespace)) != "";
	};

	/// 1 to 64 characters, not all whitespace, like a name.
	public func isProviderModel(model : Text) : Bool = isProviderName(model);

	/// `https://host[:port]` plus an optional path, with no query, fragment,
	/// userinfo or empty segment; one trailing `/` is allowed.
	public func isProviderBaseUrl(url : Text) : Bool {
		let ?rest = Text.stripStart(url, #text "https://") else return false;
		let trimmed = switch (Text.stripEnd(rest, #text "/")) {
			case (?r) r;
			case null rest;
		};
		var authority = "";
		var path = "";
		for (c in trimmed.chars()) {
			if (path != "" or c == '/') path #= Char.toText(c) else authority #= Char.toText(c);
		};
		authority != "" and allIn(authority, AUTHORITY_CHARS) and allIn(path, BASE_PATH_CHARS) and not path.contains(#text "//") and not path.endsWith(#char '/');
	};

	/// Why the operator would trap its install on `inference`, or `null`.
	public func inferenceError(inference : Inference) : ?Text {
		let seen = Map.empty<Text, ()>();
		for (provider in inference.providers.vals()) {
			if (not isProviderId(provider.id)) {
				return ?("provider id must be 1 to 32 lowercase letters, digits and -: " # provider.id);
			};
			if (Map.containsKey(seen, Text.compare, provider.id)) return ?("provider listed twice: " # provider.id);
			Map.add(seen, Text.compare, provider.id, ());
			if (not isProviderName(provider.name)) {
				return ?("provider " # provider.id # " needs a name of 1 to 64 characters");
			};
			if (not isProviderBaseUrl(provider.base_url)) {
				return ?("base URL must be https://host[:port] with an optional path, and no query, fragment or userinfo: " # provider.base_url);
			};
			switch (provider.default_model) {
				case (?model) if (not isProviderModel(model)) {
					return ?("provider " # provider.id # " needs a default_model of 1 to 64 characters");
				};
				case null ();
			};
		};
		null;
	};

	/// The operator's install argument: `engine-operator.did`'s `InitArgs`.
	public type OperatorInitArgs = {
		engine_owner : ?Principal;
		platform_admin : ?Principal;
		engine_canister : ?Principal;
		engine_id : ?Text;
		iig_canister : ?Principal;
		inference_providers : ?[InferenceProvider];
	};

	/// What `id`'s operator is installed with: the engine's owner as its
	/// `#EngineOwner`, the platform admin it was created for as its
	/// `#PlatformAdmin`, this canister as its engine canister, the engine's
	/// id, and the inference settings. The id lets its first member
	/// report (`reportMembers`) go out as it starts: the subnet lookup it
	/// falls back on without one answers only the engine's subnet admins,
	/// which it becomes only at the end of the install.
	public func initArgs(id : Types.EngineId, owner : Principal, platformAdmin : Principal, engineCanister : Principal, inference : Inference) : OperatorInitArgs = {
		engine_owner = ?owner;
		platform_admin = ?platformAdmin;
		engine_canister = ?engineCanister;
		engine_id = ?id;
		iig_canister = inference.iig_canister;
		inference_providers = ?inference.providers;
	};

	/// The labels the backend gives an operator it installs, so the canister
	/// lists the same on the dashboards whoever installed it.
	let ENVIRONMENT : [Management.EnvironmentVariable] = [
		{ name = "__META_NAME"; value = "Engine Operator" },
		{ name = "__META_PROJECT"; value = "engine_operator" }
	];

	public class Service(
		creations : Creations,
		engines : Engines.Service,
		acl : Acl.Service,
		subscriptions : Subscriptions.Service,
		env : {
			controller : () -> Types.Result<Controller.Shell>;
			wasm : () -> ?Wasm;
			inference : () -> Inference;
			self : () -> Principal;
			now : () -> Int;
		}
	) {

		// Engine → when a create may run for it again, and the wait that set
		// it. Transient: an upgrade lets every engine try again at once.
		let createBackoffs = Map.empty<Types.EngineId, { until : Int; delay : Nat }>();

		/// Hold off `id`'s next create, twice as long as the last time.
		public func createFailed(id : Types.EngineId) {
			let delay = switch (Map.get(createBackoffs, Text.compare, id)) {
				case (?backoff) Nat.min(backoff.delay * 2, MAX_CREATE_BACKOFF_NS);
				case null FIRST_CREATE_BACKOFF_NS;
			};
			Map.add(createBackoffs, Text.compare, id, { until = env.now() + delay; delay });
		};

		func backingOff(id : Types.EngineId) : Bool {
			switch (Map.get(createBackoffs, Text.compare, id)) {
				case (?backoff) env.now() < backoff.until;
				case null false;
			};
		};

		// Engine → when it was first found due an operator, its subnet perhaps
		// moments old. Transient: an upgrade starts every wait again.
		let firstDue = Map.empty<Types.EngineId, Int>();

		/// Whether `id` was first found due [NEW_ENGINE_GRACE_NS] ago or more;
		/// the first time, its wait starts. Measured from here, not from the
		/// engine's activation: a create resumed or slow to build stamps the
		/// subnet long after the row went `#Active`.
		func waitedOut(id : Types.EngineId) : Bool {
			switch (Map.get(firstDue, Text.compare, id)) {
				case (?at) env.now() - at >= NEW_ENGINE_GRACE_NS;
				case null {
					Map.add(firstDue, Text.compare, id, env.now());
					false;
				};
			};
		};

		/// The engines an attempt would move: with a wasm and a platform admin,
		/// every live `#Active` engine on a subnet that has no operator yet,
		/// unless a create for it failed lately ([createFailed]), or whose operator this
		/// canister created and has not yet made a subnet admin. An engine
		/// whose operator was recorded some other way is left alone, and one
		/// with none waits [NEW_ENGINE_GRACE_NS] from the first time it is
		/// found due ([waitedOut]).
		public func due() : [Types.EngineId] {
			if (env.wasm() == null) return [];
			let ids = Array.filter<Types.Engine>(
				engines.all(),
				func(engine) {
					if (engine.deleted_at != null or engine.subnet_id == null) return false;
					switch (subscriptions.forEngine(engine.id)) {
						case (?{ state = #Active }) ();
						case _ return false;
					};
					Map.containsKey(creations, Text.compare, engine.id) or (engine.engine_operator_id == null and not backingOff(engine.id) and waitedOut(engine.id));
				}
			);
			Array.map<Types.Engine, Types.EngineId>(ids, func(engine) = engine.id);
		};

		/// Forget the creations of engines that are gone or deleted: nothing
		/// will install onto those canisters any more. And the waits of
		/// engines that are gone, deleted or have an operator now.
		public func forgetGone() {
			let gone = Iter.toArray(
				Iter.filter<Types.EngineId>(
					Map.keys(creations),
					func(id) = switch (engines.get(id)) {
						case (?{ deleted_at = null }) false;
						case _ true;
					}
				)
			);
			for (id in gone.vals()) Map.remove(creations, Text.compare, id);
			let waited = Iter.toArray(
				Iter.filter<Types.EngineId>(
					Map.keys(firstDue),
					func(id) = switch (engines.get(id)) {
						case (?{ deleted_at = null; engine_operator_id = null }) false;
						case _ true;
					}
				)
			);
			for (id in waited.vals()) Map.remove(firstDue, Text.compare, id);
		};

		/// Forget `id`'s creation, its create backoff and its wait: its engine
		/// was removed, or replaced by another, which must not install onto
		/// that canister and creates its own once its own subnet had time.
		public func forget(id : Types.EngineId) {
			Map.remove(creations, Text.compare, id);
			Map.remove(createBackoffs, Text.compare, id);
			Map.remove(firstDue, Text.compare, id);
		};

		/// Forget `id`'s creation when `operatorId`, just recorded some other
		/// way, is another canister: that operator wins.
		public func recorded(id : Types.EngineId, operatorId : Principal) {
			switch (Map.get(creations, Text.compare, id)) {
				case (?creation) if (creation.canister_id != operatorId) Map.remove(creations, Text.compare, id);
				case null ();
			};
		};

		/// Take `id`'s operator through every step still due, and answer its
		/// canister id. An engine whose operator was recorded some other way
		/// answers it untouched.
		public func install(id : Types.EngineId) : async* Types.Result<Principal> {
			let ?engine = engines.get(id) else return #err(#NotFound);
			if (engine.deleted_at != null) return #err(#NotFound);
			let ?subnet = engine.subnet_id else return #err(#BadRequest("engine " # id # " has no subnet yet"));

			let creation = switch (Map.get(creations, Text.compare, id), engine.engine_operator_id) {
				case (?created, _) created;
				case (null, ?recorded) return #ok(recorded);
				case (null, null) {
					let ?wasm = env.wasm() else return #err(#BadRequest("no engine-operator wasm uploaded or platform admin named"));
					switch (await* Controller.createCanister(env.controller(), subnet, [env.self()])) {
						case (#err e) {
							createFailed(id);
							return #err(e);
						};
						case (#ok canister_id) {
							Map.remove(createBackoffs, Text.compare, id);
							let created = { canister_id; platform_admin = wasm.platform_admin };
							Map.add(creations, Text.compare, id, created);
							created;
						};
					};
				};
			};
			let canisterId = creation.canister_id;
			switch (interrupted(id, canisterId)) {
				case (?stop) return stop;
				case null ();
			};

			switch (await* installWasm(id, creation, engine.owner)) {
				case (#err e) return #err(e);
				case (#ok()) ();
			};
			switch (interrupted(id, canisterId)) {
				case (?stop) return stop;
				case null ();
			};
			switch (engines.setEngineOperator(id, canisterId)) {
				case (#err e) return #err(e);
				case (#ok _) ();
			};

			let current = switch (await Registry.fetchSubnetAdmins(subnet)) {
				case (#err e) return #err(#ControllerError("reading subnet " # Principal.toText(subnet) # "'s admins: " # Registry.failureText(e)));
				case (#ok fetched) fetched.record;
			};
			switch (interrupted(id, canisterId)) {
				case (?stop) return stop;
				case null ();
			};
			let others = Array.filter<Principal>(current, func(p) = p != engine.owner and p != canisterId);
			let admins = Array.concat([engine.owner, canisterId], others);
			let (proposed, keys) = switch (acl.setAdmins(id, engine.owner, admins, [(engine.owner, "owner"), (canisterId, "engine-operator")])) {
				case (#err e) return #err(e);
				case (#ok r) r;
			};
			switch (await* Controller.updateSubnet(env.controller(), subnet, ?keys, null)) {
				case (#err e) return #err(e);
				case (#ok()) ();
			};
			switch (interrupted(id, canisterId)) {
				case (?stop) return stop;
				case null ();
			};
			acl.commit(id, proposed);
			Map.remove(creations, Text.compare, id);
			#ok(canisterId);
		};

		/// Whether the install of `canisterId` for `id` stops here, after an
		/// await: the engine went, or another operator was recorded for it,
		/// which answers in its place and makes the creation forgotten.
		func interrupted(id : Types.EngineId, canisterId : Principal) : ?Types.Result<Principal> {
			switch (engines.get(id)) {
				case (?{ deleted_at = null; engine_operator_id = ?recorded }) {
					if (recorded == canisterId) return null;
					Map.remove(creations, Text.compare, id);
					?#ok(recorded);
				};
				case (?{ deleted_at = null }) null;
				case _ ?#err(#NotFound);
			};
		};

		/// Install the uploaded wasm on the creation's canister unless it
		/// already runs a module: an earlier attempt's install, which a later
		/// step failed after. Its `#PlatformAdmin` is the one it was created
		/// for, whoever was named since. The labels go on
		/// first, as the backend sets them; the install arguments are [initArgs].
		func installWasm(id : Types.EngineId, creation : Creation, owner : Principal) : async* Types.Result<()> {
			let canisterId = creation.canister_id;
			let ic = Management.ic();
			let name = "operator " # Principal.toText(canisterId);
			let status = try {
				await (with timeout = Operator.CALL_TIMEOUT_SECONDS) ic.canister_status({
					canister_id = canisterId;
				});
			} catch (e) {
				return #err(#ControllerError("canister_status on " # name # " failed: " # Error.message(e)));
			};
			if (status.module_hash != null) return #ok(());
			let ?wasm = env.wasm() else return #err(#BadRequest("no engine-operator wasm uploaded or platform admin named"));
			try {
				await (with timeout = Operator.CALL_TIMEOUT_SECONDS) ic.update_settings({
					canister_id = canisterId;
					settings = { environment_variables = ?ENVIRONMENT };
					sender_canister_version = null;
				});
			} catch (e) {
				return #err(#ControllerError("update_settings on " # name # " failed: " # Error.message(e)));
			};
			let args : ?OperatorInitArgs = ?initArgs(id, owner, creation.platform_admin, env.self(), env.inference());
			try {
				await (with timeout = Operator.CALL_TIMEOUT_SECONDS) ic.install_code({
					mode = #install;
					canister_id = canisterId;
					wasm_module = wasm.wasm;
					arg = to_candid (args);
					sender_canister_version = null;
				});
			} catch (e) {
				return #err(#ControllerError("install_code on " # name # " failed: " # Error.message(e)));
			};
			#ok(());
		};
	};
};
