/// Migration 10 — the billing accounts' histories, read off the cycles
/// ledger's index.
///
/// Three new stable fields, empty on introduction:
///   * `cyclesLedgerIndex` — the index the history pass reads, `null` until a
///     platform admin sets it (`setCyclesLedgerIndex`); nothing is read
///     until then;
///   * `historyCursors` — per subscription, the newest block of its billing
///     account the pass read;
///   * `historySweeps` — per subscription, the sweep of its blocks under way:
///     the block it set out from and the one it reads on below;
///   * `unexplainedBlocks` — the blocks that took cycles out of an account and
///     that no payment record names, by block.
///
/// And the payments' two indexes, built here once from the payments there
/// are, then kept by the payment service as payments change:
///   * `paymentRecordBlocks` — block → the record naming it;
///   * `waitingPaymentTimes` — deduplication time → the payments waiting
///     with it, a set of ids per time.
///
/// The payment maps are read at the `ProxyPayments` step's frozen `V2Payment*`
/// shapes and carried through unchanged. The kept block's and the sweep's
/// shapes are frozen here (`V1UnexplainedBlock`, `V1HistorySweep`), for a
/// later step changing them to read.

import Int64 "mo:core/Int64";
import Map "mo:core/Map";
import Nat "mo:core/Nat";

import ProxyPaymentsMigration "20261006_000000_ProxyPayments";

module {
	type V2PaymentIntent = ProxyPaymentsMigration.V2PaymentIntent;
	type V2PaymentRecord = ProxyPaymentsMigration.V2PaymentRecord;

	public type V1LedgerAccount = { owner : Principal; subaccount : ?Blob };

	public type V1HistorySweep = { top : Nat; next : Nat };

	public type V1UnexplainedBlock = {
		subscription_id : Nat;
		block : Nat;
		at : Int64;
		operation : {
			#Transfer : { to : V1LedgerAccount };
			#Burn;
			#Approve;
		};
		amount : Nat;
		fee : ?Nat;
		memo : ?Blob;
		created_at_time : ?Nat64;
	};

	public func migration(
		old : {
			var paymentIntents : Map.Map<Nat, V2PaymentIntent>;
			var paymentRecords : Map.Map<Nat, V2PaymentRecord>;
		}
	) : {
		var paymentIntents : Map.Map<Nat, V2PaymentIntent>;
		var paymentRecords : Map.Map<Nat, V2PaymentRecord>;
		var cyclesLedgerIndex : ?Principal;
		var historyCursors : Map.Map<Nat, Nat>;
		var historySweeps : Map.Map<Nat, V1HistorySweep>;
		var unexplainedBlocks : Map.Map<Nat, V1UnexplainedBlock>;
		var paymentRecordBlocks : Map.Map<Nat, Nat>;
		var waitingPaymentTimes : Map.Map<Int64, Map.Map<Nat, ()>>;
	} {
		let paymentRecordBlocks = Map.empty<Nat, Nat>();
		for ((id, record) in Map.entries(old.paymentRecords)) {
			Map.add(paymentRecordBlocks, Nat.compare, record.block, id);
		};
		let waitingPaymentTimes = Map.empty<Int64, Map.Map<Nat, ()>>();
		for ((id, intent) in Map.entries(old.paymentIntents)) {
			let ids = switch (Map.get(waitingPaymentTimes, Int64.compare, intent.created_at_time)) {
				case (?ids) ids;
				case null {
					let ids = Map.empty<Nat, ()>();
					Map.add(waitingPaymentTimes, Int64.compare, intent.created_at_time, ids);
					ids;
				};
			};
			Map.add(ids, Nat.compare, id, ());
		};
		{
			var paymentIntents = old.paymentIntents;
			var paymentRecords = old.paymentRecords;
			var cyclesLedgerIndex = null;
			var historyCursors = Map.empty();
			var historySweeps = Map.empty();
			var unexplainedBlocks = Map.empty();
			var paymentRecordBlocks = paymentRecordBlocks;
			var waitingPaymentTimes = waitingPaymentTimes;
		};
	};
};
