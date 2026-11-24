/// engine-operator HTTP request handling.
///
/// Routes `http_request` queries and serves four certified responses, so they
/// validate at the HTTP Gateway:
///
/// - `/` — a page that sends the browser on to the engine's console page.
/// - `/.well-known/ic-domains` — a plain-text, newline-terminated list of
///   the engine's custom domains.
/// - `/.well-known/ic-architecture` — the service-discoverability manifest
///   (https://skills.internetcomputer.org/skills/service-discoverability/)
///   declaring this operator and how to reach it and the engine's apps:
///   at `<canister-id>.icp.net`, or over the engine's custom domains on an
///   all-in-one engine. Publishing it opts the operator into ICP MCP under
///   the ICP MCP App Operator Terms.
/// - `/.well-known/ii-derivation-origin` — the Internet Identity origin
///   agents derive a user's principal for: this operator's own host
///   `https://<canister-id>.icp.net`, which no rename or zone move changes.
/// - `/icons/<hash>`: a picture an app's writer gave as its icon (see
///   `AppRecords.iconType`), at the hex of its SHA-256. Certified with v2, its
///   headers included: the bytes are a member's, and a node that could serve
///   them as a page would run them on the origin agents sign in through.

import Array "mo:core/Array";
import Blob "mo:core/Blob";
import CertifiedData "mo:core/CertifiedData";
import Char "mo:core/Char";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Nat8 "mo:core/Nat8";
import Principal "mo:core/Principal";
import Text "mo:core/Text";

import Base64 "mo:base64";
import CertTree "mo:ic-certification/CertTree";
import ReqData "mo:ic-certification/ReqData";
import Sha256 "mo:sha2/Sha256";
import HttpTypes "mo:http-types";

import AppRecords "./AppRecords";
import Json "./Json";
import Types "./Types";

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

	/// The path a browser opens; see `rootBody`.
	public let ROOT_PATH : Text = "/";

	/// The console's engine list; an engine's page is `<this>/<engine id>`.
	public let CONSOLE_ENGINES_URL : Text = "https://opencloud.org/console/engines";

	let NOT_FOUND_BODY : Text = "Not Found";

	// An icon's headers, every one certified (see `iconTreePath`).
	let ICON_CACHE_CONTROL : Text = "public, max-age=31536000, immutable";
	let ICON_CSP : Text = "default-src 'none'; sandbox";
	let ICON_EXPRESSION_HEADER : Text = "IC-CertificateExpression";
	/// Response certification v2: no request certification, these response headers.
	let ICON_EXPRESSION : Text = "default_certification(ValidationArgs{certification:Certification{no_request_certification:Empty{},response_certification:ResponseCertification{certified_response_headers:ResponseHeaderList{headers:[\"content-type\",\"cache-control\",\"x-content-type-options\",\"content-security-policy\"]}}}})";

	public class Api() {

		/// Top-level label under which asset hashes live in the merkle
		/// tree. Matches the IC asset-certification (v1) convention the
		/// HTTP gateway expects (`http_assets/<url>`). Not a module-level
		/// binding because `encodeUtf8` is a non-static expression.
		let HTTP_ASSETS_LABEL : Blob = Text.encodeUtf8("http_assets");

		let base64 = Base64.Base64(#v(Base64.V2), ?false);

		// --- request handling --------------------------------------------

		/// Route an HTTP request to a certified response. Only `GET` of `/`,
		/// `/.well-known/ic-domains`, `/.well-known/ic-architecture`,
		/// `/.well-known/ii-derivation-origin` and an icon `iconOf` holds
		/// return content; everything else is an uncertified 404. `self` is
		/// this operator's canister id; `allInOne` whether the engine serves
		/// its own zones (see `icArchitectureBody`); `engineId` the engine `/`
		/// links to.
		public func handle(ct : CertTree.Ops, req : HttpTypes.Request, domains : [Text], self : Principal, allInOne : Bool, engineId : ?Text, iconOf : Text -> ?Types.AppIcon) : HttpTypes.Response {
			// The gateway sends a relative URL that may carry a query
			// string; route on the path only.
			let path = requestPath(req.url);
			if (req.method == "GET" and path == ROOT_PATH) {
				respondCertified(ct, ROOT_PATH, 200, "text/html; charset=utf-8", rootBody(engineId));
			} else if (req.method == "GET" and path == IC_DOMAINS_PATH) {
				respondCertified(ct, IC_DOMAINS_PATH, 200, "text/plain; charset=utf-8", icDomainsBody(domains));
			} else if (req.method == "GET" and path == IC_ARCHITECTURE_PATH) {
				respondCertified(ct, IC_ARCHITECTURE_PATH, 200, "application/json", icArchitectureBody(domains, self, allInOne));
			} else if (req.method == "GET" and path == II_DERIVATION_ORIGIN_PATH) {
				respondCertified(ct, II_DERIVATION_ORIGIN_PATH, 200, "text/plain; charset=utf-8", iiDerivationOriginBody(self));
			} else if (req.method == "GET" and path.startsWith(#text(AppRecords.ICONS_PATH))) {
				switch (path.stripStart(#text(AppRecords.ICONS_PATH))) {
					case (?hash) switch (iconOf(hash)) {
						case (?icon) respondIcon(ct, hash, icon);
						case null notFound();
					};
					case null notFound();
				};
			} else {
				notFound();
			};
		};

		// --- certification -----------------------------------------------

		/// Recompute the hashes of every served asset — each is a pure
		/// function of the domain list, `self`, `allInOne` and `engineId` —
		/// and publish the tree's root as the canister's certified data.
		/// Call after any change to the domain or base-domain list or the
		/// engine id (and on install/upgrade).
		public func setCertifiedDomainData(ct : CertTree.Ops, domains : [Text], self : Principal, allInOne : Bool, engineId : ?Text) {
			ct.put([HTTP_ASSETS_LABEL, Text.encodeUtf8(ROOT_PATH)], assetHash(rootBody(engineId)));
			ct.put([HTTP_ASSETS_LABEL, Text.encodeUtf8(IC_DOMAINS_PATH)], assetHash(icDomainsBody(domains)));
			ct.put([HTTP_ASSETS_LABEL, Text.encodeUtf8(IC_ARCHITECTURE_PATH)], assetHash(icArchitectureBody(domains, self, allInOne)));
			ct.put([HTTP_ASSETS_LABEL, Text.encodeUtf8(II_DERIVATION_ORIGIN_PATH)], assetHash(iiDerivationOriginBody(self)));
			ct.setCertifiedData();
		};

		/// Certify the icon at `/icons/<hash>`. The caller publishes the
		/// tree's root (`setCertifiedDomainData` or `ct.setCertifiedData`).
		public func certifyIcon(ct : CertTree.Ops, hash : Text, icon : Types.AppIcon) {
			ct.put(iconTreePath(hash, icon), "");
		};

		/// Stop certifying the icon at `/icons/<hash>`; see `certifyIcon`.
		public func uncertifyIcon(ct : CertTree.Ops, hash : Text, icon : Types.AppIcon) {
			ct.delete(iconTreePath(hash, icon));
		};

		/// The headers an icon is served with, all of them certified.
		func iconHeaders(icon : Types.AppIcon) : [(Text, Text)] = [
			("content-type", icon.content_type),
			("cache-control", ICON_CACHE_CONTROL),
			("x-content-type-options", "nosniff"),
			("content-security-policy", ICON_CSP),
			(ICON_EXPRESSION_HEADER, ICON_EXPRESSION)
		];

		/// The v2 expression path of the icon `hash`: an exact match on
		/// `/icons/<hash>`.
		func iconExprPath(hash : Text) : [Text] = ["http_expr", "icons", hash, "<$>"];

		/// Where the icon sits in the certified tree (response verification
		/// v2): its expression path, the expression's hash, no request hash,
		/// then the hash of the response, its certified headers and status
		/// included.
		func iconTreePath(hash : Text, icon : Types.AppIcon) : [Blob] {
			let headers = List.empty<(Text, ReqData.V)>();
			for ((name, value) in iconHeaders(icon).values()) headers.add((name.toLower(), #string(value)));
			headers.add((":ic-cert-status", #nat(200)));
			let headersHash = ReqData.hash(headers.toArray());
			let responseHash = Sha256.fromBlob(#sha256, Array.concat(headersHash.toArray(), icon.sha256.toArray()).toBlob());
			let path = List.fromArray<Blob>(iconExprPath(hash).map(Text.encodeUtf8));
			path.add(Sha256.fromBlob(#sha256, Text.encodeUtf8(ICON_EXPRESSION)));
			path.add(("" : Blob));
			path.add(responseHash);
			path.toArray();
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
			# "      \"id\": " # Json.quote(id) # ",\n"
			# "      \"name\": \"engine-operator\",\n"
			# "      \"role\": \"the engine operator\",\n"
			# "      \"description\": " # Json.quote(description) # "\n"
			# "    }\n"
			# "  ]\n"
			# "}\n";
		};

		/// Build the `/.well-known/ii-derivation-origin` body.
		public func iiDerivationOriginBody(self : Principal) : Text = "https://" # Principal.toText(self) # ".icp.net\n";

		/// Build the `/` page: it refreshes at once to the engine's console
		/// page, or to the engine list while `engineId` is unknown. A page,
		/// not a 3xx: the gateway rejects redirects certified with v1.
		public func rootBody(engineId : ?Text) : Text {
			let target = switch (engineId) {
				case (?id) CONSOLE_ENGINES_URL # "/" # id;
				case null CONSOLE_ENGINES_URL;
			};
			// Escaped: the page is also served on the II derivation origin.
			let url = htmlEscape(target);
			"<!doctype html>\n"
			# "<meta charset=\"utf-8\">\n"
			# "<meta http-equiv=\"refresh\" content=\"0; url=" # url # "\">\n"
			# "<title>Open Cloud</title>\n"
			# "<a href=\"" # url # "\">" # url # "</a>\n";
		};

		// --- helpers -----------------------------------------------------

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

		/// A certified icon. Its path names its content, so it may be cached
		/// for good. `nosniff` and a sandbox keep it a picture: it is served
		/// on the origin agents sign in through.
		func respondIcon(ct : CertTree.Ops, hash : Text, icon : Types.AppIcon) : HttpTypes.Response {
			let witness = ct.encodeWitness(ct.reveal(iconTreePath(hash, icon)));
			{
				status_code = 200;
				headers = Array.concat(
					iconHeaders(icon),
					[
						("content-length", Nat.toText(icon.data.size())),
						(
							"ic-certificate",
							"certificate=:" # b64(systemCertificate()) # ":, tree=:" # b64(witness) # ":, expr_path=:" # b64(cborTexts(iconExprPath(hash))) # ":, version=2"
						)
					]
				);
				body = icon.data;
				streaming_strategy = null;
				upgrade = null;
			};
		};

		/// `texts` as a CBOR array of text strings, self-described.
		func cborTexts(texts : [Text]) : Blob {
			let out = List.fromArray<Nat8>([0xD9, 0xD9, 0xF7]);
			let head = func(major : Nat, n : Nat) {
				let m = major * 32;
				if (n < 24) {
					out.add((m + n).toNat8());
				} else if (n < 256) {
					out.add((m + 24).toNat8());
					out.add(n.toNat8());
				} else {
					out.add((m + 25).toNat8());
					out.add((n / 256).toNat8());
					out.add((n % 256).toNat8());
				};
			};
			head(4, texts.size());
			for (t in texts.values()) {
				let bytes = Text.encodeUtf8(t);
				head(3, bytes.size());
				for (b in bytes.values()) out.add(b);
			};
			out.toArray().toBlob();
		};

		/// Escape `t` for HTML text and quoted attributes.
		func htmlEscape(t : Text) : Text {
			var out = "";
			for (c in t.chars()) {
				out #= switch (c) {
					case ('&') "&amp;";
					case ('<') "&lt;";
					case ('>') "&gt;";
					case ('\"') "&quot;";
					case ('\'') "&#39;";
					case _ Char.toText(c);
				};
			};
			out;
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
			(
				"ic-certificate",
				"certificate=:" # b64(systemCertificate()) # ":, tree=:" # b64(encoded) # ":"
			);
		};

		/// The system certificate over the canister's certified data. Only a
		/// query call gets one.
		func systemCertificate() : Blob {
			switch (CertifiedData.getCertificate()) {
				case (?c) c;
				case null Text.encodeUtf8("getCertificate failed — call as a query");
			};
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
