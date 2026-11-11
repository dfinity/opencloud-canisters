/// Migration 29 — new operators' platform admin is a setting of its own.
///
/// `operatorWasm` held the uploaded wasm together with its uploader, who
/// became the platform admin and second controller of every operator
/// installed from it. It now holds the wasm alone, and
/// `operatorPlatformAdmin` names that admin (`setOperatorPlatformAdmin`), so
/// a release's deploy can upload the wasm without taking the operators over
/// from the backend that drives them. The uploader in place stays their
/// admin; with no wasm uploaded there is none.
///
/// The input shape is the one `OperatorInstall` wrote; this step spells both
/// out so it keeps type-checking against what it reads and writes.

module {
	public func migration(old : { var operatorWasm : ?{ wasm : Blob; platform_admin : Principal } }) : {
		var operatorWasm : ?Blob;
		var operatorPlatformAdmin : ?Principal;
	} {
		switch (old.operatorWasm) {
			case (?uploaded) {
				{ var operatorWasm = ?uploaded.wasm; var operatorPlatformAdmin = ?uploaded.platform_admin };
			};
			case null { { var operatorWasm = null; var operatorPlatformAdmin = null } };
		};
	};
};
