/// Migration 13 — one inference provider on at a time, each with a default
/// model.
///
/// Reshapes `inferenceProviders` (see `Inference.mo`): every provider gains
/// `defaultModel`, the model the operator puts in a request that names none.
/// The two providers that exist get theirs (`iig`: `class/default`,
/// `caffeine`: `router`); any other gets `""`, which fills nothing, until the
/// next install arguments list the providers again, as the fleet upgrade does.
/// At most one provider stays on: the first on by id other than `iig`, since
/// the owner turned it on over `iig`, else `iig` if it is on.
///
/// The input shape is the **frozen** `AddInference.V1Provider`.

import Map "mo:core/Map";
import Text "mo:core/Text";

import AddInference "20261103_000000_AddInference";

module {
	public type V2Provider = { name : Text; baseUrl : Text; enabled : Bool; defaultModel : Text };

	let IIG : Text = "iig";

	func defaultModel(id : Text) : Text {
		switch (id) {
			case "iig" "class/default";
			case "caffeine" "router";
			case _ "";
		};
	};

	public func migration(old : { inferenceProviders : Map.Map<Text, AddInference.V1Provider> }) : {
		inferenceProviders : Map.Map<Text, V2Provider>;
	} {
		var kept : ?Text = null;
		for ((id, p) in Map.entries(old.inferenceProviders)) {
			if (p.enabled and (kept == null or kept == ?IIG)) kept := ?id;
		};
		let providers = Map.empty<Text, V2Provider>();
		for ((id, p) in Map.entries(old.inferenceProviders)) {
			Map.add(
				providers,
				Text.compare,
				id,
				{
					name = p.name;
					baseUrl = p.baseUrl;
					enabled = kept == ?id;
					defaultModel = defaultModel(id);
				}
			);
		};
		{ inferenceProviders = providers };
	};
};
