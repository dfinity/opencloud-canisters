/// Migration 28 — a default model for each inference provider.
///
/// Reshapes `operatorInference.providers`: every provider gains
/// `default_model`, the model the operator puts in a request that names none
/// (see `Operators.mo`). Stored providers get `null`, since only the backend's
/// config knows the model; its `setOperatorInference` fills it once the config
/// has one. Until then this canister installs operators with the setting as
/// it was.
///
/// The input shape is the one `OperatorInference` wrote; this step spells both
/// out so it keeps type-checking against what it reads and writes.

import Array "mo:core/Array";

module {
	type V1Provider = { id : Text; name : Text; base_url : Text };
	type V2Provider = { id : Text; name : Text; base_url : Text; default_model : ?Text };

	public func migration(old : { var operatorInference : { iig_canister : ?Principal; providers : [V1Provider] } }) : {
		var operatorInference : { iig_canister : ?Principal; providers : [V2Provider] };
	} {
		let providers = Array.map<V1Provider, V2Provider>(
			old.operatorInference.providers,
			func(p) = { id = p.id; name = p.name; base_url = p.base_url; default_model = null }
		);
		{ var operatorInference = { iig_canister = old.operatorInference.iig_canister; providers } };
	};
};
