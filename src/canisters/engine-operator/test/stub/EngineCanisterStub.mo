/// A stand-in for the engine canister in the operator's member-report
/// PocketIC suite: `getEngineBySubnet`, answering the engine a test sets (or
/// `#NotFound`) and remembering the subnet it was asked about, and
/// `reportMembers`, which records every report with its caller and accepts
/// it, or refuses it as a test sets. Compiled at test time by
/// `common::motoko::compile_actor`; not part of any build.

import Array "mo:core/Array";

persistent actor {

	public type EngineError = {
		#NotFound;
		#Unauthorized;
		#BadRequest : Text;
		#Internal : Text;
	};

	public type Engine = {
		id : Text;
		engine_operator_id : ?Principal;
	};

	public type ReportMembersArgs = {
		engine_id : Text;
		members : [Principal];
	};

	public type Report = {
		caller : Principal;
		engine_id : Text;
		members : [Principal];
		accepted : Bool;
	};

	var engine : ?Engine = null;
	var askedSubnets : [Principal] = [];
	var refusing = false;
	var received : [Report] = [];

	public func setEngine(e : ?Engine) : async () {
		engine := e;
	};

	public func refuseReports(on : Bool) : async () {
		refusing := on;
	};

	public func getEngineBySubnet(subnetId : Principal) : async {
		#ok : Engine;
		#err : EngineError;
	} {
		askedSubnets := Array.concat(askedSubnets, [subnetId]);
		switch (engine) {
			case (?e) #ok(e);
			case null #err(#NotFound);
		};
	};

	public shared ({ caller }) func reportMembers(args : ReportMembersArgs) : async {
		#ok;
		#err : EngineError;
	} {
		received := Array.concat(received, [{ caller; engine_id = args.engine_id; members = args.members; accepted = not refusing }]);
		if (refusing) #err(#Unauthorized) else #ok;
	};

	/// Every report asked, in order, refused or not.
	public query func reports() : async [Report] {
		received;
	};

	public query func subnetsAsked() : async [Principal] {
		askedSubnets;
	};
};
