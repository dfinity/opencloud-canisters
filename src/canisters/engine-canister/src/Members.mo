/// Which engines each principal is on, as the engines' operators report their
/// members (`reportMembers`), so `listMyEngines` can answer a principal its own
/// engines without the console asking every operator, and
/// `listUnreportedEngines` can name the engines whose operator has not
/// reported, which only that operator can answer for. No roles: the operator
/// keeps the team and answers roles itself (`myRole`); this only says where to
/// ask.
///
/// One entry per engine, the operator that reported it and the members it
/// named, replaced whole by the next report: a report lost or sent twice costs
/// nothing the next one does not repair. The reverse index, member → engines,
/// keeps `listMyEngines` off a walk over every report; the two are only ever
/// written together, here.
///
/// An entry goes with its engine and with its operator: `Engines.Service` drops
/// it on a soft delete, which every subscription that ends makes, on a hard
/// delete, and when the engine is given another operator. So every entry is a
/// live engine's current operator's, and [Service.size] counts the engines
/// whose operator reports.
///
/// The write helpers mutate the captured maps in place, like every other
/// store.

import Array "mo:core/Array";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Option "mo:core/Option";
import Principal "mo:core/Principal";
import Set "mo:core/Set";
import Text "mo:core/Text";

import Types "./Types";

module {

	public type Report = {
		/// The operator that sent it: an entry counts only while this is still
		/// the engine's `engine_operator_id`.
		operator : Principal;
		members : [Principal];
	};

	public type Store = {
		reports : Map.Map<Types.EngineId, Report>;
		engines : Map.Map<Principal, Set.Set<Types.EngineId>>;
	};

	/// The most members one report may name: the operator's own caps, one
	/// `#EngineOwner`, 25 `#EngineAdmin`s, 50 `#EngineDeveloper`s and its
	/// `#PlatformAdmin` (`engine-operator/src/Acl.mo`).
	public let MAX_MEMBERS : Nat = 77;

	public func empty() : Store = {
		reports = Map.empty<Types.EngineId, Report>();
		engines = Map.empty<Principal, Set.Set<Types.EngineId>>();
	};

	public class Service(store : Store) {

		public func get(id : Types.EngineId) : ?Report = Map.get(store.reports, Text.compare, id);

		/// How many engines have a report.
		public func size() : Nat = Map.size(store.reports);

		/// `caller`'s report of the members of `engine`, the record of the
		/// engine it names: `#NotFound` for none, `#Unauthorized` unless the
		/// caller is the engine's registered operator — its owner and a
		/// platform admin are refused too — and `#BadRequest` for a deleted
		/// engine, whose members went with it. Then the report replaces the
		/// engine's entry ([replace]).
		public func report(caller : Principal, engine : ?Types.Engine, members : [Principal]) : Types.Result<()> {
			let ?e = engine else return #err(#NotFound);
			if (e.engine_operator_id != ?caller) return #err(#Unauthorized);
			if (Option.isSome(e.deleted_at)) return #err(#BadRequest("engine is deleted"));
			replace(e.id, caller, members);
		};

		/// `caller`'s engines, each with its operator, in id order: those it
		/// owns (`owned`, its live engines off the records, so an owner is
		/// listed before its operator ever reports), and those whose last report
		/// names it, while the engine is live and the operator that reported is
		/// still its own (`engineOf` reads the record). Nothing for the
		/// anonymous principal.
		public func mine(caller : Principal, owned : [Types.Engine], engineOf : Types.EngineId -> ?Types.Engine) : [Types.MyEngine] {
			if (Principal.isAnonymous(caller)) return [];
			let found = Map.empty<Types.EngineId, ?Principal>();
			for (engine in owned.vals()) {
				Map.add(found, Text.compare, engine.id, engine.engine_operator_id);
			};
			let ?named = Map.get(store.engines, Principal.compare, caller) else return listed(found);
			for (id in Set.values(named)) {
				switch (engineOf(id), get(id)) {
					case (?{ deleted_at = null; engine_operator_id = ?operator }, ?{ operator = reporter }) {
						if (Principal.equal(operator, reporter)) Map.add(found, Text.compare, id, ?operator);
					};
					case _ ();
				};
			};
			listed(found);
		};

		/// Whether the last report of `engine`'s current operator names `caller`.
		public func isMember(caller : Principal, engine : Types.Engine) : Bool {
			let ?named = Map.get(store.engines, Principal.compare, caller) else return false;
			if (not Set.contains(named, Text.compare, engine.id)) return false;
			switch (get(engine.id), engine.engine_operator_id) {
				case (?{ operator = reporter }, ?operator) Principal.equal(operator, reporter);
				case _ false;
			};
		};

		/// The engines among `engines` whose members [mine] cannot list: live,
		/// with an operator, and no report from that operator. Each with its
		/// operator, which alone can say who is on it, in the order given.
		/// Empties as the operators report.
		public func unreported(engines : [Types.Engine]) : [Types.UnreportedEngine] {
			Array.filterMap<Types.Engine, Types.UnreportedEngine>(
				engines,
				func(engine) {
					let { deleted_at = null; engine_operator_id = ?operator } = engine else return null;
					let reported = switch (get(engine.id)) {
						case (?{ operator = reporter }) Principal.equal(operator, reporter);
						case null false;
					};
					if (reported) null else ?{ engine_id = engine.id; engine_operator_id = operator };
				}
			);
		};

		func listed(found : Map.Map<Types.EngineId, ?Principal>) : [Types.MyEngine] {
			Array.map<(Types.EngineId, ?Principal), Types.MyEngine>(
				Map.toArray(found),
				func((engine_id, engine_operator_id)) = { engine_id; engine_operator_id }
			);
		};

		/// Replace the engine's entry with `operator`'s report of `members`,
		/// each once. More than [MAX_MEMBERS] is refused before anything
		/// changes. The anonymous principal is never kept.
		func replace(id : Types.EngineId, operator : Principal, members : [Principal]) : Types.Result<()> {
			if (members.size() > MAX_MEMBERS) {
				return #err(#BadRequest("a report names at most " # Nat.toText(MAX_MEMBERS) # " members"));
			};
			let named = Set.empty<Principal>();
			for (p in members.vals()) {
				if (not Principal.isAnonymous(p)) Set.add(named, Principal.compare, p);
			};
			drop(id);
			for (p in Set.values(named)) {
				let ids = switch (Map.get(store.engines, Principal.compare, p)) {
					case (?ids) ids;
					case null {
						let ids = Set.empty<Types.EngineId>();
						Map.add(store.engines, Principal.compare, p, ids);
						ids;
					};
				};
				Set.add(ids, Text.compare, id);
			};
			Map.add(store.reports, Text.compare, id, { operator; members = Set.toArray(named) });
			#ok(());
		};

		/// Forget the engine's entry, and the engine on each member it named.
		/// Idempotent.
		public func drop(id : Types.EngineId) {
			let ?last = Map.get(store.reports, Text.compare, id) else return;
			for (p in last.members.vals()) {
				switch (Map.get(store.engines, Principal.compare, p)) {
					case (?ids) {
						Set.remove(ids, Text.compare, id);
						if (Set.isEmpty(ids)) Map.remove(store.engines, Principal.compare, p);
					};
					case null ();
				};
			};
			Map.remove(store.reports, Text.compare, id);
		};
	};
};
