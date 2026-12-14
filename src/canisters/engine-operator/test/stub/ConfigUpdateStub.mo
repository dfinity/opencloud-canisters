/// Stands in for a bundle canister that takes `on_config_update` (certified-assets with the method, a launcher backend) in
/// `engine_operator_bundles_tests`: records every config it is sent and who sent it, and a test can make it refuse.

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

	var received : [Received] = [];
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

	// --- test controls ---------------------------------------------------

	/// Every call from now on is refused with `message`; `null` takes them again.
	public func setRefusal(message : ?Text) : async () { refusal := message };

	/// Newest first.
	public query func configs() : async [Received] { received };

	/// How many calls it refused.
	public query func refusals() : async Nat { refused };
};
