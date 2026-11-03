/// Migration 6 — add all-in-one node config.
///
/// What an all-in-one engine node needs to run its `ic-gateway` and terminate
/// TLS for the engine. Three new stable fields, all empty on introduction:
///   * `baseDomains`  — the zones the engine serves. Reuses
///     `Domains.Domains` (a `Set<Text>`), the same container as the custom
///     domains, since it is the same shape of data.
///   * `dnsApi`       — the DNS provider endpoint + API key, used for the
///     ACME dns-01 challenge (see `DnsApi.mo`).
///   * `acmeAccount`  — the ACME account the nodes renew certificates with
///     (see `Acme.mo`).
///
/// Output-only, so existing state carries through unchanged.

import Acme "../Acme";
import Domains "../Domains";

module {

	/// The DNS API config this migration introduced: a single endpoint plus
	/// its key. **Frozen** — migration 7 reshapes it to one key with many
	/// URLs and imports this as its input, so it must never be retyped to
	/// the evolving `DnsApi.Config` alias.
	public type V1DnsApiConfig = {
		url : Text;
		key : Text;
	};

	public func migration(_ : {}) : {
		baseDomains : Domains.Domains;
		var dnsApi : ?V1DnsApiConfig;
		var acmeAccount : ?Acme.Account;
	} {
		{
			baseDomains = Domains.Api().empty();
			var dnsApi = null;
			var acmeAccount = null;
		};
	};
};
