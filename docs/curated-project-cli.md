# Curated project CLI qualification

**Development branch only.** This local integration does not implement a production-ready new
server API, issue credentials, migrate a customer, or activate curation. Before
release, agree the hosted URL and project credential issuance contracts and run
real end-to-end tests against the supporting service. Never substitute a legacy
organisation or CI publishing token for a project read credential.

## Local workflow

From a Dart or Flutter package, using the stable project ID and exact hosted URL
that OnePub supplies:

```text
onepub project link <project-id> --hosted-url <project-hosted-url>
onepub project status
onepub project token --hosted-url <project-hosted-url>
onepub run -- dart pub get
onepub run -- flutter pub get
onepub run -- fvm flutter pub get
```

`link` creates `onepub.project.json` in the closest package (even if run from a
subdirectory), containing only the format version, project ID and hosted URL.
Commit it if the repository is meant to share the link. Existing conflicting
links are not overwritten. Review the link against the trusted OnePub project
before entering its token. The URL is explicit, canonical, must end with the
stable project ID and use a trusted OnePub HTTPS hostname. Explicit local
loopback fixtures require `onepub --dev`. No route or ID is fabricated by the
CLI. A nested package with its own pubspec must have its own link; there is no
implicit parent-project inheritance.

## Compatibility and rollout

The proposed beta contract requires a credential-free HEAD request to the exact
validated hosted root to return HTTP 200 or 204 and precisely
`OnePub-Project-Protocol: v1`. The server must mark this response
`Cache-Control: no-store`. The CLI does not follow redirects, sends no token,
uses normal TLS verification and probes afresh before each link, token setup,
IDE setup or scoped run. The probe uses a direct connection and fails closed if
unavailable. The marker signals protocol compatibility only; it does not grant
access or establish entitlement. The server must validate all package requests.
A missing, malformed or unsupported marker or a failed connection leaves local
configuration unchanged and never falls back to an unfiltered registry.
`project status` is local only. Once an IDE is configured, it communicates
directly with the server, which must continue enforcing policy even after a
server downgrade or migration; the CLI cannot interpose on IDE requests.

Existing commands (login, logout, import, export, doctor, pub add, pub private
and global package commands) do not negotiate this capability, and normal Dart
commands in unlinked projects remain unchanged. This supports an additive
7.3.0 CLI release after Linux/Windows/macOS compatibility CI and independent
review, even before a compatible beta service is enabled. The curated commands
remain unavailable on older servers. Version 7.2.0 has not been changed yet;
a version-only release commit must be checked after qualification.
No feature rollout, migration, publication or production route change is
automatically implied by publishing a compatible CLI.

`token` delegates to Dart's existing `pub token add`, with exact URL confirmation.
The user enters a separately issued project token into Dart's prompt. In a
noninteractive test/job with a separately obtained project credential, use
`--env-var <VARIABLE>` to register the variable name instead of a token value;
never commit that value, print it, or pass it as a command argument. Use `--fvm`
if Dart must be invoked via FVM. Project-specific read OIDC issuance/refresh is
not implemented in this slice. Existing `onepub login trusted` remains a
publishing flow, not project read authentication.

`run` launches the given command without explicitly invoking a shell, overriding only that
process's `PUB_HOSTED_URL`. It preserves stdin/stdout/stderr and exit status and
does not change global OnePub settings, the caller's environment, SDK selection,
or the existing `PUB_CACHE`. Windows may execute `.bat`/`.cmd` through
its shell, so those launchers accept only simple unambiguous arguments; use
a native executable for arguments requiring quoting or special characters.
See the [Dart Process.start contract](https://api.dart.dev/dart-io/Process/start.html).
Dart partitions hosted caches by URL; the local
fixture tests check two projects sharing a cache but resolving different versions
and distinct archives for an otherwise identical package name/version.
The wrapper refuses absent, malformed, or overlapping credentials rather than
allow an ancestor/descendant token to match another route. The server still
validates every token, request and project's permissions. Wrapper and local
configuration are not a security boundary. Offline mode is refused by the
wrapper, but explicit hosted dependencies, overrides, lockfiles and cached
archives must also be checked by the project policy and CI. No build wrapper can
make an uncontrolled machine block all direct access to another repository.

## VS Code

With a usable exact Dart credential installed, run:

```text
onepub project vscode
```

This sets `dart.env.PUB_HOSTED_URL` in the package's `.vscode/settings.json`,
merging with existing JSON/JSONC while retaining existing comments, trailing
commas, unrelated settings and FVM's `dart.flutterSdkPath`. Conflicts, duplicate
keys, malformed files and symlinked destinations are rejected; resolve them
manually instead of letting the CLI clobber a different project. No credential
is written to the project or IDE settings. Reload VS Code after opening that
package as a **single-folder workspace in its own window**. The Dart Code
[`dart.env`](https://dartcode.org/docs/settings/#dartenv) setting applies to
extension-spawned processes and is window-scoped, so a multi-root workspace cannot
safely contain different repository policies. For an integrated terminal, use
`onepub run -- dart pub get` (or `fvm flutter pub get`). The IDE may launch tools
from other scopes; don't assume the settings configure every IDE terminal or
SDK process. Use separate windows for differently linked projects or nested
packages. Android Studio/IntelliJ automated configuration is intentionally not
provided: qualify a project-specific IDE launch mechanism first. No SDK or
machine-wide environment is patched.

## Change or remove a local link

Close the linked IDE window before changing policy context. Review and remove
only the project's `dart.env.PUB_HOSTED_URL` setting, preserving any other IDE
configuration, then remove/relink the non-secret `onepub.project.json` using the
new server-provided project ID and URL. An existing exact URL credential may be
needed by another clone of the same project; do not remove it automatically.
When no other clone uses it, Dart's `pub token remove <project-hosted-url>`
can remove the local entry. Server-side revocation is a separate administrative
operation. Removing local setup is not permission to build a curated project
against an uncontrolled public repository.

## Remaining release qualification

- Complete the actual server-side stable URL, authorisation, curation and
  human/CI project-credential issuance/renewal/revocation contract. The proposed HEAD protocol is fixture-only until the server contract is agreed. Build and metadata-only proposal contexts remain
  separate; proposal commands (including an isolated temporary cache and
  solver-to-request graph) need the real proposal API and are not yet included.
- Run old CLI vs new service, new CLI vs old service and new CLI vs new service;
  test existing customer login/trusted publishing, cold CI read authentication,
  real project isolation, lockfile/alternate-origin policy validation and
  entitlement/token expiry. Fail closed; no unfiltered registry fallback.
- Verify actual FVM and Flutter installed on Linux/Windows/macOS, VS Code Dart
  extension in separate windows and real IDE-triggered pub get; qualify nested
  packages, integrated terminals and Android Studio/IntelliJ. The local tests
  use real Dart and real compiled OnePub CLI plus a disposable FVM dispatcher
  stand-in (not a real Flutter or FVM installation).
- Cross-platform PR workflow runs local tests and analyzer only; it needs green
  results and review before merge. Publish only the backward-compatible CLI after its review and cross-platform
  CI; the new server contract and real beta lifecycle are separate release gates.
  The existing version and server remain unchanged by this branch.

## Local evidence

Linux / Dart 3.13.5: 71 selected fixture and contract tests passed, including
compiled CLI and real Dart resolution of concurrent distinct projects, URL-bound
credentials and shared-cache namespace isolation, FVM-dispatcher forwarding,
JSONC merge, symlink/conflict rejection, process errors and historic server
login/SSO/logout, import audit, doctor quota, token persistence and API contract
checks. The compiled CLI also passed an additional targeted rerun (5/5) with
the ordinary-project help/export/private/add workflow using only a disposable
local legacy server. The old CLI commands make no project capability probes or
project/IDE configuration changes; signed-in settings and credential bytes remain
unchanged by the exercised read-only legacy commands and package operations.
Missing, redirected, unsupported and downgraded project capabilities fail without
writing project files or registering any token, and without running the requested
child. Full repository `dart analyze`: no issues; changed Dart files pass format.
Hosted platform CI, actual IDE/FVM interoperability and the matching server
contract remain unqualified.
