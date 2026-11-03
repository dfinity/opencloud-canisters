/// Migration 7 — one DNS API key, many URLs.
///
/// Reshapes `dnsApi` from a single `{url; key}` to `{urls; key}`: the
/// credential authenticates against the DNS *service*, not one host, so an
/// engine holds one key and a list of endpoints that accept it (see
/// `DnsApi.mo`). An existing config carries over with its single URL as a
/// one-element list and its key untouched; an unset one stays unset.
///
/// The input shape is the **frozen** `AddNodeConfig.V1DnsApiConfig` — that
/// migration introduced `dnsApi` and now pins the shape it wrote, so there is
/// a single source of truth for this step's input.

import AddNodeConfig "20260817_000000_AddNodeConfig";
import DnsApi "../DnsApi";

module {

	public func migration(old : { var dnsApi : ?AddNodeConfig.V1DnsApiConfig }) : {
		var dnsApi : ?DnsApi.Config;
	} {
		let migrated = switch (old.dnsApi) {
			case null null;
			case (?config) ?{ urls = [config.url]; key = config.key };
		};
		{ var dnsApi = migrated };
	};
};
