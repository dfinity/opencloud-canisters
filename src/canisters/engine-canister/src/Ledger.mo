import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";

import Types "./Types";

module {

	public let DEFAULT_FEE : Nat = 100_000_000;

	public type Account = {
		owner : Principal;
		subaccount : ?Blob;
	};

	public type TransferArgs = {
		from_subaccount : ?Blob;
		to : Account;
		amount : Nat;
		fee : ?Nat;
		memo : ?Blob;
		created_at_time : ?Nat64;
	};

	public type TransferError = {
		#BadFee : { expected_fee : Nat };
		#BadBurn : { min_burn_amount : Nat };
		#InsufficientFunds : { balance : Nat };
		#TooOld;
		#CreatedInFuture : { ledger_time : Nat64 };
		#Duplicate : { duplicate_of : Nat };
		#TemporarilyUnavailable;
		#GenericError : { error_code : Nat; message : Text };
	};

	public type TransferResult = { #Ok : Nat; #Err : TransferError };

	/// ICRC-2's `icrc2_transfer_from`: `amount` from `from` to `to`, spent
	/// out of the allowance `from` gave this canister's `spender_subaccount`.
	public type TransferFromArgs = {
		spender_subaccount : ?Blob;
		from : Account;
		to : Account;
		amount : Nat;
		fee : ?Nat;
		memo : ?Blob;
		created_at_time : ?Nat64;
	};

	public type TransferFromResult = { #Ok : Nat; #Err : Types.TransferFromError };

	/// ICRC-2's `icrc2_allowance`: what `spender` may still take out of
	/// `account`, and until when.
	public type AllowanceArgs = { account : Account; spender : Account };

	public type Allowance = { allowance : Nat; expires_at : ?Nat64 };

	public type WithdrawArgs = {
		amount : Nat;
		from_subaccount : ?Blob;
		to : Principal;
		created_at_time : ?Nat64;
	};

	public type WithdrawError = {
		#BadFee : { expected_fee : Nat };
		#InsufficientFunds : { balance : Nat };
		#TooOld;
		#CreatedInFuture : { ledger_time : Nat64 };
		#TemporarilyUnavailable;
		#Duplicate : { duplicate_of : Nat };
		#InvalidReceiver : { receiver : Principal };
		#FailedToWithdraw : {
			fee_block : ?Nat;
			rejection_code : {
				#NoError;
				#SysFatal;
				#SysTransient;
				#DestinationInvalid;
				#CanisterReject;
				#CanisterError;
				#Unknown;
			};
			rejection_reason : Text;
		};
		#GenericError : { error_code : Nat; message : Text };
	};

	public type WithdrawResult = { #Ok : Nat; #Err : WithdrawError };

	public type CanisterSettings = {
		controllers : ?[Principal];
		compute_allocation : ?Nat;
		memory_allocation : ?Nat;
		freezing_threshold : ?Nat;
		reserved_cycles_limit : ?Nat;
	};

	public type SubnetSelection = {
		#Subnet : { subnet : Principal };
		#Filter : { subnet_type : ?Text };
	};

	public type CreateCanisterArgs = {
		from_subaccount : ?Blob;
		created_at_time : ?Nat64;
		amount : Nat;
		creation_args : ?{
			settings : ?CanisterSettings;
			subnet_selection : ?SubnetSelection;
		};
	};

	public type CreateCanisterError = {
		#InsufficientFunds : { balance : Nat };
		#TooOld;
		#CreatedInFuture : { ledger_time : Nat64 };
		#TemporarilyUnavailable;
		#Duplicate : { duplicate_of : Nat; canister_id : ?Principal };
		#FailedToCreate : { fee_block : ?Nat; refund_block : ?Nat; error : Text };
		#GenericError : { message : Text; error_code : Nat };
	};

	public type CreateCanisterResult = {
		#Ok : { block_id : Nat; canister_id : Principal };
		#Err : CreateCanisterError;
	};

	/// What `deposit` takes: the cycles attached to the call go to `to`, less
	/// the ledger's fee.
	public type DepositArgs = { to : Account; memo : ?Blob };

	/// What `deposit` answers: the block that credited `to`, and its balance
	/// after.
	public type DepositResult = { block_index : Nat; balance : Nat };

	public type Ledger = actor {
		icrc1_balance_of : Account -> async Nat;
		icrc1_transfer : TransferArgs -> async TransferResult;
		icrc2_transfer_from : TransferFromArgs -> async TransferFromResult;
		icrc2_allowance : AllowanceArgs -> async Allowance;
		withdraw : WithdrawArgs -> async WithdrawResult;
		create_canister : CreateCanisterArgs -> async CreateCanisterResult;
	};

	public func at(id : Principal) : Ledger = actor (Principal.toText(id));

	public func isTooOld(e : TransferError) : Bool = switch (e) {
		case (#TooOld) true;
		case _ false;
	};

	public func withdrawTooOld(e : WithdrawError) : Bool = switch (e) {
		case (#TooOld) true;
		case _ false;
	};

	/// Whether a `withdraw`'s refusal shows that the same withdrawal, sent
	/// before with the same deduplication time, never landed: refused after
	/// the ledger found no duplicate of it (`InsufficientFunds`), or for what
	/// holds of every send of it (`InvalidReceiver`, `BadFee`). A temporary
	/// refusal shows nothing of an earlier send.
	public func withdrawNeverLanded(e : WithdrawError) : Bool = switch (e) {
		case (#InsufficientFunds _ or #InvalidReceiver _ or #BadFee _) true;
		case _ false;
	};

	public func duplicateOf(e : TransferError) : ?Nat = switch (e) {
		case (#Duplicate { duplicate_of }) ?duplicate_of;
		case _ null;
	};

	public func withdrawDuplicateOf(e : WithdrawError) : ?Nat = switch (e) {
		case (#Duplicate { duplicate_of }) ?duplicate_of;
		case _ null;
	};

	public func transferErrorText(e : TransferError) : Text {
		switch (e) {
			case (#BadFee { expected_fee }) "BadFee: expected " # Nat.toText(expected_fee);
			case (#BadBurn { min_burn_amount }) "BadBurn: min " # Nat.toText(min_burn_amount);
			case (#InsufficientFunds { balance }) "InsufficientFunds: balance " # Nat.toText(balance);
			case (#TooOld) "TooOld";
			case (#CreatedInFuture { ledger_time }) "CreatedInFuture: ledger_time " # Nat64.toText(ledger_time);
			case (#Duplicate { duplicate_of }) "Duplicate of " # Nat.toText(duplicate_of);
			case (#TemporarilyUnavailable) "TemporarilyUnavailable";
			case (#GenericError { error_code; message }) "GenericError " # Nat.toText(error_code) # ": " # message;
		};
	};

	public func withdrawErrorText(e : WithdrawError) : Text {
		switch (e) {
			case (#BadFee { expected_fee }) "BadFee: expected " # Nat.toText(expected_fee);
			case (#InsufficientFunds { balance }) "InsufficientFunds: balance " # Nat.toText(balance);
			case (#TooOld) "TooOld";
			case (#CreatedInFuture { ledger_time }) "CreatedInFuture: ledger_time " # Nat64.toText(ledger_time);
			case (#TemporarilyUnavailable) "TemporarilyUnavailable";
			case (#Duplicate { duplicate_of }) "Duplicate of " # Nat.toText(duplicate_of);
			case (#InvalidReceiver { receiver }) "InvalidReceiver: " # Principal.toText(receiver);
			case (#FailedToWithdraw { rejection_reason }) "FailedToWithdraw: " # rejection_reason;
			case (#GenericError { error_code; message }) "GenericError " # Nat.toText(error_code) # ": " # message;
		};
	};

	public func createCanisterErrorText(e : CreateCanisterError) : Text {
		switch (e) {
			case (#InsufficientFunds { balance }) "InsufficientFunds: balance " # Nat.toText(balance);
			case (#TooOld) "TooOld";
			case (#CreatedInFuture { ledger_time }) "CreatedInFuture: ledger_time " # Nat64.toText(ledger_time);
			case (#TemporarilyUnavailable) "TemporarilyUnavailable";
			case (#Duplicate { duplicate_of }) "Duplicate of " # Nat.toText(duplicate_of);
			case (#FailedToCreate { error }) "FailedToCreate: " # error;
			case (#GenericError { error_code; message }) "GenericError " # Nat.toText(error_code) # ": " # message;
		};
	};
};
