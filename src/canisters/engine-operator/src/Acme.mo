/// engine-operator ACME account storage.
///
/// The ACME account an engine's own nodes renew their TLS certificates with.
///
/// The fields are exactly what Rust's `instant_acme::AccountCredentials`
/// needs, so a node can construct one directly from a read:
///   * `id`        — the account URL (kid) the ACME server issued.
///   * `key_pkcs8` — the account private key: PKCS#8 DER, base64url,
///                   unpadded. NOT PEM and NOT standard base64.
///   * `directory` — the ACME directory URL.
///
/// `directory` is required here even though `instant_acme` treats it as
/// optional. It accepts either `directory` or a pre-resolved `urls` set, and
/// we deliberately do not model `urls` — so an account stored without
/// `directory` would be unusable, and rejecting it on write beats storing it.
///
/// Read access is split by field: `id` and `directory` are ordinary account
/// metadata any ACL member may see, while `key_pkcs8` is key material only
/// the engine's own nodes may read (see `main.mo`).

module {

	/// A stored ACME account. Field names match `AccountCredentials`.
	public type Account = {
		id : Text;
		key_pkcs8 : Text;
		directory : Text;
	};

	public class Api() {

		/// Build an account, rejecting any empty field.
		public func make(id : Text, keyPkcs8 : Text, directory : Text) : { #ok : Account; #err : Text } {
			if (id == "") return #err("id must not be empty");
			if (keyPkcs8 == "") return #err("key_pkcs8 must not be empty");
			if (directory == "") return #err("directory must not be empty");
			#ok({ id; key_pkcs8 = keyPkcs8; directory });
		};
	};
};
