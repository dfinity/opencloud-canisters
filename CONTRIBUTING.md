# Contributing

This repository is a copy. OpenCloud is developed in a private repository, and
each release that reaches mainnet is copied here as one commit. The next sync
replaces every file, so a change merged here would be lost. That is why pull
requests are not merged here.

You can still help:

- **Report a bug.** Open an
  [issue](https://github.com/dfinity/opencloud-canisters/issues/new/choose) with
  the release (from `release.json`), the canister, what you did and what
  happened. A fix lands in a later release and shows up here with it.
- **Report a rebuild that does not match.** If `scripts/verify.sh` gives you a
  different hash from `release.json`, open an issue with its output, your OS,
  and the versions `scripts/install-tools.sh` installed.
- **Suggest a change.** Describe it in a
  [suggestion](https://github.com/dfinity/opencloud-canisters/issues/new?template=suggestion.yml). A diff in the issue is welcome,
  and we apply it in the private repository.

**Security issues** do not go in issues. [SECURITY.md](SECURITY.md) says how to
report them privately.

By sending code in an issue, you agree to license it under the
[Apache License, Version 2.0](LICENSE), as the rest of this repository is.
