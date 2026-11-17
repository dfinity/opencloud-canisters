/// Engine CRUD. Uses `mo:core/Map`, which is mutable — helpers mutate
/// the captured stores in place and return results/values (no functional
/// store threading). `main.mo` owns the stable state and binds it into
/// the service once, at actor-init time.
///
/// A create/backfill/delete touches four stores at once (engine row,
/// metadata, ACL, `(name, slug)` index), so the service holds the engine
/// store directly and delegates the other three to their own services —
/// callers get `persistNew(owner, args)` instead of a six-argument call
/// that has to name every store. A delete, and a new operator, also drop
/// what the engine's operator reported of its members (`Members`): a report
/// is only ever the live engine's current operator's.

import Array "mo:core/Array";
import Char "mo:core/Char";
import Int "mo:core/Int";
import Iter "mo:core/Iter";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Option "mo:core/Option";
import Principal "mo:core/Principal";
import Set "mo:core/Set";
import Text "mo:core/Text";
import Time "mo:core/Time";

import Acl "./Acl";
import Members "./Members";
import Metadata "./Metadata";
import NameSlugIndex "./NameSlugIndex";
import Slug "./Slug";
import Types "./Types";

module {

	public type Store = Map.Map<Types.EngineId, Types.Engine>;

	/// How far `reserveLabel` walks before giving up. Reaching it needs on
	/// the order of this many engines sharing one slugified name, against a
	/// slur space of 36³ = 46,656 per name.
	let MAX_SLUR_ATTEMPTS : Nat = 64;

	/// The most characters a name may have when it is written (`checkNew`,
	/// `rename`), the console's own cap. The DNS budget is measured on the
	/// slug, which drops every run of other characters to one `-`, so it
	/// bounds nothing of the name as stored.
	public let MAX_NAME_CHARS : Nat = 64;

	/// `name`'s first `chars` characters.
	public func truncateName(name : Text, chars : Nat) : Text = Text.fromIter(Iter.take(name.chars(), chars));

	/// `engine-` and a lowercase, hyphenated v4 UUID: the id the backend
	/// mints for every engine, and the one shape a user reserving an engine
	/// themselves may bring. Anything else is a platform admin's to make.
	public func isUserMintedId(id : Types.EngineId) : Bool {
		let ?rest = Text.stripStart(id, #text "engine-") else return false;
		let chars = Text.toArray(rest);
		if (chars.size() != 36) return false;
		for ((i, c) in Array.enumerate(chars)) {
			switch (i) {
				case (8 or 13 or 18 or 23) { if (c != '-') return false };
				case (14) { if (c != '4') return false };
				case (19) { if (c != '8' and c != '9' and c != 'a' and c != 'b') return false };
				case _ { if (not (Char.isDigit(c) or (c >= 'a' and c <= 'f'))) return false };
			};
		};
		true;
	};

	public class Service(
		store : Store,
		acl : Acl.Service,
		metadata : Metadata.Service,
		nameSlugIndex : NameSlugIndex.Service,
		members : Members.Service
	) {

		public func get(id : Types.EngineId) : ?Types.Engine = Map.get(store, Text.compare, id);

		/// The owners of the engines the canister holds with a subnet: those
		/// it built an engine for, a purchase that was paid for or a platform
		/// admin's. Built once from the store when the service is (on every
		/// upgrade), then kept by [stampSubnet] and [backfill]; an owner stays
		/// in it until the next upgrade after their record is removed. One
		/// entry per engine built at most, so it grows with what was paid
		/// for, not with principals minted for free.
		let builders = Set.empty<Principal>();
		for (engine in Map.values(store)) {
			if (Option.isSome(engine.subnet_id)) Set.add(builders, Principal.compare, engine.owner);
		};

		/// Whether the canister built an engine for `owner` ([builders]).
		public func hasBuilt(owner : Principal) : Bool = Set.contains(builders, Principal.compare, owner);

		public func all() : [Types.Engine] = Iter.toArray(Map.values(store));

		/// The most characters of an engine's name a funding position carries.
		public let POSITION_NAME_CHARS : Nat = 64;

		/// The engine's display name (`Metadata.name`), its first
		/// [`POSITION_NAME_CHARS`] characters; `null` for an engine with no
		/// metadata.
		public func nameOf(id : Types.EngineId) : ?Text {
			switch (metadata.get(id)) {
				// Its first characters only: a name written before
				// `MAX_NAME_CHARS` can be any size, and the processor reads every
				// position in one reply, which one such name could push past the
				// inter-canister limit.
				case (?m) ?truncateName(m.name, POSITION_NAME_CHARS);
				case null null;
			};
		};

		/// First live (non-soft-deleted) engine whose `subnet_id`
		/// matches. `subnet_id` is unique across live engines, so at
		/// most one row matches.
		public func bySubnet(subnetId : Principal) : ?Types.Engine {
			for (engine in Map.values(store)) {
				if (Option.isNull(engine.deleted_at)) {
					switch (engine.subnet_id) {
						case (?sid) if (Principal.equal(sid, subnetId)) return ?engine;
						case null ();
					};
				};
			};
			null;
		};

		/// Live (non-soft-deleted) engines owned by `owner`.
		public func byOwner(owner : Principal) : [Types.Engine] {
			let out = List.empty<Types.Engine>();
			for (engine in Map.values(store)) {
				if (Option.isNull(engine.deleted_at) and Principal.equal(engine.owner, owner)) {
					List.add(out, engine);
				};
			};
			List.toArray(out);
		};

		/// Reserve a free label for `id` under `name`, starting from the
		/// caller's `requested` slur and deriving fresh ones until the
		/// `(name-slug, slur)` pair is free. Returns the slur actually taken.
		///
		/// The caller's slur is a **hint, not a command**. Two engines are
		/// allowed to share a name — that is the entire reason a slur exists —
		/// so a taken pair must move the engine onto a free slur rather than
		/// refuse the operation. There is no input the caller could correct: a
		/// slur is not theirs to choose.
		///
		/// Since this canister owns the index it can keep walking until it
		/// finds a gap, so success is guaranteed rather than probabilistic.
		/// The bound only exists so a pathological state cannot spin: hitting
		/// it needs on the order of [`MAX_SLUR_ATTEMPTS`] engines sharing one
		/// name slug.
		func reserveLabel(
			id : Types.EngineId,
			name : Text,
			requested : Text
		) : Types.Result<Text> {
			var slur = requested;
			var attempt = 0;
			loop {
				switch (nameSlugIndex.reserve(name, slur, id)) {
					case (#ok(())) return #ok(slur);
					case (#err e) {
						if (attempt >= MAX_SLUR_ATTEMPTS) return #err(e);
						slur := Slug.deriveSlur(id, name, attempt);
						attempt += 1;
					};
				};
			};
		};

		func nameTooLong(name : Text) : Types.EngineError = #BadRequest(
			"name is too long: its DNS-safe form is "
			# Nat.toText(Text.size(Slug.slugifyName(name)))
			# " characters, and the domain label allows at most "
			# Nat.toText(Slug.MAX_NAME_SLUG_LEN)
		);

		/// Refuse a label the platform could not issue as one engine's own
		/// DNS name: a slur outside `Slug.isWellFormedSlur`, a name whose
		/// slug is past the budget, or the two together past one label.
		/// Checked on every write that takes a slur, whoever makes it, since
		/// the label goes to DNS as stored.
		func checkLabel(name : Text, slur : Text) : Types.Result<()> {
			if (not Slug.isWellFormedSlur(slur)) {
				return #err(#BadRequest("slug must be lowercase letters, digits and single hyphens, neither first nor last"));
			};
			if (not Slug.fitsLabelBudget(name)) return #err(nameTooLong(name));
			if (not Slug.labelFits(name, slur)) return #err(labelTooLong());
			#ok(());
		};

		func tooManyChars() : Types.EngineError = #BadRequest(
			"name is too long: an engine's name has at most " # Nat.toText(MAX_NAME_CHARS) # " characters"
		);

		func labelTooLong() : Types.EngineError = #BadRequest(
			"name or slug too long: the name's DNS-safe form, \"--\" and the slug must fit "
			# Nat.toText(Slug.MAX_DNS_LABEL_LEN) # " characters"
		);

		/// What `persistNew` refuses in a new engine's id and metadata: empty
		/// fields, a name past `MAX_NAME_CHARS`, and a label the platform
		/// could not issue ([checkLabel]). Public for a caller that has to
		/// know before it clears what an earlier record left under the id
		/// (`main.mo::quoteEngine`).
		public func checkNew(id : Types.EngineId, metadata : Types.Metadata) : Types.Result<()> {
			if (id.size() == 0) return #err(#BadRequest("id must not be empty"));
			if (metadata.slug.size() == 0) return #err(#BadRequest("slug must not be empty"));
			if (metadata.name.size() == 0) return #err(#BadRequest("name must not be empty"));
			if (metadata.name.size() > MAX_NAME_CHARS) return #err(tooManyChars());
			checkLabel(metadata.name, metadata.slug);
		};

		/// Persist a new engine row (subnetId = null) + metadata + ACL
		/// owner. Idempotent by `id`: an existing row is returned as-is
		/// (a caller retrying after a crashed downstream call can safely
		/// resume — see `main.mo::createEngine`).
		///
		/// Downstream `engine-controller-canister::create_engine` is
		/// called by `main.mo`; on success `main.mo::createEngine`
		/// stamps `subnetId` via `stampSubnet` below.
		public func persistNew(
			owner : Principal,
			args : Types.CreateEngineArgs
		) : Types.Result<Types.Engine> {
			switch (Map.get(store, Text.compare, args.id)) {
				case (?existing) return #ok(existing);
				case null ();
			};
			// After the lookup: a retry resumes the record it made, which an
			// earlier release may have let through with a label it now refuses.
			switch (checkNew(args.id, args.metadata)) {
				case (#err e) return #err(e);
				case (#ok()) ();
			};

			// Claim a label. The caller's slur is a hint: a taken pair moves
			// this engine onto a free slur rather than failing, so two engines
			// may share a name. `reserveLabel` mutates the index only on
			// success, so an exhausted search aborts before any row is
			// persisted.
			let slur = switch (reserveLabel(args.id, args.metadata.name, args.metadata.slug)) {
				case (#err e) return #err(e);
				case (#ok(s)) s;
			};
			let effective : Types.Metadata = { args.metadata with slug = slur };

			let engine : Types.Engine = {
				id = args.id;
				owner = owner;
				subnet_id = null;
				node_ids = args.node_ids;
				created_at = Int.toInt64(Time.now());
				deleted_at = null;
				// Linked to its subscription by `main.mo` after the
				// subscription row is created.
				subscription_id = null;
				// Set by the backend via `setEngineOperator` once the
				// per-engine operator is installed on the subnet.
				engine_operator_id = null;
				// Opt-in, and set out-of-band via `setAllInOne`
				all_in_one = null;
			};

			Map.add(store, Text.compare, engine.id, engine);
			metadata.put(engine.id, effective);
			acl.seedOwner(engine.id, owner);
			#ok(engine);
		};

		/// Change an engine's display name, keeping its slug.
		///
		/// The name is half of the engine's platform domain
		/// (`<slugify(name)>--<slug>.<base-domain>`), so this is what a
		/// rename ultimately moves. The canister does not build or know
		/// the domain — the off-chain backend reconciles it by noticing
		/// that the name no longer matches the label it issued — but it
		/// does enforce what would otherwise leave an engine unreachable: a
		/// name must be non-empty, its slug must fit the DNS label budget,
		/// and with the slug it keeps it must fit one DNS label (see
		/// `Slug.mo`). They are checked here because the canister owns the
		/// label, and this is the only place they are checked for the
		/// console's renames: each refusal is a `#BadRequest` that says which
		/// rule the name broke. A name past `MAX_NAME_CHARS` is refused too:
		/// the engine views copy it into replies that batch other owners'
		/// engines.
		/// The name is stored trimmed of surrounding whitespace, so a blank
		/// one is empty.
		///
		/// The previous `(name, slug)` entry is deliberately **kept** —
		/// see `NameSlugIndex.mo`. Renaming away from a name does not
		/// surrender the domain it produced.
		///
		/// Idempotent: renaming to the current name is a no-op that
		/// returns the stored metadata. Returns the updated metadata so
		/// a caller can refresh its own view without a second read.
		public func rename(
			id : Types.EngineId,
			requested : Text
		) : Types.Result<Types.Metadata> {
			let engine = switch (Map.get(store, Text.compare, id)) {
				case (?e) e;
				case null return #err(#NotFound);
			};
			// A tombstoned engine has no subnet to serve a domain and is
			// not coming back; renaming it would only mint index entries.
			if (Option.isSome(engine.deleted_at)) return #err(#NotFound);

			let name = Text.trim(requested, #predicate(Char.isWhitespace));
			if (name.size() == 0) return #err(#BadRequest("name must not be empty"));
			if (name.size() > MAX_NAME_CHARS) return #err(tooManyChars());
			if (not Slug.fitsLabelBudget(name)) return #err(nameTooLong(name));

			let current = switch (metadata.get(id)) {
				case (?m) m;
				case null return #err(#NotFound);
			};
			if (current.name == name) return #ok(current);
			// The slug is kept, so the new name has to fit one label with it,
			// not only with the three characters a slug has today.
			if (not Slug.labelFits(name, current.slug)) return #err(labelTooLong());

			// Keep the slur if the new name leaves the label free, otherwise
			// move onto one that is. Renaming two engines to the same name is
			// supported — the slur is what separates them — so a collision
			// re-rolls rather than refusing a rename the caller cannot fix.
			let slur = switch (reserveLabel(id, name, current.slug)) {
				case (#err e) return #err(e);
				case (#ok(s)) s;
			};

			let updated : Types.Metadata = { name = name; slug = slur };
			metadata.put(id, updated);
			#ok(updated);
		};

		/// Apply a node-membership diff to an engine's `node_ids`
		/// creation snapshot: drop everything in `remove`, then append
		/// everything in `add` that isn't already present. Order of the
		/// surviving originals is preserved; new nodes are appended in
		/// `add` order. Intended to be called only after the downstream
		/// controller `change_subnet_membership` succeeds, so the
		/// snapshot tracks the applied change.
		public func updateNodeIds(
			id : Types.EngineId,
			add : [Principal],
			remove : [Principal]
		) : Types.Result<Types.Engine> {
			switch (Map.get(store, Text.compare, id)) {
				case null #err(#NotFound);
				case (?engine) {
					let out = List.empty<Principal>();
					// Keep existing nodes that aren't being removed.
					for (n in engine.node_ids.vals()) {
						if (not contains(remove, n)) { List.add(out, n) };
					};
					// Append additions not already present.
					for (n in add.vals()) {
						if (not contains(remove, n) and not listContains(out, n)) {
							List.add(out, n);
						};
					};
					let updated : Types.Engine = {
						engine with node_ids = List.toArray(out)
					};
					Map.add(store, Text.compare, id, updated);
					#ok(updated);
				};
			};
		};

		func contains(xs : [Principal], p : Principal) : Bool {
			for (x in xs.vals()) { if (Principal.equal(x, p)) return true };
			false;
		};

		func listContains(xs : List.List<Principal>, p : Principal) : Bool {
			for (x in List.values(xs)) { if (Principal.equal(x, p)) return true };
			false;
		};

		/// Point an engine at its (current) subscription.
		/// Idempotent overwrite of the pointer; a future re-plan swaps
		/// it. Returns the updated engine, or `#NotFound`.
		public func linkSubscription(
			id : Types.EngineId,
			subscriptionId : Types.SubscriptionId
		) : Types.Result<Types.Engine> {
			switch (Map.get(store, Text.compare, id)) {
				case null #err(#NotFound);
				case (?engine) {
					let updated : Types.Engine = {
						engine with subscription_id = ?subscriptionId
					};
					Map.add(store, Text.compare, id, updated);
					#ok(updated);
				};
			};
		};

		public func stampSubnet(
			id : Types.EngineId,
			subnetId : Principal
		) : Types.Result<Types.Engine> {
			switch (Map.get(store, Text.compare, id)) {
				case null #err(#NotFound);
				case (?engine) {
					let updated : Types.Engine = { engine with subnet_id = ?subnetId };
					Map.add(store, Text.compare, id, updated);
					Set.add(builders, Principal.compare, engine.owner);
					#ok(updated);
				};
			};
		};

		/// Record the per-engine engine-operator canister id. Idempotent
		/// overwrite of the pointer; the backend calls this once the
		/// operator is installed on the engine's subnet. Another operator
		/// than the one recorded drops the old one's report of the members.
		/// Returns the updated engine, or `#NotFound`.
		public func setEngineOperator(
			id : Types.EngineId,
			operatorId : Principal
		) : Types.Result<Types.Engine> {
			switch (Map.get(store, Text.compare, id)) {
				case null #err(#NotFound);
				case (?engine) {
					let updated : Types.Engine = {
						engine with engine_operator_id = ?operatorId
					};
					Map.add(store, Text.compare, id, updated);
					if (engine.engine_operator_id != ?operatorId) members.drop(id);
					#ok(updated);
				};
			};
		};

		/// Flag (or unflag) the engine as running all-in-one nodes.
		/// Idempotent overwrite; returns the updated engine, or
		/// `#NotFound`. Unflagging is deliberately possible: it stops the
		/// backend from provisioning further node config, and the config
		/// already written stays where it is (only the operator's own
		/// setters remove that).
		public func setAllInOne(
			id : Types.EngineId,
			enabled : Bool
		) : Types.Result<Types.Engine> {
			switch (Map.get(store, Text.compare, id)) {
				case null #err(#NotFound);
				case (?engine) {
					let updated : Types.Engine = {
						engine with all_in_one = ?enabled
					};
					Map.add(store, Text.compare, id, updated);
					#ok(updated);
				};
			};
		};

		/// Overwrite all four stores for `engine.id`. Owner is seeded as
		/// `#Owner`; `admins` are seeded as `#Admin`. Intended for
		/// backend-driven migration and tests.
		///
		/// **The caller's slug is advisory.** Everything else is written
		/// verbatim, but the label is the canister's to assign: a pair
		/// another engine already owns walks onto a free slur rather than
		/// failing (see `reserveLabel`), and the stored metadata carries
		/// the slur it settled on. This returns `()`, so a caller that
		/// needs the effective label reads the metadata back.
		///
		/// Backfilling an engine that already has metadata **adds** the new
		/// label without releasing the old one, exactly as `rename` does:
		/// the label determines a domain the engine may already be
		/// answering on, and this operation has no way to know it is safe
		/// to hand that domain to somebody else. Re-backfilling the same
		/// pair is idempotent, and `hardDelete` is what frees an engine's
		/// labels.
		public func backfill(args : Types.BackfillEngineArgs) : Types.Result<()> {
			if (args.engine.id.size() == 0) return #err(#BadRequest("id must not be empty"));
			if (args.metadata.slug.size() == 0) return #err(#BadRequest("slug must not be empty"));
			if (args.metadata.name.size() == 0) return #err(#BadRequest("name must not be empty"));
			switch (checkLabel(args.metadata.name, args.metadata.slug)) {
				case (#err e) return #err(e);
				case (#ok()) ();
			};

			let slur = switch (reserveLabel(args.engine.id, args.metadata.name, args.metadata.slug)) {
				case (#err e) return #err(e);
				case (#ok(s)) s;
			};

			let operatorBefore = switch (Map.get(store, Text.compare, args.engine.id)) {
				case (?before) before.engine_operator_id;
				case null null;
			};
			Map.add(store, Text.compare, args.engine.id, args.engine);
			if (Option.isSome(args.engine.subnet_id)) Set.add(builders, Principal.compare, args.engine.owner);
			metadata.put(args.engine.id, { args.metadata with slug = slur });
			acl.seedOwnerAndAdmins(args.engine.id, args.engine.owner, args.admins);
			if (Option.isSome(args.engine.deleted_at) or args.engine.engine_operator_id != operatorBefore) {
				members.drop(args.engine.id);
			};
			#ok(());
		};

		/// Hard-remove `id` from all stores. Idempotent — a missing id
		/// succeeds. Releases **every** `(name, slug)` entry the engine
		/// holds — its current pair plus any it kept from a rename — so
		/// the id and the names it used become genuinely reusable. This is
		/// the only operation that shrinks the index; see
		/// `NameSlugIndex.mo` for why neither a rename nor a backfill
		/// releases anything.
		public func hardDelete(id : Types.EngineId) = hardDeleteEvery([id]);

		/// [hardDelete] for each of `ids`, the name/slug index scanned once
		/// for all of them.
		public func hardDeleteEvery(ids : [Types.EngineId]) {
			nameSlugIndex.releaseEvery(Set.fromIter(ids.vals(), Text.compare));
			for (id in ids.vals()) {
				Map.remove(store, Text.compare, id);
				metadata.delete(id);
				acl.drop(id);
				members.drop(id);
			};
		};

		/// Stamp `deletedAt`, and drop the members its operator reported.
		/// Idempotent — an already-deleted row is returned unchanged. The
		/// downstream `delete_engine` call is made by `main.mo` before this
		/// is invoked.
		public func softDelete(id : Types.EngineId) : Types.Result<Types.Engine> {
			let engine = switch (Map.get(store, Text.compare, id)) {
				case (?e) e;
				case null return #err(#NotFound);
			};
			if (Option.isSome(engine.deleted_at)) return #ok(engine);
			let updated : Types.Engine = {
				engine with deleted_at = ?Int.toInt64(Time.now())
			};
			Map.add(store, Text.compare, id, updated);
			members.drop(id);
			#ok(updated);
		};

		/// Engines the caller has any role on, excluding soft-deleted rows.
		/// `roleFor` is injected so this stays pure and testable.
		public func visible(roleFor : Types.EngineId -> ?Types.Role) : [Types.Engine] {
			let out = List.empty<Types.Engine>();
			for ((id, engine) in Map.entries(store)) {
				if (Option.isNull(engine.deleted_at) and Option.isSome(roleFor(id))) {
					List.add(out, engine);
				};
			};
			List.toArray(out);
		};

		/// Live (non-soft-deleted) engines `keep` passes, a page at a time in
		/// id order: from the engine `start` names (the first when `null`; an
		/// id no engine has starts at the next one), `size` of them at most,
		/// and `next`, the id the following page starts at while any is left.
		/// `keep` is injected so this stays pure and testable.
		public func page(start : ?Types.EngineId, size : Nat, keep : Types.Engine -> Bool) : {
			engines : [Types.Engine];
			next : ?Types.EngineId;
		} {
			let entries = switch (start) {
				case (?id) Map.entriesFrom(store, Text.compare, id);
				case null Map.entries(store);
			};
			let out = List.empty<Types.Engine>();
			for ((id, engine) in entries) {
				if (Option.isNull(engine.deleted_at) and keep(engine)) {
					if (List.size(out) == size) return { engines = List.toArray(out); next = ?id };
					List.add(out, engine);
				};
			};
			{ engines = List.toArray(out); next = null };
		};

		/// Order-preserving dedupe.
		func dedupePrincipals(xs : [Principal]) : [Principal] {
			let out = List.empty<Principal>();
			for (x in xs.vals()) {
				var seen = false;
				for (y in List.values(out)) {
					if (Principal.equal(x, y)) { seen := true };
				};
				if (not seen) { List.add(out, x) };
			};
			List.toArray(out);
		};

		/// Subnet admins the canister sends downstream: the engine's ACL
		/// (owner + admins) + any extras. Deduped, order-preserved.
		public func subnetAdminsForController(id : Types.EngineId, extras : [Principal]) : [Principal] {
			dedupePrincipals(Array.flatten<Principal>([acl.subnetAdmins(id), extras]));
		};
	};
};
