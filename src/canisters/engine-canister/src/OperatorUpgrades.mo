/// The roll-out of the engine-operator wasm in place (`setOperatorWasm`) to
/// the operators already installed. An install never touches an operator
/// again, so without it each new wasm reaches only the operators installed
/// after it.
///
/// Off until a platform admin turns it on (`setOperatorRollout`). Then a
/// one-minute pass upgrades the operators not known to run the wasm in place,
/// a few at a time ([select]): the canaries first, and the others once every
/// canary has run it for [CANARY_SOAK_NS]. Each upgrade ([Service.upgrade])
/// reads the operator's status, stops it (Motoko refuses an upgrade with
/// callbacks pending), installs the wasm in upgrade mode with its memory kept,
/// and starts it again however the install went. It passes what the operator
/// re-applies on every install: this canister, the engine's id and the
/// inference settings in place. Its owner and platform admin are seeded once,
/// at its install, and stay.
///
/// Only an operator running a wasm this canister held before the one in place
/// (`Rollout.upgrade_from`) is upgraded. One running anything else, built and
/// installed some other way, is left alone and reported. A failed install, or
/// an operator left stopped, halts the roll-out until a platform admin turns
/// it on again: the wasm may be at fault, and the next operators would fail
/// the same way. An operator whose subnet does not answer, or that would not
/// stop, is tried again [RETRY_NS] later, and the others go on. Every call
/// into the engine's subnet is bounded-wait and carries no cycles, as a cloud
/// engine requires.

import Array "mo:core/Array";
import Blob "mo:core/Blob";
import Error "mo:core/Error";
import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Engines "./Engines";
import Management "./Management";
import Operator "./Operator";
import Operators "./Operators";
import Types "./Types";

module {

	/// Whether the pass runs, and the engines it upgrades before the others.
	public type Settings = { enabled : Bool; canaries : [Types.EngineId] };

	public type Rollout = {
		settings : Settings;
		/// Why the pass stopped, from the upgrade that failed until a platform
		/// admin turns it on again.
		halted : ?Text;
		/// The module hashes an operator may run to be upgraded: each wasm in
		/// place before the current one, the latest last, [MAX_UPGRADE_FROM]
		/// at most.
		upgrade_from : [Blob];
	};

	/// What an engine's operator was last found running.
	public type Check = {
		/// The operator read: an engine whose operator changed since is
		/// checked again.
		operator : Principal;
		/// `null` when it could not be read, or an install's outcome is not
		/// known.
		module_hash : ?Blob;
		checked_at : Types.Timestamp;
		/// When this canister upgraded it to `module_hash`; `null` when it
		/// found it there.
		upgraded_at : ?Types.Timestamp;
		/// Why it does not run the wasm in place; `null` once it does.
		error : ?Text;
	};

	public type Checks = Map.Map<Types.EngineId, Check>;

	public type CheckRow = { engine_id : Types.EngineId; check : Check };

	/// `getOperatorRollout`'s answer.
	public type Report = {
		settings : Settings;
		halted : ?Text;
		upgrade_from : [Blob];
		/// The SHA-256 of the wasm in place; `null` before one is uploaded.
		target : ?Blob;
		/// The live engines whose operator is not known to run it.
		left : [Types.EngineId];
		operators : [CheckRow];
	};

	/// The wasm in place, and its SHA-256: what an operator's module hash is
	/// held against.
	public type Upload = { wasm : Blob; hash : Blob };

	/// How one upgrade went.
	public type Outcome = {
		/// The operator runs the wasm in place, upgraded now or found there.
		#ok : Check;
		/// Not upgraded, and not for the wasm's sake: its subnet did not
		/// answer, it would not stop, or it runs a wasm not upgraded from.
		#retry : Text;
		/// The install failed, or the operator may be left stopped.
		#halt : Text;
		/// Nothing was tried: no such engine, no operator, an install still
		/// under way, no wasm, or an upgrade of it already in flight.
		#refused : Types.EngineError;
	};

	/// The most operators one pass upgrades: each is stopped for its install,
	/// so a wasm at fault reaches only a few before the pass halts.
	public let PER_PASS : Nat = 5;

	/// How long every canary runs the wasm in place before the other
	/// operators are upgraded.
	public let CANARY_SOAK_NS : Types.Timestamp = 1_800_000_000_000;

	/// How long the pass waits to try an operator again after a `#retry`.
	public let RETRY_NS : Types.Timestamp = 3_600_000_000_000;

	/// How many hashes `upgrade_from` keeps; the oldest drop out.
	public let MAX_UPGRADE_FROM : Nat = 20;

	/// Bounded-wait timeout for the stop and the install: a stop waits for
	/// the operator's own calls to answer, bounded-wait themselves, and an
	/// install carries the whole wasm.
	public let UPGRADE_TIMEOUT_SECONDS : Nat32 = 120;

	/// `rollout` once operators running `hash`, the wasm a new upload takes
	/// the place of, may be upgraded. A hash already there moves to the end,
	/// as the latest replaced, so it is not the next to drop out.
	public func replaced(rollout : Rollout, hash : Blob) : Rollout {
		let others = Array.filter<Blob>(rollout.upgrade_from, func(h) = h != hash);
		let all = Array.concat(others, [hash]);
		let size : Int = all.size();
		let kept = if (size > MAX_UPGRADE_FROM) Array.sliceToArray(all, size - MAX_UPGRADE_FROM, size) else all;
		{ rollout with upgrade_from = kept };
	};

	/// The live engines with an operator and no install of it still under
	/// way: those a roll-out upgrades.
	func upgradable(engines : [Types.Engine], creations : Operators.Creations) : [Types.Engine] {
		Array.filter<Types.Engine>(
			engines,
			func(engine) = engine.deleted_at == null and engine.engine_operator_id != null and not Map.containsKey(creations, Text.compare, engine.id)
		);
	};

	/// `engine`'s check, when it says its current operator runs `target`.
	func onTarget(engine : Types.Engine, checks : Checks, target : Blob) : ?Check {
		switch (Map.get(checks, Text.compare, engine.id)) {
			case (?check) {
				if (?check.operator == engine.engine_operator_id and check.module_hash == ?target and check.error == null) ?check else null;
			};
			case null null;
		};
	};

	/// The upgradable engines whose operator is not known to run `target`.
	public func pending(engines : [Types.Engine], creations : Operators.Creations, checks : Checks, target : Blob) : [Types.EngineId] {
		let waiting = Array.filter<Types.Engine>(upgradable(engines, creations), func(engine) = onTarget(engine, checks, target) == null);
		Array.map<Types.Engine, Types.EngineId>(waiting, func(engine) = engine.id);
	};

	/// The engines a pass upgrades next, [PER_PASS] at most: those
	/// [pending], unless a try of their operator ended in an error less than
	/// [RETRY_NS] before `now` and is not `waived`. Canaries come first; the others wait until
	/// every upgradable canary runs `target` and, if this canister put it
	/// there, has for [CANARY_SOAK_NS]. None while the roll-out is off or
	/// halted.
	public func select(engines : [Types.Engine], creations : Operators.Creations, checks : Checks, waived : Types.EngineId -> Bool, rollout : Rollout, target : Blob, now : Types.Timestamp) : [Types.EngineId] {
		if (not rollout.settings.enabled or rollout.halted != null) return [];
		let candidates = upgradable(engines, creations);
		let isCanary = func(id : Types.EngineId) : Bool = Array.contains(rollout.settings.canaries, Text.equal, id);
		let canariesDone = Array.all<Types.Engine>(
			candidates,
			func(engine) {
				if (not isCanary(engine.id)) return true;
				switch (onTarget(engine, checks, target)) {
					case (?{ upgraded_at = ?at }) now - at >= CANARY_SOAK_NS;
					case (?_) true;
					case null false;
				};
			}
		);
		let resting = func(engine : Types.Engine) : Bool {
			switch (Map.get(checks, Text.compare, engine.id)) {
				case (?{ operator; checked_at; error = ?_ }) ?operator == engine.engine_operator_id and now - checked_at < RETRY_NS and not waived(engine.id);
				case _ false;
			};
		};
		let waiting = Array.filter<Types.Engine>(candidates, func(engine) = onTarget(engine, checks, target) == null and not resting(engine));
		let canaries = Array.filter<Types.Engine>(waiting, func(engine) = isCanary(engine.id));
		let others = if (canariesDone) Array.filter<Types.Engine>(waiting, func(engine) = not isCanary(engine.id)) else [];
		let ordered = Array.concat(canaries, others);
		Array.tabulate<Types.EngineId>(Nat.min(ordered.size(), PER_PASS), func(i) = ordered[i].id);
	};

	public class Service(
		checks : Checks,
		creations : Operators.Creations,
		engines : Engines.Service,
		env : {
			upload : () -> ?Upload;
			rollout : () -> Rollout;
			inference : () -> Operators.Inference;
			self : () -> Principal;
			now : () -> Types.Timestamp;
		}
	) {

		// Engines an upgrade of the operator is in flight for. Transient: an
		// upgrade of this canister ends every call in flight.
		let upgrading = Map.empty<Types.EngineId, ()>();

		// Engines whose failed try the next pass takes up at once rather than
		// [RETRY_NS] after ([retryNow]), until it does. Their checks stay, so
		// when a canary was upgraded is not lost. Transient: an upgrade of
		// this canister waives nothing, and the waits restart.
		let waivers = Map.empty<Types.EngineId, ()>();

		/// [select] on this canister's engines.
		public func due() : [Types.EngineId] {
			let rollout = env.rollout();
			if (not rollout.settings.enabled or rollout.halted != null) return [];
			let ?upload = env.upload() else return [];
			select(engines.all(), creations, checks, func(id) = Map.containsKey(waivers, Text.compare, id), rollout, upload.hash, env.now());
		};

		/// [pending] on this canister's engines; all of them before a wasm is
		/// uploaded.
		public func left() : [Types.EngineId] {
			switch (env.upload()) {
				case (?upload) pending(engines.all(), creations, checks, upload.hash);
				case null Array.map<Types.Engine, Types.EngineId>(upgradable(engines.all(), creations), func(engine) = engine.id);
			};
		};

		public func get(id : Types.EngineId) : ?Check = Map.get(checks, Text.compare, id);

		public func list() : [CheckRow] {
			Iter.toArray(Iter.map<(Types.EngineId, Check), CheckRow>(Map.entries(checks), func(entry) = { engine_id = entry.0; check = entry.1 }));
		};

		/// Forget the checks of engines that are gone or deleted.
		public func forgetGone() {
			let gone = Iter.toArray(
				Iter.filter<Types.EngineId>(
					Map.keys(checks),
					func(id) = switch (engines.get(id)) {
						case (?{ deleted_at = null }) false;
						case _ true;
					}
				)
			);
			for (id in gone.vals()) Map.remove(checks, Text.compare, id);
		};

		/// Have the next pass try every operator whose last try ended in an
		/// error at once rather than [RETRY_NS] after. Their checks stay.
		public func retryNow() {
			for ((id, check) in Map.entries(checks)) {
				if (check.error != null) Map.add(waivers, Text.compare, id, ());
			};
		};

		/// Bring `id`'s operator to the wasm in place, and record how it went.
		public func upgrade(id : Types.EngineId) : async* Outcome {
			let ?engine = engines.get(id) else return #refused(#NotFound);
			if (engine.deleted_at != null) return #refused(#NotFound);
			let ?operator = engine.engine_operator_id else return #refused(#BadRequest("engine " # id # " has no operator"));
			if (Map.containsKey(creations, Text.compare, id)) return #refused(#BadRequest("engine " # id # "'s operator is still being installed"));
			let ?upload = env.upload() else return #refused(#BadRequest("no engine-operator wasm uploaded"));
			if (Map.containsKey(upgrading, Text.compare, id)) return #refused(#BadRequest("an upgrade of engine " # id # "'s operator is in flight"));
			Map.remove(waivers, Text.compare, id);
			Map.add(upgrading, Text.compare, id, ());
			try { await* run(id, operator, upload) } finally {
				Map.remove(upgrading, Text.compare, id);
			};
		};

		func run(id : Types.EngineId, operator : Principal, upload : Upload) : async* Outcome {
			let ic = Management.ic();
			let name = "operator " # Principal.toText(operator);
			let status = try {
				await (with timeout = Operator.CALL_TIMEOUT_SECONDS) ic.canister_status({
					canister_id = operator;
				});
			} catch (e) {
				return retry(id, operator, null, "canister_status on " # name # " failed: " # Error.message(e));
			};

			if (status.module_hash == ?upload.hash) {
				if (status.status == #running) return settle(id, operator, upload.hash, null);
				// An earlier try may have left it stopped. It runs the wasm
				// from now on, so a canary's soak starts again.
				switch (await* start(operator)) {
					case (?stopped) return halt(id, operator, status.module_hash, ?env.now(), stopped);
					case null return settle(id, operator, upload.hash, ?env.now());
				};
			};
			switch (status.module_hash) {
				case (?hash) {
					if (not Array.contains(env.rollout().upgrade_from, Blob.equal, hash)) {
						return retry(id, operator, status.module_hash, name # " runs a wasm this canister did not hold before the one in place: left alone");
					};
				};
				case null return retry(id, operator, null, name # " runs no wasm: left alone");
			};

			try {
				await (with timeout = UPGRADE_TIMEOUT_SECONDS) ic.stop_canister({
					canister_id = operator;
				});
			} catch (e) {
				// A stop that timed out leaves it stopping: started again.
				let stopFailed = "stop_canister on " # name # " failed: " # Error.message(e);
				switch (await* start(operator)) {
					case (?stopped) return halt(id, operator, status.module_hash, null, stopFailed # "; " # stopped);
					case null return retry(id, operator, status.module_hash, stopFailed);
				};
			};
			let inference = env.inference();
			let args : ?Operators.OperatorInitArgs = ?{
				engine_owner = null;
				platform_admin = null;
				engine_canister = ?env.self();
				engine_id = ?id;
				iig_canister = inference.iig_canister;
				inference_providers = ?inference.providers;
			};
			let installed : ?Text = try {
				await (with timeout = UPGRADE_TIMEOUT_SECONDS) ic.install_code({
					mode = #upgrade(?{ skip_pre_upgrade = null; wasm_memory_persistence = ?#keep });
					canister_id = operator;
					wasm_module = upload.wasm;
					arg = to_candid (args);
					sender_canister_version = null;
				});
				null;
			} catch (e) {
				?("install_code on " # name # " failed: " # Error.message(e));
			};
			let restarted = await* start(operator);
			switch (installed, restarted) {
				case (null, null) settle(id, operator, upload.hash, ?env.now());
				case (null, ?stopped) halt(id, operator, ?upload.hash, ?env.now(), stopped);
				case (?failed, null) halt(id, operator, null, null, failed);
				case (?failed, ?stopped) halt(id, operator, null, null, failed # "; " # stopped);
			};
		};

		func start(operator : Principal) : async* ?Text {
			try {
				await (with timeout = Operator.CALL_TIMEOUT_SECONDS) Management.ic().start_canister({
					canister_id = operator;
				});
				null;
			} catch (e) {
				?("start_canister on operator " # Principal.toText(operator) # " failed, it may be left stopped: " # Error.message(e));
			};
		};

		func settle(id : Types.EngineId, operator : Principal, hash : Blob, upgradedAt : ?Types.Timestamp) : Outcome {
			// Found on the wasm again: still upgraded when it was.
			let upgraded_at = switch (upgradedAt, Map.get(checks, Text.compare, id)) {
				case (?at, _) ?at;
				case (null, ?previous) if (previous.operator == operator and previous.module_hash == ?hash) previous.upgraded_at else null;
				case (null, null) null;
			};
			let check = {
				operator;
				module_hash = ?hash;
				checked_at = env.now();
				upgraded_at;
				error = null;
			};
			Map.add(checks, Text.compare, id, check);
			#ok(check);
		};

		func record(id : Types.EngineId, operator : Principal, moduleHash : ?Blob, upgradedAt : ?Types.Timestamp, message : Text) {
			Map.add(
				checks,
				Text.compare,
				id,
				{
					operator;
					module_hash = moduleHash;
					checked_at = env.now();
					upgraded_at = upgradedAt;
					error = ?message;
				}
			);
		};

		func retry(id : Types.EngineId, operator : Principal, moduleHash : ?Blob, message : Text) : Outcome {
			record(id, operator, moduleHash, null, message);
			#retry(message);
		};

		func halt(id : Types.EngineId, operator : Principal, moduleHash : ?Blob, upgradedAt : ?Types.Timestamp, message : Text) : Outcome {
			record(id, operator, moduleHash, upgradedAt, message);
			#halt(message);
		};
	};
};
