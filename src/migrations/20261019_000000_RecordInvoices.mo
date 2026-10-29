/// Migration 8 — the invoice a charge gets after it, as a record.
///
/// A charge on a saved card is one PaymentIntent (slim payments §12): no
/// invoice takes the money. Once its cycles are sent, a pass makes the
/// payment's invoice as a record — a draft, its line, marked paid out of band
/// — so it is never open and never payable. Kept here by order, with how far
/// it got, so a pass that stops resumes rather than repeats; it starts empty.
///
/// **Frozen**, as every step of the chain.

import Map "mo:core/Map";

module {

	public type V1RecordStage = {
		/// Funded; nothing made on Stripe yet.
		#due;
		/// The draft exists (`invoice`), without its line.
		#created;
		/// The draft has its line.
		#lined;
		/// Marked paid out of band: done.
		#paid;
		/// Given up on after `attempts`, with Stripe's last answer.
		#failed : Text;
	};

	public type V1RecordInvoice = {
		invoice : ?Text;
		stage : V1RecordStage;
		attempts : Nat;
		updated_at : Int64;
	};

	public func migration(_ : {}) : {
		var records : Map.Map<Text, V1RecordInvoice>;
	} {
		{ var records = Map.empty<Text, V1RecordInvoice>() };
	};
};
