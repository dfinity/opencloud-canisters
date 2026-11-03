/// Migration 5 — record the DNS load balancer's principal.
///
/// One new stable field, empty on introduction:
///   * `dnsLbPrincipal` — the only caller allowed to invoke
///     `getHttpGatewayConfigBySubnet`, which reads an engine's base domains +
///     DNS API key through from that engine's engine-operator. Seeded from
///     `InitArgs.dns_lb_principal`; `setDnsLbPrincipal` rotates it without an
///     upgrade.
///
/// Minted `null` deliberately: the read hands out a credential, so it stays
/// closed until a principal is recorded.
///
/// Output-only, so existing state carries through unchanged.

module {
	public func migration(_ : {}) : { var dnsLbPrincipal : ?Principal } {
		{ var dnsLbPrincipal = null };
	};
};
