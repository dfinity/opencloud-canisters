/// Pins the funding-subaccount scheme to fixed vectors, so a change that would
/// rehome already-funded addresses fails here instead of quietly moving where
/// an engine's balance is paid into. Each vector is
/// `sha256("engine-canister/subaccount" || 0x01 || tag || id)`, computed
/// independently of this module. Driven by the
/// backend integration test `engine_canister_subaccounts_tests` through
/// `moc -r`; not part of the canister build.

import Debug "mo:core/Debug";

import Subaccounts "../src/Subaccounts";

assert Subaccounts.billing(0) == ("\96\45\3a\ed\77\23\c4\b6\80\4d\fc\86\87\31\9c\03\b1\1b\70\b8\2f\9a\a2\4b\10\1a\1a\60\b5\9c\e7\50" : Blob);
assert Subaccounts.billing(1) == ("\a2\49\d5\a1\7c\1b\4f\28\ac\2a\0e\22\d1\24\74\4b\f9\d0\5f\46\76\54\36\f0\68\29\28\9c\d7\a5\b6\07" : Blob);
assert Subaccounts.billing(2) == ("\55\32\7a\15\8f\3e\88\38\ad\14\e8\92\cb\04\0d\07\19\44\5a\29\a3\11\b4\b6\b7\73\90\8d\40\b5\14\3a" : Blob);
assert Subaccounts.freeze(0) == ("\f4\af\12\47\60\1d\17\ba\82\e2\48\f3\96\fa\72\6c\75\3d\6f\42\9c\9f\6c\14\b1\3b\28\e9\1c\ad\51\5a" : Blob);

Debug.print("SUBACCOUNTS OK");
