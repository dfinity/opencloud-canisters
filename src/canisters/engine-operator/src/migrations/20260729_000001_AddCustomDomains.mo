/// Migration 2 — add custom-domain storage.
///
/// The engine's custom domains used to live in the backend DB and were
/// uploaded to a separate custom-domain asset canister as
/// `/.well-known/ic-domains`. They now live here on the operator, which
/// serves that file itself over a certified `http_request` query (see
/// `Http.mo` / `Domains.mo`). This lets us drop the asset canister.
///
/// One new stable field:
///   * `domains` — the `Set<Text>` of claimed FQDNs.
///
/// The HTTP asset-certification tree (`Http.mo`) is deliberately NOT
/// persisted — it is a pure derivation of `domains` (see `main.mo`) and
/// is rebuilt on every install/upgrade, matching the Rust convention.
///
/// Output-only, so existing state (members, caffeineSettings) is carried
/// through unchanged.

import Domains "../Domains";

module {
	public func migration(_ : {}) : { domains : Domains.Domains } {
		{ domains = Domains.Api().empty() };
	};
};
