/// Migration 16 — what the operator keeps of the files it merges into, and
/// the canister each app signs in through.
///
/// Five new stable fields, empty on introduction:
///   * `domainFileRecords` — canister id → per file the operator reads or
///     writes, the app's own entries, the sha256 of the version they came
///     from and of the operator's last write, and the entries it added. With
///     no record yet, a file that matches what the operator wrote before it
///     kept the app's entries is all the operator's.
///   * `loginClaims` — app canister id → the canister it signs in through
///     (named by its `/.well-known/ii-derivation-origin`, or the one list
///     that names it), whether that one's own `ii-alternative-origins` takes
///     it, and which of the two found it.
///   * `signInCanisters` — canisters an owner marked as the one the apps
///     their own list names sign in through, read even with no domain.
///   * `loginReleases` — app canister id → the canisters it no longer signs
///     in through whose lists the operator has not rewritten since, so the
///     app's files count as current only once they have.
///   * `goneButPinned` — deleted canisters whose domains another list still
///     names, with those domains, kept in the registry so a release waits.
///
/// Output-only, so existing state carries through unchanged. The types are
/// spelled out, as a migration must not follow later edits of `Types.mo`.

import Map "mo:core/Map";
import Set "mo:core/Set";

module {
	public func migration(_ : {}) : {
		domainFileRecords : Map.Map<Principal, [{ key : Text; shipped : [Text]; shippedSha : ?Blob; writtenSha : ?Blob; added : [Text] }]>;
		loginClaims : Map.Map<Principal, { canister : Principal; state : { #pending; #confirmed; #notListed; #governed; #refused : Text; #unreadable : Text }; via : { #file; #list } }>;
		signInCanisters : Set.Set<Principal>;
		loginReleases : Map.Map<Principal, [Principal]>;
		goneButPinned : Map.Map<Principal, [Text]>;
	} {
		{
			domainFileRecords = Map.empty<Principal, [{ key : Text; shipped : [Text]; shippedSha : ?Blob; writtenSha : ?Blob; added : [Text] }]>();
			loginClaims = Map.empty<Principal, { canister : Principal; state : { #pending; #confirmed; #notListed; #governed; #refused : Text; #unreadable : Text }; via : { #file; #list } }>();
			signInCanisters = Set.empty<Principal>();
			loginReleases = Map.empty<Principal, [Principal]>();
			goneButPinned = Map.empty<Principal, [Text]>();
		};
	};
};
