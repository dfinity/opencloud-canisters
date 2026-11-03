/// The cycles ledger (ICRC-1), as far as the processor uses it: its balance
/// and one transfer method. Only the fields read are declared.

import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Principal "mo:core/Principal";

import Types "./Types";

module {

	public type TransferArgs = {
		from_subaccount : ?Blob;
		to : Types.LedgerAccount;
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

	public type Ledger = actor {
		icrc1_balance_of : shared query Types.LedgerAccount -> async Nat;
		icrc1_fee : shared query () -> async Nat;
		icrc1_transfer : TransferArgs -> async TransferResult;
	};

	public func at(id : Principal) : Ledger = actor (Principal.toText(id));

	/// Whether two accounts name one: 32 zero bytes are the default subaccount.
	public func sameAccount(a : Types.LedgerAccount, b : Types.LedgerAccount) : Bool {
		func normal(sub : ?Blob) : ?Blob {
			let ?bytes = sub else return null;
			for (byte in bytes.vals()) if (byte != 0) return ?bytes;
			null;
		};
		Principal.equal(a.owner, b.owner) and normal(a.subaccount) == normal(b.subaccount);
	};

	public func errorText(e : TransferError) : Text {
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
};
