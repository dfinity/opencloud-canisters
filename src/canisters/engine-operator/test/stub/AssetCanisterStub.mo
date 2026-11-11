/// Stands in for certified-assets 0.4.3 (`version`, `state_hash`, `upload_asset`) in `engine_operator_canister_domains_tests`; records uploads, and a test can set its version, a running deploy, by-proposal mode or a deploy.

import Array "mo:core/Array";
import Nat "mo:core/Nat";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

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

	var current : Version = { major = 0; minor = 4; patch = 3 };
	var writes : Nat = 0;
	var syncing = false;
	var governed = false;
	var received : [Upload] = [];
	var files : [(Text, Blob)] = [];

	func stateHash() : Blob = Text.encodeUtf8("state " # Nat.toText(writes));

	public query func version() : async Version { current };

	public func state_hash() : async Blob { stateHash() };

	public shared ({ caller }) func upload_asset(arg : UploadAssetArguments) : async Blob {
		if (governed) Runtime.trap("upload_asset is disabled in by-proposal mode: add the file to the project and deploy it through a proposal");
		if (syncing) Runtime.trap("a sync by 2vxsx-fae is in progress; retry once it finishes");
		received := Array.concat(received, [{ caller; key = arg.key; content_type = arg.content_type; headers = arg.headers; content = arg.content }]);
		files := Array.concat(Array.filter<(Text, Blob)>(files, func((k, _)) = k != arg.key), [(arg.key, arg.content)]);
		writes += 1;
		stateHash();
	};

	// --- test controls ---------------------------------------------------

	public func setVersion(v : Version) : async () { current := v };

	public func setSyncing(on : Bool) : async () { syncing := on };

	public func setGoverned(on : Bool) : async () { governed := on };

	/// A deploy without `_preserve`: every file goes, and the state moves.
	public func deploy() : async () {
		files := [];
		writes += 1;
	};

	public query func uploads() : async [Upload] { received };

	public query func file(key : Text) : async ?Blob {
		switch (Array.find<(Text, Blob)>(files, func((k, _)) = k == key)) {
			case (?(_, content)) ?content;
			case null null;
		};
	};
};
