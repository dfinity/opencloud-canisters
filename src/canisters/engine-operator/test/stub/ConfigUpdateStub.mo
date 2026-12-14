/// Stands in for a bundle canister that takes `on_config_update` (certified-assets with the method, a launcher backend) in
/// `engine_operator_bundles_tests`: records every config it is sent and who sent it, and a test can make it refuse. It also
/// reports the hash of an `ii-derivation-origin` file a test gives it, as certified-assets reports the one a bundle wrote.

import Array "mo:core/Array";

persistent actor {

	public type CanisterConfig = {
		canister_id : Principal;
		domains : [Text];
		derivation_origin : ?Text;
		display_name : ?Text;
		icon : ?Text;
	};

	public type ConfigUpdate = [(Text, CanisterConfig)];

	public type ConfigUpdateResult = { #Ok; #Err : { code : Text; message : Text } };

	public type Received = { caller : Principal; config : ConfigUpdate };

	public type AssetEncodingDetails = { encoding : { #Identity; #Gzip; #Brotli }; sha256 : Blob };

	public type AssetDetails = {
		key : Text;
		content_type : Text;
		encodings : [AssetEncodingDetails];
		headers : [(Text, Text)];
	};

	var received : [Received] = [];
	var derivationSha : ?Blob = null;
	var refusal : ?Text = null;
	var refused : Nat = 0;

	/// Answers as certified-assets does: `#Err` with a code and the reason, having kept nothing. The code is the one for a
	/// sync or another upload under way, the refusal the tests stage.
	public shared ({ caller }) func on_config_update(config : ConfigUpdate) : async ConfigUpdateResult {
		switch (refusal) {
			case (?m) {
				refused += 1;
				return #Err({ code = "CAC-007"; message = m });
			};
			case null ();
		};
		received := Array.concat([{ caller; config }], received);
		#Ok;
	};

	/// The one file it has, when a test gave it one. Every page holds it, as it sorts after any cursor the operator asks from.
	public query func get_asset_details(_start_after : ?Text) : async [AssetDetails] {
		switch (derivationSha) {
			case (?sha256) [{
				key = "/.well-known/ii-derivation-origin";
				content_type = "text/plain";
				encodings = [{ encoding = #Identity; sha256 }];
				headers = [];
			}];
			case null [];
		};
	};

	// --- test controls ---------------------------------------------------

	/// The sha256 of the `ii-derivation-origin` file it serves from now on; `null` serves none.
	public func setDerivationSha(sha256 : ?Blob) : async () { derivationSha := sha256 };

	/// Every call from now on is refused with `message`; `null` takes them again.
	public func setRefusal(message : ?Text) : async () { refusal := message };

	/// Newest first.
	public query func configs() : async [Received] { received };

	/// How many calls it refused.
	public query func refusals() : async Nat { refused };
};
