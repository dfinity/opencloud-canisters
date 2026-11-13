/// The roll-out of the engine-operator wasm in place (`setOperatorWasm`) to
/// the operators already installed. An install never touches an operator
/// again, so without it each new wasm reaches only the operators installed
/// after it.
///
/// Off until a platform admin turns it on (`setOperatorRollout`). Then a
/// pass, every minute and as soon as a new wasm is uploaded, upgrades the
/// operators not known to run the wasm in place, one at a time ([select]):
/// the canaries first, and the others once every canary has run it for
/// [CANARY_SOAK_NS]; with no canaries, every operator at once. Each upgrade ([Service.upgrade])
/// reads the operator's status, stops it (Motoko refuses an upgrade with
/// callbacks pending), installs the wasm in upgrade mode with its memory kept,
/// and starts it again however the install went. It passes what the operator
/// re-applies on every install: this canister, the engine's id and the
/// inference settings in place. Its owner and platform admin are seeded once,
/// at its install, and stay.
///
/// Only an operator running a wasm this canister held before the one in place
/// (`Rollout.upgrade_from`) is upgraded. One running anything else, built and
/// installed some other way, is left alone and reported. An operator whose
/// subnet does not answer, or that would not stop, is tried again [RETRY_NS]
/// later, and the others go on.
///
/// A failed install, or an operator left stopped, may be the wasm's fault or
/// the operator's own: its engine's owner administers the subnet it runs on.
/// On a canary it halts the roll-out until a platform admin turns it on
/// again, since the platform chose the canaries to vouch for the wasm. Any
/// other operator is set aside ([SetAside]): reported, and tried again after
/// a wait that doubles with each failure in a row, from [RETRY_NS] up to
/// [MAX_SET_ASIDE_NS], while the pass goes on to the others. A failed upgrade
/// keeps the code the operator had, so the ones set aside keep running. Once
/// the operators of [HALT_OWNERS] different engine owners are set aside on
/// the same wasm, the wasm is the likelier cause, and the roll-out halts.
/// Turning it on again excuses the operators set aside so far: they are tried
/// at once and no longer count toward a halt, so an operator that keeps
/// failing cannot hold the others back.
///
/// Every call into the engine's subnet is bounded-wait and carries no cycles,
/// as a cloud engine requires.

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

	/// An operator whose upgrade to `target` failed in a pass, for a reason
	/// that may be its own: the pass goes on to the others, and tries it
	/// again from `retry_at`. Dropped once it runs the wasm in place.
	public type SetAside = {
		operator : Principal;
		/// The SHA-256 of the wasm it failed to take.
		target : Blob;
		/// Failed tries in a row on `target`.
		failures : Nat;
		/// Why the last one failed.
		error : Text;
		failed_at : Types.Timestamp;
		/// Not tried again before, unless a platform admin turns the
		/// roll-out on again.
		retry_at : Types.Timestamp;
		/// Whether it counts toward a halt ([HALT_OWNERS]): `false` once a
		/// platform admin turned the roll-out on again after it was set
		/// aside, until a newer wasm fails on it.
		counted : Bool;
	};

	public type SetAsides = Map.Map<Types.EngineId, SetAside>;

	public type SetAsideRow = { engine_id : Types.EngineId; set_aside : SetAside };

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
		/// The operators set aside, on the wasm in place or one before it.
		set_aside : [SetAsideRow];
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
		/// The install of `target` failed, or the operator may be left
		/// stopped: the wasm may be at fault, or the operator.
		#failed : { operator : Principal; target : Blob; error : Text };
		/// Nothing was tried: no such engine, no operator, an install still
		/// under way, no wasm, or an upgrade of it already in flight.
		#refused : Types.EngineError;
	};

	/// How long every canary runs the wasm in place before the other
	/// operators are upgraded.
	public let CANARY_SOAK_NS : Types.Timestamp = 1_800_000_000_000;

	/// How long the pass waits to try an operator again after a `#retry`.
	public let RETRY_NS : Types.Timestamp = 3_600_000_000_000;

	/// The longest wait before an operator set aside is tried again.
	public let MAX_SET_ASIDE_NS : Types.Timestamp = 86_400_000_000_000;

	/// How many engine owners' operators must be set aside on one wasm for
	/// the roll-out to halt. One owner can make its own operators fail; the
	/// operators of several failing the same way point at the wasm.
	public let HALT_OWNERS : Nat = 3;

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

	/// How long an operator set aside after `failures` failed tries in a row
	/// waits: [RETRY_NS], doubling with each, [MAX_SET_ASIDE_NS] at most.
	public func backoff(failures : Nat) : Types.Timestamp {
		var wait = RETRY_NS;
		var n = 1;
		while (n < failures and wait < MAX_SET_ASIDE_NS) {
			wait *= 2;
			n += 1;
		};
		if (wait > MAX_SET_ASIDE_NS) MAX_SET_ASIDE_NS else wait;
	};

	/// Set `id`'s `operator` aside after its upgrade to `target` failed with
	/// `error` at `now`, and answer the entry. A failure on another operator
	/// or another wasm starts the count again; an operator excused by
	/// turning the roll-out on stays excused while it fails on the same wasm.
	public func setAside(setAsides : SetAsides, id : Types.EngineId, operator : Principal, target : Blob, error : Text, now : Types.Timestamp) : SetAside {
		let previous = switch (Map.get(setAsides, Text.compare, id)) {
			case (?entry) if (entry.operator == operator and entry.target == target) ?entry else null;
			case null null;
		};
		let entry : SetAside = switch (previous) {
			case (?entry) {
				let failures = entry.failures + 1;
				{ entry with failures; error; failed_at = now; retry_at = now + backoff(failures) };
			};
			case null {
				{
					operator;
					target;
					failures = 1;
					error;
					failed_at = now;
					retry_at = now + backoff(1);
					counted = true;
				};
			};
		};
		Map.add(setAsides, Text.compare, id, entry);
		entry;
	};

	/// How many engine owners have an operator set aside on `target` that
	/// counts toward a halt: its engine still live, with the same operator.
	public func failingOwners(setAsides : SetAsides, engine : Types.EngineId -> ?Types.Engine, target : Blob) : Nat {
		var owners : [Principal] = [];
		for ((id, entry) in Map.entries(setAsides)) {
			if (entry.counted and entry.target == target) {
				switch (engine(id)) {
					case (?{ owner; deleted_at = null; engine_operator_id = ?operator }) {
						if (operator == entry.operator and not Array.contains(owners, Principal.equal, owner)) {
							owners := Array.concat(owners, [owner]);
						};
					};
					case _ ();
				};
			};
		};
		owners.size();
	};

	/// How many owners' operators set aside on `target` halt the roll-out:
	/// [HALT_OWNERS] or more, while `target` is still the wasm in place
	/// (`current`). Failures on a wasm since replaced, from upgrades that
	/// were under way at the upload, say nothing of the one rolling out now.
	public func haltOwners(setAsides : SetAsides, engine : Types.EngineId -> ?Types.Engine, target : Blob, current : ?Blob) : ?Nat {
		if (current != ?target) return null;
		let owners = failingOwners(setAsides, engine, target);
		if (owners >= HALT_OWNERS) ?owners else null;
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

	/// The engines a pass upgrades next, in order: those [pending], but for
	/// those not `waived` whose operator's last try ended in an error less
	/// than [RETRY_NS] before `now`, or is set aside on `target` until after
	/// `now`. Canaries come first; the others wait until
	/// every upgradable canary runs `target` and, if this canister put it
	/// there, has for [CANARY_SOAK_NS]. None while the roll-out is off or
	/// halted.
	public func select(engines : [Types.Engine], creations : Operators.Creations, checks : Checks, setAsides : SetAsides, waived : Types.EngineId -> Bool, rollout : Rollout, target : Blob, now : Types.Timestamp) : [Types.EngineId] {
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
			if (waived(engine.id)) return false;
			let failed = switch (Map.get(checks, Text.compare, engine.id)) {
				case (?{ operator; checked_at; error = ?_ }) ?operator == engine.engine_operator_id and now - checked_at < RETRY_NS;
				case _ false;
			};
			let setAside = switch (Map.get(setAsides, Text.compare, engine.id)) {
				case (?entry) ?entry.operator == engine.engine_operator_id and entry.target == target and now < entry.retry_at;
				case null false;
			};
			failed or setAside;
		};
		let waiting = Array.filter<Types.Engine>(candidates, func(engine) = onTarget(engine, checks, target) == null and not resting(engine));
		let canaries = Array.filter<Types.Engine>(waiting, func(engine) = isCanary(engine.id));
		let others = if (canariesDone) Array.filter<Types.Engine>(waiting, func(engine) = not isCanary(engine.id)) else [];
		Array.map<Types.Engine, Types.EngineId>(Array.concat(canaries, others), func(engine) = engine.id);
	};

	public class Service(
		checks : Checks,
		setAsides : SetAsides,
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
		// [RETRY_NS] after, or at its `retry_at` when set aside ([retryNow]),
		// until it does. Their checks stay, so when a canary was upgraded is
		// not lost. Transient: an upgrade of this canister waives nothing,
		// and the waits restart.
		let waivers = Map.empty<Types.EngineId, ()>();

		/// [select] on this canister's engines.
		public func due() : [Types.EngineId] {
			let rollout = env.rollout();
			if (not rollout.settings.enabled or rollout.halted != null) return [];
			let ?upload = env.upload() else return [];
			select(engines.all(), creations, checks, setAsides, func(id) = Map.containsKey(waivers, Text.compare, id), rollout, upload.hash, env.now());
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

		public func listSetAside() : [SetAsideRow] {
			Iter.toArray(Iter.map<(Types.EngineId, SetAside), SetAsideRow>(Map.entries(setAsides), func(entry) = { engine_id = entry.0; set_aside = entry.1 }));
		};

		/// Forget the checks, and the operators set aside, of engines that
		/// are gone or deleted.
		public func forgetGone() {
			let isGone = func(id : Types.EngineId) : Bool = switch (engines.get(id)) {
				case (?{ deleted_at = null }) false;
				case _ true;
			};
			let gone = Iter.toArray(Iter.filter<Types.EngineId>(Map.keys(checks), isGone));
			for (id in gone.vals()) Map.remove(checks, Text.compare, id);
			let goneSetAside = Iter.toArray(Iter.filter<Types.EngineId>(Map.keys(setAsides), isGone));
			for (id in goneSetAside.vals()) Map.remove(setAsides, Text.compare, id);
		};

		/// Have the next pass try at once every operator whose last try
		/// ended in an error, or that is set aside. Their checks stay. Those
		/// set aside so far no longer count toward a halt: a platform admin
		/// has seen them and turned the roll-out on again.
		public func retryNow() {
			for ((id, check) in Map.entries(checks)) {
				if (check.error != null) Map.add(waivers, Text.compare, id, ());
			};
			let excused = Iter.toArray(Map.entries(setAsides));
			for ((id, entry) in excused.vals()) {
				Map.add(waivers, Text.compare, id, ());
				Map.add(setAsides, Text.compare, id, { entry with counted = false });
			};
		};

		/// Record that a pass's upgrade of `id`'s `operator` to `target` failed
		/// with `error` (`#failed`), and answer why the roll-out halts, if it
		/// must: `id` is a canary, or, with it set aside, the operators of
		/// [HALT_OWNERS] engine owners failed on `target`, still the wasm in
		/// place ([haltOwners]). An operator that is no longer the live
		/// engine's, replaced or deleted while the upgrade awaited, is not
		/// set aside: its successor was never tried.
		public func failed(id : Types.EngineId, operator : Principal, target : Blob, error : Text) : ?Text {
			if (Array.contains(env.rollout().settings.canaries, Text.equal, id)) return ?error;
			switch (engines.get(id)) {
				case (?{ deleted_at = null; engine_operator_id = ?current }) if (current != operator) return null;
				case _ return null;
			};
			ignore setAside(setAsides, id, operator, target, error, env.now());
			let current = switch (env.upload()) {
				case (?upload) ?upload.hash;
				case null null;
			};
			switch (haltOwners(setAsides, engines.get, target, current)) {
				case (?owners) ?(error # "; the operators of " # Nat.toText(owners) # " engine owners failed on this wasm");
				case null null;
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
					case (?stopped) return fail(id, operator, upload.hash, status.module_hash, ?env.now(), stopped);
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
					case (?stopped) return fail(id, operator, upload.hash, status.module_hash, null, stopFailed # "; " # stopped);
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
				case (null, ?stopped) fail(id, operator, upload.hash, ?upload.hash, ?env.now(), stopped);
				case (?failed, null) fail(id, operator, upload.hash, null, null, failed);
				case (?failed, ?stopped) fail(id, operator, upload.hash, null, null, failed # "; " # stopped);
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
			Map.remove(setAsides, Text.compare, id);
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

		func fail(id : Types.EngineId, operator : Principal, target : Blob, moduleHash : ?Blob, upgradedAt : ?Types.Timestamp, message : Text) : Outcome {
			record(id, operator, moduleHash, upgradedAt, message);
			#failed({ operator; target; error = message });
		};
	};
};
