/// Migration 19: app icons.
///
/// One new stable field, empty on introduction:
///   * `appIcons`: the pictures apps' writers gave as icons, by the hex of
///     their SHA-256, which the operator serves at `/icons/<hash>` (see
///     `Http.mo`). The type is spelled out here, so a later change to it
///     arrives as a migration of its own.
///
/// Output-only, so existing state carries through unchanged.

import Map "mo:core/Map";

module {
	type AppIcon = { content_type : Text; data : Blob; sha256 : Blob };

	public func migration(_ : {}) : { appIcons : Map.Map<Text, AppIcon> } {
		{ appIcons = Map.empty<Text, AppIcon>() };
	};
};
