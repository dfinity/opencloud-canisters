/// Pins the auth predicates: the role a caller holds on an engine (a
/// platform admin synthesized as its owner), who manages its payments —
/// the engine's own owner and admins, never the anonymous principal and
/// never a platform admin by synthesis — and who its record names as its
/// owner, who may delete and rename it. Driven by
/// `engine_canister_auth_rules_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Map "mo:core/Map";
import Principal "mo:core/Principal";

import Acl "../src/Acl";
import Auth "../src/Auth";
import Types "../src/Types";

let self = Principal.fromText("aaaaa-aa");
let platformAdmin = Principal.fromBlob("\01\01");
let owner = Principal.fromBlob("\01\02");
let admin = Principal.fromBlob("\01\03");
let stranger = Principal.fromBlob("\01\04");
let anonymous = Principal.anonymous();

let admins = Map.empty<Principal, ()>();
Map.add(admins, Principal.compare, platformAdmin, ());
let acls = Map.empty<Types.EngineId, Map.Map<Principal, Types.Role>>();
let acl = Acl.Service(acls);
acl.seedOwnerAndAdmins("engine-1", owner, [admin, owner]);
let auth = Auth.Service(admins, acls, func() = self);

// The role on an engine: owner, admin, none; a platform admin and the
// canister itself read as the owner of every engine.
assert auth.roleFor(owner, "engine-1") == ?#Owner;
assert auth.roleFor(admin, "engine-1") == ?#Admin;
assert auth.roleFor(stranger, "engine-1") == null;
assert auth.roleFor(platformAdmin, "engine-1") == ?#Owner;
assert auth.roleFor(platformAdmin, "engine-none") == ?#Owner;
assert auth.roleFor(self, "engine-1") == ?#Owner;
assert auth.roleFor(owner, "engine-none") == null;

// Who manages the engine's payments: its own owner and admins. Nobody
// else, however much else they may do here.
assert auth.managesPayments(owner, "engine-1");
assert auth.managesPayments(admin, "engine-1");
assert not auth.managesPayments(stranger, "engine-1");
assert not auth.managesPayments(anonymous, "engine-1");
assert not auth.managesPayments(platformAdmin, "engine-1");
assert not auth.managesPayments(self, "engine-1");
assert not auth.managesPayments(owner, "engine-none");
// A platform admin who is also on the engine's ACL manages it as that role.
acl.seedOwnerAndAdmins("engine-2", platformAdmin, []);
assert auth.managesPayments(platformAdmin, "engine-2");
// An ACL with the owner alone: the admins list may name the owner, who stays
// the owner.
assert auth.roleFor(owner, "engine-1") == ?#Owner;

// The record's owner: the one principal it names, never a subnet admin on
// the ACL, a platform admin or the anonymous principal.
func record(o : Principal) : Types.Engine = {
	id = "engine-1";
	owner = o;
	subnet_id = null;
	node_ids = [];
	created_at = 0;
	deleted_at = null;
	subscription_id = null;
	engine_operator_id = null;
	all_in_one = null;
};
assert Auth.isRecordOwner(owner, record(owner));
assert not Auth.isRecordOwner(admin, record(owner));
assert not Auth.isRecordOwner(platformAdmin, record(owner));
assert not Auth.isRecordOwner(stranger, record(owner));
assert not Auth.isRecordOwner(anonymous, record(anonymous));

Debug.print("ENGINE CANISTER AUTH OK");
