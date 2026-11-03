/// engine-operator HTTP request handling.
///
/// Routes `http_request` queries and serves three certified assets, so the
/// responses validate at the HTTP Gateway:
///
/// - `/.well-known/ic-domains` — a plain-text, newline-terminated list of
///   the engine's custom domains.
/// - `/.well-known/ic-architecture` — the service-discoverability manifest
///   (https://skills.internetcomputer.org/skills/service-discoverability/)
///   declaring this operator and how to reach it and the engine's apps:
///   at `<canister-id>.icp.net`, or over the engine's custom domains on an
///   all-in-one engine. Publishing it opts the operator into ICP MCP under
///   the ICP MCP App Operator Terms.
/// - `/.well-known/ii-derivation-origin` — the Internet Identity origin
///   agents derive a user's principal for: the engine's platform domain
///   `https://<engine-name>--<slug>.opencloud.org`. Served only while the
///   engine has one; otherwise a certified 404 (agents then derive for the
///   visible origin).

import Blob "mo:core/Blob";
import Char "mo:core/Char";
import CertifiedData "mo:core/CertifiedData";
import Nat "mo:core/Nat";
import Nat32 "mo:core/Nat32";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Base64 "mo:base64";
import CertTree "mo:ic-certification/CertTree";
import Sha256 "mo:sha2/Sha256";
import HttpTypes "mo:http-types";

module {

	/// The well-known path the boundary node fetches to discover an
	/// engine's custom domains.
	public let IC_DOMAINS_PATH : Text = "/.well-known/ic-domains";

	/// The well-known path an AI agent (e.g. ICP MCP) fetches to discover
	/// which canisters make up the app and what each is for.
	public let IC_ARCHITECTURE_PATH : Text = "/.well-known/ic-architecture";

	/// The well-known path an agent reads to learn which origin to request
	/// Internet Identity delegations for.
	public let II_DERIVATION_ORIGIN_PATH : Text = "/.well-known/ii-derivation-origin";

	/// Zone of the backend-assigned platform domains
	/// (`<engine-name>--<slug>.opencloud.org`, see
	/// `docs/ai/backend/custom-domains.md`). A copy of the backend's
	/// `APP__CUSTOM_DOMAINS__BASE_DOMAIN` (default
	/// `custom_domains::DEFAULT_BASE_DOMAIN`): under any other zone no
	/// platform domain is found and `ii-derivation-origin` is a 404.
	public let PLATFORM_DOMAIN_SUFFIX : Text = ".opencloud.org";

	/// Body of every 404, certified for `ii-derivation-origin`.
	let NOT_FOUND_BODY : Text = "Not Found";

	/// The engine's platform domain among its claimed `domains`: a single
	/// `<engine-name>--<slug>` label directly under
	/// `PLATFORM_DOMAIN_SUFFIX`. User-supplied domains never match. During
	/// a rename both the old and new domain are claimed until the old one
	/// retires; the last in sorted order wins. `null` when there is none.
	public func platformDomain(domains : [Text]) : ?Text {
		var found : ?Text = null;
		for (d in domains.values()) {
			switch (Text.stripEnd(d, #text PLATFORM_DOMAIN_SUFFIX)) {
				case (?name) {
					if (Text.contains(name, #text "--") and not Text.contains(name, #char '.')) {
						found := ?d;
					};
				};
				case null ();
			};
		};
		found;
	};

	public class Api() {

		/// Top-level label under which asset hashes live in the merkle
		/// tree. Matches the IC asset-certification (v1) convention the
		/// HTTP gateway expects (`http_assets/<url>`). Not a module-level
		/// binding because `encodeUtf8` is a non-static expression.
		let HTTP_ASSETS_LABEL : Blob = Text.encodeUtf8("http_assets");

		let base64 = Base64.Base64(#v(Base64.V2), ?false);

		// --- request handling --------------------------------------------

		/// Route an HTTP request to a certified response. Only `GET` of
		/// `/.well-known/ic-domains`, `/.well-known/ic-architecture` and
		/// `/.well-known/ii-derivation-origin` (only while the engine has a
		/// platform domain; a certified 404 otherwise) return content;
		/// everything else is an uncertified 404. `self` is this operator's
		/// canister id; `allInOne` whether the engine serves its own zones
		/// (see `icArchitectureBody`).
		public func handle(ct : CertTree.Ops, req : HttpTypes.Request, domains : [Text], self : Principal, allInOne : Bool) : HttpTypes.Response {
			// The gateway sends a relative URL that may carry a query
			// string; route on the path only.
			let path = requestPath(req.url);
			if (req.method == "GET" and path == IC_DOMAINS_PATH) {
				respondCertified(ct, IC_DOMAINS_PATH, 200, "text/plain; charset=utf-8", icDomainsBody(domains));
			} else if (req.method == "GET" and path == IC_ARCHITECTURE_PATH) {
				respondCertified(ct, IC_ARCHITECTURE_PATH, 200, "application/json", icArchitectureBody(domains, self, allInOne));
			} else if (req.method == "GET" and path == II_DERIVATION_ORIGIN_PATH) {
				switch (platformDomain(domains)) {
					case (?d) respondCertified(ct, II_DERIVATION_ORIGIN_PATH, 200, "text/plain; charset=utf-8", iiDerivationOriginBody(d));
					case null respondCertified(ct, II_DERIVATION_ORIGIN_PATH, 404, "text/plain; charset=utf-8", NOT_FOUND_BODY);
				};
			} else {
				notFound();
			};
		};

		// --- certification -----------------------------------------------

		/// Recompute the hashes of every served asset — each is a pure
		/// function of the domain list, `self` and `allInOne` — and publish
		/// the tree's root as the canister's certified data. Without a
		/// platform domain the derivation origin certifies the 404 body, so
		/// the gateway passes the 404 on instead of failing verification.
		/// Call after any change to the domain or base-domain list (and on
		/// install/upgrade).
		public func setCertifiedDomainData(ct : CertTree.Ops, domains : [Text], self : Principal, allInOne : Bool) {
			ct.put([HTTP_ASSETS_LABEL, Text.encodeUtf8(IC_DOMAINS_PATH)], assetHash(icDomainsBody(domains)));
			ct.put([HTTP_ASSETS_LABEL, Text.encodeUtf8(IC_ARCHITECTURE_PATH)], assetHash(icArchitectureBody(domains, self, allInOne)));
			let originBody = switch (platformDomain(domains)) {
				case (?d) iiDerivationOriginBody(d);
				case null NOT_FOUND_BODY;
			};
			ct.put([HTTP_ASSETS_LABEL, Text.encodeUtf8(II_DERIVATION_ORIGIN_PATH)], assetHash(originBody));
			ct.setCertifiedData();
		};

		// --- body --------------------------------------------------------

		/// Build the `/.well-known/ic-domains` body: one domain per line,
		/// each terminated by a newline.
		public func icDomainsBody(domains : [Text]) : Text {
			var body = "";
			for (d in domains.values()) {
				body #= d # "\n";
			};
			body;
		};

		/// Build the `/.well-known/ic-architecture` manifest. Declares ONLY
		/// this operator — the manifest's scope is every canister ICP MCP
		/// may call, and the engine's app canisters are not ours to declare.
		/// The description tells an agent how to reach the operator and the
		/// engine's apps: at `https://<canister-id>.icp.net`, or, on an
		/// all-in-one engine (whose nodes serve `<canister-id>.<domain>`
		/// themselves), over the engine's custom domains. With no domain yet
		/// (local, or before the backend pushes one) the URL sentences are
		/// omitted.
		public func icArchitectureBody(domains : [Text], self : Principal, allInOne : Bool) : Text {
			let id = Principal.toText(self);
			var description = "Manages one Open Cloud engine (https://opencloud.org): its canisters, members, custom domains and governance proposals. Call getApiDoc first.";
			if (domains.size() > 0) {
				var urls = "";
				// Each domain's `_canister-id` record points at this operator,
				// so the bare domain is its origin too.
				for (d in domains.values()) {
					urls #= (if (urls == "") "" else ", ") # "https://" # d # (if (allInOne) ", https://" # id # "." # d else "");
				};
				if (allInOne) {
					description #= " Reachable at " # urls # "."
					# " Every canister on the engine is served at https://<canister-id>.<engine domain>, where the engine domain is one of the domains above (also returned by the listDomains query).";
				} else {
					description #= " Reachable at " # urls # ", https://" # id # ".icp.net."
					# " Every canister on the engine is served at https://<canister-id>.icp.net.";
				};
			};
			description #= " Engine members list the engine's canisters with the list_canisters composite query and reach each app at its own URL."
			# " create_canister (needs the CreateCanister permission) creates a new, empty canister on the engine, controlled by the caller, to deploy a new app into."
			# " ICP MCP may not call the management canister directly: to create a canister and install a wasm, call proxy with the management canister's create_canister and install_code methods; getApiDoc shows how.";

			"{\n"
			# "  \"version\": \"1.0.0\",\n"
			# "  \"canisters\": [\n"
			# "    {\n"
			# "      \"id\": " # jsonString(id) # ",\n"
			# "      \"name\": \"engine-operator\",\n"
			# "      \"role\": \"the engine operator\",\n"
			# "      \"description\": " # jsonString(description) # "\n"
			# "    }\n"
			# "  ]\n"
			# "}\n";
		};

		/// Build the `/.well-known/ii-derivation-origin` body for platform
		/// domain `d`: the canonical `https://host` origin on a single line.
		public func iiDerivationOriginBody(d : Text) : Text = "https://" # d # "\n";

		// --- helpers -----------------------------------------------------

		/// Encode `t` as a quoted JSON string literal. Domains are
		/// unvalidated `Text`, so escape quotes, backslashes and control
		/// characters rather than trust them.
		func jsonString(t : Text) : Text {
			var out = "\"";
			for (c in t.chars()) {
				out #= switch (c) {
					case ('\"') "\\\"";
					case ('\\') "\\\\";
					case ('\n') "\\n";
					case ('\r') "\\r";
					case ('\t') "\\t";
					case _ {
						let n = Char.toNat32(c);
						if (n < 0x20) "\\u00" # hexDigit(n / 16) # hexDigit(n % 16) else Char.toText(c);
					};
				};
			};
			out # "\"";
		};

		/// Lowercase hex digit for `n` in `0..15` ('0' is 0x30, 'a' is 0x61).
		func hexDigit(n : Nat32) : Text {
			Char.toText(Nat32.toChar(if (n < 10) 0x30 + n else 0x57 + n));
		};

		/// Build a certified response for a served asset: hashes the
		/// body path into a witness over the current certified tree and
		/// attaches the `ic-certificate` header. v1 certifies the body only,
		/// not `status`.
		func respondCertified(ct : CertTree.Ops, url : Text, status : Nat16, contentType : Text, bodyText : Text) : HttpTypes.Response {
			let body = Text.encodeUtf8(bodyText);
			{
				status_code = status;
				headers = [
					("content-type", contentType),
					("content-length", Nat.toText(body.size())),
					("cache-control", "no-store"),
					certificateHeader(ct, url)
				];
				body;
				streaming_strategy = null;
				upgrade = null;
			};
		};

		func notFound() : HttpTypes.Response {
			let body = Text.encodeUtf8(NOT_FOUND_BODY);
			{
				status_code = 404;
				headers = [
					("content-type", "text/plain; charset=utf-8"),
					("content-length", Nat.toText(body.size()))
				];
				body;
				streaming_strategy = null;
				upgrade = null;
			};
		};

		/// The `ic-certificate` response header (asset-certification v1):
		/// the system certificate plus a CBOR-encoded witness revealing
		/// the requested asset's hash in the certified tree. Retrieving
		/// the certificate only works inside a query call.
		func certificateHeader(ct : CertTree.Ops, url : Text) : HttpTypes.Header {
			let witness = ct.reveal([HTTP_ASSETS_LABEL, Text.encodeUtf8(url)]);
			let encoded = ct.encodeWitness(witness);
			let cert : Blob = switch (CertifiedData.getCertificate()) {
				case (?c) c;
				case null Text.encodeUtf8("getCertificate failed — call as a query");
			};
			(
				"ic-certificate",
				"certificate=:" # b64(cert) # ":, tree=:" # b64(encoded) # ":"
			);
		};

		func assetHash(bodyText : Text) : Blob {
			Sha256.fromBlob(#sha256, Text.encodeUtf8(bodyText));
		};

		/// Strip any query string from the request URL, returning just the
		/// path portion.
		func requestPath(url : Text) : Text {
			switch (Text.split(url, #char '?').next()) {
				case (?p) p;
				case null url;
			};
		};

		/// Standard-alphabet base64 (via `mo:base64`).
		func b64(blob : Blob) : Text {
			base64.encode(#bytes(Blob.toArray(blob)));
		};
	};
};
