/// Typed actor reference for the NNS engine-controller shell.
/// The shell's Candid interface is not in this repo; the types
/// mirror `src/backend/src/canister_clients/engine_controller.rs`.
///
/// `UpdateSubnetPayload` only carries the fields we actually set
/// (`subnet_admins`, `is_halted` and the state limits).
/// The canister-side record has many more `opt` fields; candid
/// decodes the omitted ones as `null` (field-name-by-hash matching),
/// same trick as the Rust client's `UpdateSubnetHaltArgs` /
/// `UpdateSubnetAdminsArgs`.

import Error "mo:core/Error";
import Principal "mo:core/Principal";

import Types "./Types";

module {

	public type NewSubnet = { new_subnet_id : ?Principal };

	public type CreateEngineArgs = {
		node_ids : [Principal];
		subnet_admins : [Principal];
		replica_version_id : Text;
		resource_limits : ?Types.ResourceLimits;
	};

	public type CreateEngineResult = { #Ok : NewSubnet; #Err : Text };

	public type DeleteEngineArgs = { subnet_id : Principal };

	public type UpdateSubnetPayload = {
		subnet_id : Principal;
		subnet_admins : ?[Principal];
		is_halted : ?Bool;
		resource_limits : ?Types.ResourceLimits;
		set_gossip_config_to_default : Bool;
	};

	/// Mirrors the shell's `ChangeSubnetMembershipPayload`
	/// (`registry_canister::mutations::do_change_subnet_membership`).
	/// The shell forwards it unchanged to the registry, which enforces
	/// that the target subnet is a `CloudEngine` when the caller is the
	/// engine controller.
	public type ChangeSubnetMembershipPayload = {
		subnet_id : Principal;
		node_ids_add : [Principal];
		node_ids_remove : [Principal];
	};

	/// Mirrors the shell's `DeployGuestosToAllSubnetNodesPayload`
	/// (`registry_canister::mutations::do_deploy_guestos_to_all_subnet_nodes`).
	/// The shell forwards it unchanged to the registry, which requires
	/// `replica_version_id` to be an elected version and — for the
	/// engine controller as caller — the target subnet to be a
	/// `CloudEngine`.
	public type DeployGuestosToAllSubnetNodesPayload = {
		subnet_id : Principal;
		replica_version_id : Text;
	};

	public type UnitResult = { #Ok; #Err : Text };

	/// Mirrors the shell's `CreateCanisterArgs`: an empty canister on the
	/// cloud engine `subnet_id`, controlled by `controllers` only.
	public type CreateCanisterArgs = {
		subnet_id : Principal;
		controllers : [Principal];
	};

	public type CreateCanisterResult = {
		#Ok : { canister_id : Principal };
		#Err : Text;
	};

	public type Controller = actor {
		create_engine : CreateEngineArgs -> async CreateEngineResult;
		delete_engine : DeleteEngineArgs -> async UnitResult;
		update_subnet : UpdateSubnetPayload -> async UnitResult;
		change_subnet_membership : ChangeSubnetMembershipPayload -> async UnitResult;
		deploy_guestos_to_all_subnet_nodes : DeployGuestosToAllSubnetNodesPayload -> async UnitResult;
		create_canister : CreateCanisterArgs -> async CreateCanisterResult;
	};

	public func at(id : Principal) : Controller = actor (Principal.toText(id));

	/// The shell methods the calls below make, each counted with its outcome in
	/// the canister's `controller_calls_total`.
	public type Method = {
		#create_engine;
		#delete_engine;
		#update_subnet;
		#change_subnet_membership;
		#create_canister;
	};

	public let METHODS : [Method] = [#create_engine, #delete_engine, #update_subnet, #change_subnet_membership, #create_canister];

	public func methodName(method : Method) : Text {
		switch (method) {
			case (#create_engine) "create_engine";
			case (#delete_engine) "delete_engine";
			case (#update_subnet) "update_subnet";
			case (#change_subnet_membership) "change_subnet_membership";
			case (#create_canister) "create_canister";
		};
	};

	/// The configured shell, and what every call to it is reported to: the
	/// method, and whether the shell answered `Ok`. A call it refused or that
	/// was rejected is reported as not; one never made, for want of a shell,
	/// is not reported at all.
	public type Shell = {
		controller : Controller;
		observe : (Method, Bool) -> ();
	};

	/// The configured shell, or `#ControllerError` when the actor has none.
	public func require(id : ?Principal, observe : (Method, Bool) -> ()) : Types.Result<Shell> {
		switch (id) {
			case (?p) #ok({ controller = at(p); observe });
			case null #err(#ControllerError("engine controller not configured"));
		};
	};

	// The calls below are `async*`: they run inline in the caller's message,
	// so the only commit point each adds is the shell call itself. A rejected
	// call is reported as `#ControllerError` rather than trapping the caller.

	/// Build a subnet. `#ok` carries the new subnet id; a shell answer without
	/// one is an error, since nothing could be stamped from it.
	public func createEngine(controller : Types.Result<Shell>, args : CreateEngineArgs) : async* Types.Result<Principal> {
		let shell = switch (controller) {
			case (#err e) return #err(e);
			case (#ok c) c;
		};
		let result = try { await shell.controller.create_engine(args) } catch (e) {
			return observed(shell, #create_engine, #err(#ControllerError(Error.message(e))));
		};
		observed(
			shell,
			#create_engine,
			switch (result) {
				case (#Err msg) #err(#ControllerError(msg));
				case (#Ok { new_subnet_id = null }) #err(#ControllerError("controller returned Ok without new_subnet_id"));
				case (#Ok { new_subnet_id = ?sid }) #ok(sid);
			}
		);
	};

	/// Delete an engine's subnet. `#ok` without a call when there is nothing
	/// to delete: no engine, no subnet yet, or already soft-deleted.
	public func deleteEngine(controller : Types.Result<Shell>, engine : ?Types.Engine) : async* Types.Result<()> {
		switch (engine) {
			case (?{ deleted_at = null; subnet_id = ?sid }) await* deleteSubnet(controller, sid);
			case _ #ok(());
		};
	};

	/// One `delete_engine` for a subnet by id — for a subnet no engine
	/// record owns any more.
	public func deleteSubnet(controller : Types.Result<Shell>, subnetId : Principal) : async* Types.Result<()> {
		let shell = switch (controller) {
			case (#err e) return #err(e);
			case (#ok c) c;
		};
		let result = try { await shell.controller.delete_engine({ subnet_id = subnetId }) } catch (e) {
			return observed(shell, #delete_engine, #err(#ControllerError(Error.message(e))));
		};
		observed(shell, #delete_engine, unit(result));
	};

	/// One `update_subnet` against the shell, setting `subnet_admins` or
	/// `is_halted`. `is_halted` is set-to-value at the shell, so a halt or
	/// unhalt is idempotent.
	public func updateSubnet(
		controller : Types.Result<Shell>,
		subnetId : Principal,
		subnetAdmins : ?[Principal],
		isHalted : ?Bool
	) : async* Types.Result<()> {
		await* sendUpdateSubnet(
			controller,
			{
				subnet_id = subnetId;
				subnet_admins = subnetAdmins;
				is_halted = isHalted;
				resource_limits = null;
				set_gossip_config_to_default = false;
			}
		);
	};

	/// One `update_subnet` setting the subnet's state limits. A `null` limit
	/// keeps its current value; the registry keeps it for the shell as caller.
	public func updateResourceLimits(
		controller : Types.Result<Shell>,
		subnetId : Principal,
		limits : Types.ResourceLimits
	) : async* Types.Result<()> {
		await* sendUpdateSubnet(
			controller,
			{
				subnet_id = subnetId;
				subnet_admins = null;
				is_halted = null;
				resource_limits = ?limits;
				set_gossip_config_to_default = false;
			}
		);
	};

	func sendUpdateSubnet(controller : Types.Result<Shell>, payload : UpdateSubnetPayload) : async* Types.Result<()> {
		let shell = switch (controller) {
			case (#err e) return #err(e);
			case (#ok c) c;
		};
		let result = try { await shell.controller.update_subnet(payload) } catch (e) {
			return observed(shell, #update_subnet, #err(#ControllerError(Error.message(e))));
		};
		observed(shell, #update_subnet, unit(result));
	};

	public func changeMembership(
		controller : Types.Result<Shell>,
		payload : ChangeSubnetMembershipPayload
	) : async* Types.Result<()> {
		let shell = switch (controller) {
			case (#err e) return #err(e);
			case (#ok c) c;
		};
		let result = try { await shell.controller.change_subnet_membership(payload) } catch (e) {
			return observed(shell, #change_subnet_membership, #err(#ControllerError(Error.message(e))));
		};
		observed(shell, #change_subnet_membership, unit(result));
	};

	/// `result`, once `shell` is told how its `method` call came back.
	func observed<T>(shell : Shell, method : Method, result : Types.Result<T>) : Types.Result<T> {
		shell.observe(
			method,
			switch (result) {
				case (#ok _) true;
				case (#err _) false;
			}
		);
		result;
	};

	/// Create an empty canister on the engine subnet `subnetId`, controlled by
	/// `controllers` only. Only an NNS canister may create a canister on
	/// another subnet, so the shell creates it. Its call into the engine is
	/// bounded-wait: one that timed out may still have made the canister.
	public func createCanister(
		controller : Types.Result<Shell>,
		subnetId : Principal,
		controllers : [Principal]
	) : async* Types.Result<Principal> {
		let shell = switch (controller) {
			case (#err e) return #err(e);
			case (#ok c) c;
		};
		let result = try {
			await shell.controller.create_canister({ subnet_id = subnetId; controllers });
		} catch (e) {
			return observed(shell, #create_canister, #err(#ControllerError(Error.message(e))));
		};
		observed(
			shell,
			#create_canister,
			switch (result) {
				case (#Err msg) #err(#ControllerError(msg));
				case (#Ok { canister_id }) #ok(canister_id);
			}
		);
	};

	func unit(result : UnitResult) : Types.Result<()> {
		switch (result) {
			case (#Err msg) #err(#ControllerError(msg));
			case (#Ok) #ok(());
		};
	};
};
