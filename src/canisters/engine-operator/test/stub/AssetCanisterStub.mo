/// Stands in for certified-assets 0.4.3 (`version`, `state_hash`, `get_asset_details`, `upload_asset`) in
/// `engine_operator_canister_domains_tests`; records uploads, and a test can set its version, a running deploy, by-proposal mode,
/// a refused upload or a deploy, with or without files of the app's own.

import Array "mo:core/Array";
import Nat "mo:core/Nat";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import Sha256 "mo:sha2/Sha256";

persistent actor {

	public type Version = { major : Nat32; minor : Nat32; patch : Nat32 };

	public type UploadAssetArguments = {
		key : Text;
		content_type : Text;
		headers : [(Text, Text)];
		content : Blob;
	};

	public type Upload = {
		caller : Principal;
		key : Text;
		content_type : Text;
		headers : [(Text, Text)];
		content : Blob;
	};

	public type Encoding = { #Identity; #Gzip; #Brotli };

	public type AssetDetails = {
		key : Text;
		content_type : Text;
		encodings : [{ encoding : Encoding; sha256 : Blob }];
		headers : [(Text, Text)];
	};

	/// A file as a deploy ships it.
	public type Asset = UploadAssetArguments;

	var current : Version = { major = 0; minor = 4; patch = 3 };
	var writes : Nat = 0;
	var syncing = false;
	var governed = false;
	var refused : ?Text = null;
	var pageSize : Nat = 1_000;
	var received : [Upload] = [];
	var assets : [Asset] = [];

	func stateHash() : Blob {
		// As certified-assets: all zeros while a sync is open.
		if (syncing) Array.toBlob(Array.repeat<Nat8>(0, 32)) else Text.encodeUtf8("state " # Nat.toText(writes));
	};

	func sha256(content : Blob) : Blob {
		let digest = Sha256.new(#sha256);
		digest.writeBlob(content);
		digest.sum();
	};

	public query func version() : async Version { current };

	public func state_hash() : async Blob { stateHash() };

	public query func get_asset_details(start_after : ?Text) : async [AssetDetails] {
		let after = Array.filter<Asset>(
			assets,
			func(a) = switch (start_after) {
				case (?k) Text.compare(a.key, k) == #greater;
				case null true;
			}
		);
		let sorted = Array.sort<Asset>(after, func(a, b) = Text.compare(a.key, b.key));
		Array.map<Asset, AssetDetails>(
			Array.sliceToArray<Asset>(sorted, 0, Nat.min(pageSize, sorted.size())),
			func(a) = {
				key = a.key;
				content_type = a.content_type;
				encodings = [{ encoding = #Identity; sha256 = sha256(a.content) }];
				headers = a.headers;
			}
		);
	};

	public shared ({ caller }) func upload_asset(arg : UploadAssetArguments) : async Blob {
		if (governed) Runtime.trap("upload_asset is disabled in by-proposal mode: add the file to the project and deploy it through a proposal");
		if (syncing) Runtime.trap("a sync by 2vxsx-fae is in progress; retry once it finishes");
		if (refused == ?arg.key) Runtime.trap("refused for the test");
		received := Array.concat(received, [{ caller; key = arg.key; content_type = arg.content_type; headers = arg.headers; content = arg.content }]);
		assets := Array.concat(Array.filter<Asset>(assets, func(a) = a.key != arg.key), [arg]);
		writes += 1;
		stateHash();
	};

	// --- test controls ---------------------------------------------------

	public func setVersion(v : Version) : async () { current := v };

	public func setSyncing(on : Bool) : async () { syncing := on };

	public func setGoverned(on : Bool) : async () { governed := on };

	/// Answer `get_asset_details` a page of at most `size` assets.
	public func setPageSize(size : Nat) : async () { pageSize := size };

	/// Uploads of `key` trap from now on; `null` takes them again.
	public func setRefused(key : ?Text) : async () { refused := key };

	/// A deploy without `_preserve`: every file goes, and the state moves.
	public func deploy() : async () {
		assets := [];
		writes += 1;
	};

	/// A deploy that ships `files` of the app's own, and nothing else.
	public func deployShipping(files : [Asset]) : async () {
		assets := files;
		writes += 1;
	};

	public query func uploads() : async [Upload] { received };

	public query func file(key : Text) : async ?Blob {
		switch (Array.find<Asset>(assets, func(a) = a.key == key)) {
			case (?a) ?a.content;
			case null null;
		};
	};
};
