/// The engine canister as the processor reads it: one subscription's funding
/// position, a public query since v0.16.x (`getFundingPosition`, what prod's
/// engine canister answers); every position at once (`listFundingPositions`),
/// which the top-up pass walks; and an engine's subscription, billing account,
/// state and a principal's role on it (`getEngineFunding`, slim payments §5),
/// which is where a direct funding's cycles go and who may act for a running
/// engine; and the cycles/USD rate every processor sells at (`rate`). Two
/// updates: `tickSubscription`, asked once a delivery lands, so the engine
/// starts or shows the deposit at once; and `holdNodesForPayment`, asked
/// before an authorized purchase's payment is taken. Only the fields read are
/// declared; candid skips the rest of a record, so this stays decodable as
/// the canister grows.
/// Errors and states are declared `opt`, so a tag added on the engine
/// canister decodes as `null` rather than failing the call.

import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Types "./Types";

module {

	/// A subscription's state. The payloads are not read: a record with fewer
	/// fields is a supertype, so the canister's own payloads decode into `{}`.
	public type SubscriptionState = {
		#Pending;
		#ReadyToCreate;
		#Active;
		#Canceling;
		#Frozen;
		#Deleting : {};
		#Terminated : {};
	};

	public type FundingPosition = {
		subscription_id : Types.SubscriptionId;
		/// The engine the subscription bills; always set by the engine
		/// canister, `opt` so an older one still decodes.
		engine_id : ?Types.EngineId;
		/// When the balance was read off the ledger; always set by the engine
		/// canister, `opt` so an older one still decodes.
		snapshot_at : ?Types.Timestamp;
		/// Cycles a day the engine costs now.
		daily_cost : Nat;
		/// The day-check the balance stops covering; null while nothing bills.
		drains_at : ?Types.Timestamp;
		state : ?SubscriptionState;
	};

	/// The two answers read: `#NotFound` is a subscription the engine
	/// canister does not know, `#BadRequest` one it knows but neither bills
	/// nor has parked yet (a reservation waiting on its funding), or has not
	/// read since its last upgrade.
	public type PositionError = {
		#NotFound;
		#BadRequest : Text;
	};

	public type PositionResult = {
		#ok : FundingPosition;
		#err : ?PositionError;
	};

	/// An ICRC-1 account as the engine canister names its own: always with a
	/// subaccount.
	public type Account = { owner : Principal; subaccount : Blob };

	/// A principal's own role on an engine's member list.
	public type Role = { #Owner; #Admin };

	/// What `getEngineFunding` answers: the engine's subscription, the account
	/// its cycles go to, its state (`#Pending` for a reservation not funded
	/// yet), its position once the readings pass has read it, and the named
	/// principal's role on it (`null` for none, or when none was named).
	public type EngineFunding = {
		subscription_id : Types.SubscriptionId;
		billing_account : Account;
		state : ?SubscriptionState;
		position : ?FundingPosition;
		role : ?Role;
		/// When a reservation lapses, as the engine canister quoted it: the
		/// only end a purchase's page is held to. `null` for an engine not a
		/// standing reservation, and from an engine canister before the field.
		reservation_expires_at : ?Types.Timestamp;
	};

	/// `getEngineFunding`'s question: the engine, and the principal whose role
	/// is asked, if any.
	public type FundingArgs = {
		engine_id : Types.EngineId;
		principal : ?Principal;
	};

	/// `#NotFound`: an engine the canister does not know, or whose
	/// subscription ended — what a processor reads as "refund".
	public type FundingResult = {
		#ok : EngineFunding;
		#err : ?PositionError;
	};

	/// The refusals of `tickSubscription` the processor logs; any other
	/// decodes as `null`.
	public type TickError = {
		#NotFound;
		#Unauthorized;
		#BadRequest : Text;
		#Internal : Text;
	};

	/// What `tickSubscription` answers: the subscription it stepped (none of
	/// it read), or a refusal.
	public type TickResult = {
		#ok : {};
		#err : ?TickError;
	};

	/// Where the rate came from: read off the exchange-rate canister, or set
	/// by a platform admin, which does not age while it is the rate in force.
	public type RateSource = { #xrc; #set };

	/// What `rate` answers: the cycles a dollar buys, when the engine canister
	/// read (or an admin set) it, and from where. The source is `opt`, as the
	/// states are, so a source added on the engine canister decodes as `null`
	/// (a rate that ages) rather than failing every read of the rate.
	public type Rate = {
		cycles_per_usd : Nat;
		read_at : Types.Timestamp;
		source : ?RateSource;
	};

	/// The engine canister's refusals of a node hold, as its `EngineError`
	/// declares them; a tag added later decodes as `null`.
	public type HoldError = {
		#NotFound;
		#Unauthorized;
		#NotVetted;
		#AlreadyExists;
		#SlugConflict : Text;
		#BadRequest : Text;
		#ControllerError : Text;
		#InvalidTransition : Text;
		#Internal : Text;
	};

	/// What `holdNodesForPayment` answers: the reservation's nodes held
	/// until `expires_at` (asked again, the hold is extended), the nodes
	/// someone else holds (nothing held), or a refusal.
	public type PaymentHoldResult = {
		#held : { expires_at : Types.Timestamp };
		#taken : [Principal];
		#err : ?HoldError;
	};

	public type Engine = actor {
		getFundingPosition : shared query Types.SubscriptionId -> async PositionResult;
		getEngineFunding : shared query FundingArgs -> async FundingResult;
		listFundingPositions : shared query () -> async [FundingPosition];
		/// The rate in force; `null` until the engine canister's first.
		rate : shared query () -> async ?Rate;
		tickSubscription : shared Types.SubscriptionId -> async TickResult;
		/// Hold a reservation's nodes for a few minutes while its payment is
		/// taken: only for the payment processors the engine canister lists.
		holdNodesForPayment : shared Types.SubscriptionId -> async PaymentHoldResult;
	};

	/// How a hold answer reads for the payment it was asked for.
	public type Hold = {
		#held;
		/// Someone else holds these of the reservation's nodes.
		#taken : [Principal];
		/// No reservation waiting on its payment to hold nodes for.
		#ended : Text;
		/// Not answered, or not for this processor yet: asked again later.
		#unavailable : Text;
	};

	public func holdOf(result : PaymentHoldResult) : Hold {
		switch (result) {
			case (#held _) #held;
			case (#taken nodes) #taken(nodes);
			case (#err(?(#NotFound or #BadRequest _ or #InvalidTransition _))) #ended(debug_show (result));
			case (#err e) #unavailable("the engine canister refused the hold: " # debug_show (e));
		};
	};

	/// How long the processor waits on a tick: a bounded-wait call, so an
	/// engine canister that never answers holds nothing of the processor's.
	public let TICK_TIMEOUT_SECONDS : Nat32 = 30;

	/// The engine canister takes one tick an engine a minute from a caller
	/// that does not manage it, as the processor does not: a tick it refused
	/// for that is asked again after this, once.
	public let TICK_RETRY_SECONDS : Nat = 61;

	/// Whether the engine canister refused a tick only for coming too soon
	/// after the last one ("read moments ago").
	public func tooSoon(e : ?TickError) : Bool = switch (e) {
		case (?#BadRequest message) Text.contains(message, #text "moments ago");
		case _ false;
	};

	public func at(id : Principal) : Engine = actor (Principal.toText(id));

	/// Whether a reading taken at `snapshotAt` shows a delivery made at
	/// `deliveredAt`: only a reading taken after it. A reading with no time
	/// on it is not trusted once something was delivered.
	public func readingShows(snapshotAt : ?Types.Timestamp, deliveredAt : ?Types.Timestamp) : Bool {
		switch (deliveredAt, snapshotAt) {
			case (null, _) true;
			case (?delivered, ?read) read > delivered;
			case (?_, null) false;
		};
	};

	/// The ledger account a billing account is, as the processor sends to one.
	public func ledgerAccount(account : Account) : Types.LedgerAccount = {
		owner = account.owner;
		subaccount = ?account.subaccount;
	};

	/// Whether the engine is ending: being deleted or ended already. Its cycles
	/// would land on an account nothing bills any more.
	/// Whether automatic top-ups fund an engine in `state`: an active one, or
	/// one the backend halted for non-payment, so a card fixed after the halt
	/// pays the next day's attempt and the backend's watchdog lifts the halt
	/// once the balance is back.
	public func toppedUp(state : ?SubscriptionState) : Bool = state == ?#Active or state == ?#Frozen;

	public func ending(state : ?SubscriptionState) : Bool {
		switch (state) {
			case (?(#Deleting _ or #Terminated _)) true;
			case _ false;
		};
	};

	/// Whether the engine is still a reservation waiting on its funding.
	public func reserved(state : ?SubscriptionState) : Bool = state == ?#Pending;
};
