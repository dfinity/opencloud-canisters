/// The registry of the engine's canisters: per canister, the domains it is served from beyond `<canister-id>.icp.net`.

import Array "mo:core/Array";
import Iter "mo:core/Iter";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Option "mo:core/Option";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Types "./Types";

module {

	public type DomainSource = Types.DomainSource;

	/// A record, so the app metadata can join it later.
	public type Entry = {
		domains : Map.Map<Text, DomainSource>;
	};

	public type Registry = Map.Map<Principal, Entry>;

	/// A copy to try a change on: what it leaves is what the change would
	/// leave in `r`, refusals and names kept in place included.
	public func clone(r : Registry) : Registry {
		let copy = Map.empty<Principal, Entry>();
		for ((id, entry) in Map.entries(r)) Map.add(copy, Principal.compare, id, { domains = Map.clone(entry.domains) });
		copy;
	};

	/// A canister's own limit. The apps of a suite also share the origins of the list they sign in through, which Internet Identity
	/// caps (`DomainFiles.MAX_ALTERNATIVE_ORIGINS`).
	public let MAX_DOMAINS_PER_CANISTER : Nat = 100;

	public let MAX_CANISTERS : Nat = 1_000;

	let MAX_DOMAIN_LENGTH : Nat = 253;
	let MAX_LABEL_LENGTH : Nat = 63;

	public type Outcome<T> = { #ok : T; #err : Text };

	public func empty() : Registry = Map.empty<Principal, Entry>();

	// --- domains -------------------------------------------------------------

	/// `domain` lowercased if it is a plain FQDN: no scheme, port, path, wildcard, trailing dot or IP address.
	public func normalizeDomain(domain : Text) : Outcome<Text> {
		let d = Text.toLower(domain);
		if (d.size() == 0) return #err("domain must not be empty");
		if (d.size() > MAX_DOMAIN_LENGTH) return #err("domain is longer than " # Nat.toText(MAX_DOMAIN_LENGTH) # " characters: " # domain);
		let labels = Iter.toArray(Text.split(d, #char '.'));
		if (labels.size() < 2) return #err("domain needs at least two labels, like example.com: " # domain);
		for (label_ in labels.values()) {
			switch (labelError(label_)) {
				case (?message) return #err(message # ": " # domain);
				case null ();
			};
		};
		if (isAllDigits(labels[labels.size() - 1])) {
			return #err("domain must be a name, not an IP address: " # domain);
		};
		#ok(d);
	};

	func labelError(label_ : Text) : ?Text {
		let n = label_.size();
		if (n == 0) return ?"domain has an empty label";
		if (n > MAX_LABEL_LENGTH) return ?("a domain label is longer than " # Nat.toText(MAX_LABEL_LENGTH) # " characters");
		if (Text.startsWith(label_, #char '-') or Text.endsWith(label_, #char '-')) {
			return ?"a domain label must not start or end with -";
		};
		for (c in label_.chars()) {
			if (not ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-')) {
				return ?"a domain may hold only letters, digits, - and dots";
			};
		};
		null;
	};

	func isAllDigits(t : Text) : Bool {
		for (c in t.chars()) {
			if (c < '0' or c > '9') return false;
		};
		true;
	};

	/// Whether the normalized `domain` is one of the engine's own domains or under one, whatever their case: the backend maps those.
	public func isPlatformName(domain : Text, engineDomains : [Text]) : Bool {
		for (raw in engineDomains.values()) {
			let d = Text.toLower(raw);
			if (domain == d or Text.endsWith(domain, #text("." # d))) return true;
		};
		false;
	};

	// --- reads ---------------------------------------------------------------

	/// The canister holding `domain`, and as what.
	public func holder(r : Registry, domain : Text) : ?(Principal, DomainSource) {
		for ((id, entry) in Map.entries(r)) {
			switch (Map.get(entry.domains, Text.compare, domain)) {
				case (?source) return ?(id, source);
				case null ();
			};
		};
		null;
	};

	/// `canisterId`'s domains with their sources, sorted.
	public func domainsOf(r : Registry, canisterId : Principal) : [(Text, DomainSource)] {
		switch (Map.get(r, Principal.compare, canisterId)) {
			case (?entry) Map.toArray(entry.domains);
			case null [];
		};
	};

	public func domainNamesOf(r : Registry, canisterId : Principal) : [Text] {
		Array.map<(Text, DomainSource), Text>(domainsOf(r, canisterId), func((d, _)) = d);
	};

	public func contains(r : Registry, canisterId : Principal) : Bool = Map.containsKey(r, Principal.compare, canisterId);

	public func ids(r : Registry) : [Principal] = Iter.toArray(Map.keys(r));

	// --- writes --------------------------------------------------------------

	/// Add a normalized tenant domain; `#ok(false)` if the canister already holds it.
	public func addOwnerDomain(r : Registry, canisterId : Principal, domain : Text) : Outcome<Bool> {
		switch (holder(r, domain)) {
			case (?(id, _)) {
				if (id == canisterId) return #ok(false);
				return #err(domain # " already serves canister " # Principal.toText(id));
			};
			case null ();
		};
		let entry = switch (Map.get(r, Principal.compare, canisterId)) {
			case (?e) e;
			case null {
				if (Map.size(r) >= MAX_CANISTERS) return #err("the engine holds domains for " # Nat.toText(MAX_CANISTERS) # " canisters already");
				let e : Entry = { domains = Map.empty<Text, DomainSource>() };
				Map.add(r, Principal.compare, canisterId, e);
				e;
			};
		};
		if (Map.size(entry.domains) >= MAX_DOMAINS_PER_CANISTER) {
			return #err("a canister holds at most " # Nat.toText(MAX_DOMAINS_PER_CANISTER) # " domains");
		};
		Map.add(entry.domains, Text.compare, domain, #owner);
		#ok(true);
	};

	/// Hold `canisterId` with no domains: an app's domains go into the list of the canister it signs in through, which may serve
	/// none of its own. `#ok(false)` if it is held already.
	public func ensure(r : Registry, canisterId : Principal) : Outcome<Bool> {
		if (Map.containsKey(r, Principal.compare, canisterId)) return #ok(false);
		if (Map.size(r) >= MAX_CANISTERS) return #err("the engine holds domains for " # Nat.toText(MAX_CANISTERS) # " canisters already");
		Map.add(r, Principal.compare, canisterId, { domains = Map.empty<Text, DomainSource>() });
		#ok(true);
	};

	/// Why taking the tenant domains `remove` away, then adding `add`, then holding `ensure` would fail, or `null`: what
	/// `addOwnerDomain` and `ensure` would answer one by one, asked before anything changes so that a change of several domains
	/// happens whole or not at all. A domain may move: one in `remove` is free for another canister in `add`.
	public func changeRefusal(r : Registry, remove : [(Principal, Text)], add : [(Principal, Text)], held : [Principal]) : ?Text {
		func leaves(id : Principal, domain : Text) : Bool = Array.any<(Principal, Text)>(remove, func((i, d)) = i == id and d == domain);
		let adding = Map.empty<Text, Principal>();
		let added = Map.empty<Principal, Nat>();
		for ((id, domain) in add.vals()) {
			switch (Map.get(adding, Text.compare, domain)) {
				case (?other) if (other != id) return ?(domain # " is asked for " # Principal.toText(other) # " and " # Principal.toText(id));
				case null ();
			};
			let mine = switch (holder(r, domain)) {
				case (?(other, source)) {
					if (other != id and not (source == #owner and leaves(other, domain))) {
						return ?(domain # " already serves canister " # Principal.toText(other));
					};
					other == id and not leaves(id, domain);
				};
				case null false;
			};
			if (not mine and not Map.containsKey(adding, Text.compare, domain)) {
				Map.add(adding, Text.compare, domain, id);
				Map.add(added, Principal.compare, id, Option.get(Map.get(added, Principal.compare, id), 0) + 1);
			};
		};
		var fresh = 0;
		for ((id, n) in Map.entries(added)) {
			let now = domainsOf(r, id);
			let kept = Array.filter<(Text, DomainSource)>(now, func((d, source)) = not (source == #owner and leaves(id, d)));
			if (kept.size() + n > MAX_DOMAINS_PER_CANISTER) {
				return ?("canister " # Principal.toText(id) # " would hold more than " # Nat.toText(MAX_DOMAINS_PER_CANISTER) # " domains");
			};
			if (not contains(r, id)) fresh += 1;
		};
		for (id in held.vals()) {
			if (not contains(r, id) and not Map.containsKey(added, Principal.compare, id)) fresh += 1;
		};
		if (Map.size(r) + fresh > MAX_CANISTERS) {
			return ?("the engine would hold domains for more than " # Nat.toText(MAX_CANISTERS) # " canisters");
		};
		null;
	};

	/// Remove a tenant domain; a platform subdomain is refused.
	public func removeOwnerDomain(r : Registry, canisterId : Principal, domain : Text) : Outcome<Bool> {
		let ?entry = Map.get(r, Principal.compare, canisterId) else return #ok(false);
		switch (Map.get(entry.domains, Text.compare, domain)) {
			case null #ok(false);
			case (?#platform) #err(domain # " is a platform subdomain; remove its mapping instead");
			case (?#owner) {
				Map.remove(entry.domains, Text.compare, domain);
				#ok(true);
			};
		};
	};

	/// What a platform set did: the canisters whose domains changed, those that lost one first, and what it left out.
	public type PlatformOutcome = { changed : [Principal]; refused : [Text] };

	/// Replace every platform domain. A name leaves the canister the set no longer maps it to even when other entries are
	/// refused, so taking a name away never waits on an unrelated addition. Left out and reported: any move of a name a
	/// pinned canister holds (its files change only through proposals, so its registry must not drift from them), a name
	/// mapped to two canisters, and the additions of a canister that would go over the limits.
	public func setPlatformDomains(r : Registry, mappings : [(Principal, [Text])], isPinned : Principal -> Bool) : PlatformOutcome {
		let refused = List.empty<Text>();
		let wanted = Map.empty<Text, Principal>();
		// Names that stay exactly where they are.
		let held = Map.empty<Text, ()>();
		for ((id, domains) in mappings.values()) {
			for (d in domains.values()) {
				switch (Map.get(wanted, Text.compare, d)) {
					case (?other) {
						if (other != id and not Map.containsKey(held, Text.compare, d)) {
							List.add(refused, d # " is mapped to both " # Principal.toText(other) # " and " # Principal.toText(id));
							Map.add(held, Text.compare, d, ());
						};
					};
					case null Map.add(wanted, Text.compare, d, id);
				};
			};
		};
		for ((id, entry) in Map.entries(r)) {
			if (isPinned(id)) {
				for ((d, source) in Map.entries(entry.domains)) {
					let moves = switch (source, Map.get(wanted, Text.compare, d)) {
						case (_, ?target) target != id;
						case (#platform, null) true;
						case (#owner, null) false;
					};
					if (moves and not Map.containsKey(held, Text.compare, d)) {
						List.add(refused, d # " stays on " # Principal.toText(id) # ": a protected canister changes only through proposals");
						Map.add(held, Text.compare, d, ());
					};
				};
			};
		};
		for (d in Map.keys(held)) Map.remove(wanted, Text.compare, d);

		// Each canister's count afterwards: the names wanted on it, the ones held where they are, and the owner domains none displaces.
		let counts = Map.empty<Principal, Nat>();
		func count(id : Principal) {
			Map.add(counts, Principal.compare, id, Option.get(Map.get(counts, Principal.compare, id), 0) + 1);
		};
		for ((_, id) in Map.entries(wanted)) count(id);
		for ((id, entry) in Map.entries(r)) {
			for ((d, source) in Map.entries(entry.domains)) {
				if (Map.containsKey(held, Text.compare, d) or (source == #owner and not Map.containsKey(wanted, Text.compare, d))) count(id);
			};
		};
		let overLimit = Map.empty<Principal, ()>();
		var newEntries = 0;
		for ((id, n) in Map.entries(counts)) {
			if (n > MAX_DOMAINS_PER_CANISTER) {
				List.add(refused, "canister " # Principal.toText(id) # " would hold more than " # Nat.toText(MAX_DOMAINS_PER_CANISTER) # " domains");
				Map.add(overLimit, Principal.compare, id, ());
			} else if (not Map.containsKey(r, Principal.compare, id)) newEntries += 1;
		};
		let capped = Map.size(r) + newEntries > MAX_CANISTERS;
		if (capped) List.add(refused, "the engine would hold domains for more than " # Nat.toText(MAX_CANISTERS) # " canisters");
		func admitted(id : Principal) : Bool {
			not Map.containsKey(overLimit, Principal.compare, id) and (not capped or Map.containsKey(r, Principal.compare, id));
		};

		// A name wanted on the same canister stays (an owner one just changes source), a held one stays; the rest go.
		let lost = Map.empty<Principal, ()>();
		let gained = Map.empty<Principal, ()>();
		let drops = List.empty<(Principal, Text)>();
		for ((id, entry) in Map.entries(r)) {
			for ((d, source) in Map.entries(entry.domains)) {
				let keep = Map.containsKey(held, Text.compare, d) or (
					switch (source, Map.get(wanted, Text.compare, d)) {
						case (_, ?target) target == id;
						case (#platform, null) false;
						case (#owner, null) true;
					}
				);
				if (not keep) List.add(drops, (id, d));
			};
		};
		for ((id, d) in List.values(drops)) {
			switch (Map.get(r, Principal.compare, id)) {
				case (?entry) {
					Map.remove(entry.domains, Text.compare, d);
					Map.add(lost, Principal.compare, id, ());
				};
				case null ();
			};
		};

		for ((d, id) in Map.entries(wanted)) {
			if (admitted(id)) {
				let entry = switch (Map.get(r, Principal.compare, id)) {
					case (?e) e;
					case null {
						let e : Entry = { domains = Map.empty<Text, DomainSource>() };
						Map.add(r, Principal.compare, id, e);
						e;
					};
				};
				switch (Map.get(entry.domains, Text.compare, d)) {
					case (?#platform) ();
					case (?#owner) Map.add(entry.domains, Text.compare, d, #platform);
					case null {
						Map.add(entry.domains, Text.compare, d, #platform);
						if (not Map.containsKey(lost, Principal.compare, id)) Map.add(gained, Principal.compare, id, ());
					};
				};
			};
		};
		{
			changed = Array.concat(Iter.toArray(Map.keys(lost)), Iter.toArray(Map.keys(gained)));
			refused = List.toArray(refused);
		};
	};

	public func remove(r : Registry, canisterId : Principal) : Bool = Map.delete(r, Principal.compare, canisterId);
};
