/// How often a refresh may force a pass, and what a canister's history says of the operator's controller write; run by `engine_operator_canister_domains_tests` through `moc -r`.

import Debug "mo:core/Debug";
import Principal "mo:core/Principal";

import DomainFiles "../src/DomainFiles";
import Management "../src/Management";

let operator = Principal.fromText("ryjl3-tyaaa-aaaaa-aaaba-cai");
let owner = Principal.fromText("r7inp-6aaaa-aaaaa-aaabq-cai");
let member = Principal.fromText("rrkah-fqaaa-aaaaa-aaaaq-cai");

let minute = DomainFiles.REFRESH_INTERVAL_NS;

// The first refresh, or one a minute after the last, runs now; one in between waits for the rest of the minute.
do {
	assert DomainFiles.refreshDelay(null, 5 * minute) == 0;
	assert DomainFiles.refreshDelay(?(5 * minute), 6 * minute) == 0;
	assert DomainFiles.refreshDelay(?(5 * minute), 7 * minute) == 0;
	assert DomainFiles.refreshDelay(?(5 * minute), 5 * minute) == 60_000_000_000;
	assert DomainFiles.refreshDelay(?(5 * minute), 5 * minute + 45_000_000_000) == 15_000_000_000;
};

func byUser(controllers : [Principal]) : Management.Change = {
	origin = #from_user({ user_id = owner });
	details = ?#controllers_change({ controllers });
};

func byOperator(controllers : [Principal]) : Management.Change = {
	origin = #from_canister({ canister_id = operator; canister_version = null });
	details = ?#controllers_change({ controllers });
};

let deploy : Management.Change = { origin = #from_user({ user_id = owner }); details = null };

func info(total : Nat64, recent : [Management.Change]) : Management.CanisterInfoResult = {
	total_num_changes = total;
	recent_changes = recent;
	controllers = [];
};

let written = [owner, member, operator];

// Nothing but the operator's write since its read (a deploy does not count): the write stands.
do {
	assert DomainFiles.checkControllerWrite(info(4, [byUser([owner, member]), byOperator(written)]), 3, operator, written) == #kept;
	assert DomainFiles.checkControllerWrite(info(5, [byOperator(written), deploy]), 3, operator, [operator, member, owner]) == #kept;
	assert DomainFiles.checkControllerWrite(info(5, [deploy, byOperator(written)]), 3, operator, written) == #kept;
};

// The owner dropped the member between the read and the write: the write put the member back, so the owner's list is what to restore.
do {
	assert DomainFiles.checkControllerWrite(info(5, [byUser([owner]), byOperator(written)]), 3, operator, written) == #replaced({
		controllers = [owner];
		latest = true;
	});
	// Changed again since: that list is someone's later decision, not the operator's to undo.
	assert DomainFiles.checkControllerWrite(info(6, [byUser([owner]), byOperator(written), byUser([owner])]), 3, operator, written) == #replaced({
		controllers = [owner];
		latest = false;
	});
};

// A write back is checked the same way: one more change before it is found, and is what to put back next.
do {
	assert DomainFiles.checkControllerWrite(info(7, [byOperator(written), byUser([owner, member]), byOperator([owner])]), 5, operator, [owner]) == #replaced({
		controllers = [owner, member];
		latest = true;
	});
	assert DomainFiles.checkControllerWrite(info(6, [byUser([owner]), byOperator([owner])]), 5, operator, [owner]) == #kept;
};

// A `settings_change` counts when it sets the controllers, and not when it leaves them.
do {
	let settings = func(controllers : ?[Principal]) : Management.Change = {
		origin = #from_user({ user_id = owner });
		details = ?#settings_change({ controllers });
	};
	let ownSettings : Management.Change = {
		origin = #from_canister({ canister_id = operator; canister_version = null });
		details = ?#settings_change({ controllers = ?written });
	};
	assert DomainFiles.checkControllerWrite(info(5, [settings(null), ownSettings]), 3, operator, written) == #kept;
	assert DomainFiles.checkControllerWrite(info(5, [settings(?[owner]), ownSettings]), 3, operator, written) == #replaced({
		controllers = [owner];
		latest = true;
	});
	assert DomainFiles.checkControllerWrite(info(5, [byOperator(written), settings(?[owner])]), 3, operator, written) == #kept;
};

// A history that no longer reaches back to the read, or that lacks the write, says nothing for certain.
do {
	assert DomainFiles.checkControllerWrite(info(30, [byOperator(written)]), 3, operator, written) == #unknown;
	assert DomainFiles.checkControllerWrite(info(4, [byUser(written)]), 3, operator, written) == #unknown;
	assert DomainFiles.checkControllerWrite(info(2, []), 3, operator, written) == #unknown;
};

Debug.print("DOMAIN FILES OK");
