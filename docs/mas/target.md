# Mac App Store (MAS) target — `SOSMacMAS`

The `SOSMacMAS` scheme builds a sandboxed Mac App Store variant of the app from
the same `App/` sources. The Developer ID / DMG build (`SOSMac` scheme,
embedded `PrivilegedHelper`, ad-hoc "Sign to Run Locally" + hardened runtime)
is unchanged: same scheme, same signing, same helper embedding, same behavior.

## What changes in MAS

| Feature | Dev (DMG) build | MAS build |
|---|---|---|
| App Sandbox | off | on (`SOSMacMAS.entitlements`) |
| User-selected folders | not needed (full disk access via user grant of the home dir at first scan) | NSOpenPanel grants + security-scoped bookmarks (`MASAccessStore`) |
| Junk & Cache (user rules) | `~`-rooted allowlist | same 3 user rules rooted at the granted home (`JunkRule.sandboxAllowlist`) |
| Junk — System Caches (`/Library/Caches`) | PrivilegedHelper `trashSystemPath` | dropped (rule absent) |
| Smart Care | home-rooted junk + duplicates | same, gated on the home grant |
| Duplicate Finder | `NSHomeDirectory()` root | granted home root |
| Space Lens | NSOpenPanel, no persistence | NSOpenPanel + app-scope bookmark (persists across launches) |
| Uninstaller / Updater | `/Applications` + `~/Applications` | granted Applications folder (plus `~/Applications` under the granted home) |
| Protection | 6 locations incl. `/Library/Launch*`; known-signature copy | 4 user-domain locations rooted at the granted home (`ProtectionLocation.sandboxAllowlist`); copy says "Known-threat hash check" |
| Performance — Free RAM / Flush DNS | PrivilegedHelper | hidden (no helper in MAS) |
| Performance — launch agents list | reads `/Library/Launch*` | hidden (not readable in sandbox) |
| Performance — Open at login (SMAppService.mainApp), menu bar widget | works | works (helper is embedded with its own sandbox entitlement) |
| Cloud Cleanup | OAuth provider flows | hidden from sidebar + Dashboard (out of scope for v1 MAS) |
| Privacy manifest | not bundled | `App/Resources/PrivacyInfo.xcprivacy` (required-reason APIs below) |
| Category / export compliance | — | `public.app-category.utilities`, `ITSAppUsesNonExemptEncryption = NO` |

Gating is compile-time in the app layer only (`SWIFT_ACTIVE_COMPILATION_CONDITIONS = MAS_BUILD`);
CleanCore compiles identically for both targets — sandbox scan roots are runtime-injected.

## YARA rules and signature updates

MAS build ships without YARA rules; ruleset selection is a follow-up.
Protection in the MAS build detects against the built-in known-threat hash
baseline only (`SignatureDatabase.bundledBaseline` has `yaraRuleSources: []`
and no `.yar` file exists in the repo), and the UI copy says exactly that:
"Known-threat hash check" / "built-in list of known threat hashes" — never
malware-signature scanning or signature-database updates (guideline 2.3.1).
`SignatureUpdateChecker` (the networked update path) has no call site in the
app, and `SOSMacMASTests/SignatureUpdatePolicyTests.swift` fails the MAS build
if any App source ever references it — rule and signature updates arrive with
app updates, avoiding the guideline 2.5.2 gray zone. The DMG build keeps the
known-signature wording and the future update path.

When ruleset selection lands as a follow-up, it must only accept rules whose
license permits commercial use and redistribution inside a paid app, and
YARA-Forge sources must be filtered individually: some of its rule sources
are non-commercial and cannot ship.

## Entitlements (MAS)

- `com.apple.security.app-sandbox` = true
- `com.apple.security.files.user-selected.read-write` = true
- `com.apple.security.files.bookmarks.app-scope` = true
- `com.apple.security.network.client` = true — the Updater's appcast checks
  (URLSession, read-only) are the only network use once Cloud Cleanup is
  hidden; without it every check silently fails.

The embedded `MenuBarHelperMAS.app` carries its own `app-sandbox` entitlement:
it is launched standalone (NSWorkspace), so it must not use the `inherit`
entitlement that only directly-spawned child processes can use.

## Privacy manifest (required-reason APIs)

| API category | Reasons | Where used |
|---|---|---|
| FileTimestamp | C617.1, 3B52.1, DDA9.1 | FTS walker reads mtime/atime for severity + review; user-granted folders (3B52.1) and display to the person (DDA9.1) |
| DiskSpace | 85F4.1 | sidebar footer / metrics display |
| UserDefaults | CA92.1 | bookmark store (app-private keys only) |
| SystemBootTime | 35F9.1 | Performance uptime ("running since") |

No tracking, no tracking domains, no collected data types.

## Static libraries

The YARA stack is vendored in `Packages/CleanCore/Vendor/` (see
`Vendor/README.md`): arm64-only archives of yara 4.6.0 (BSD-3-Clause),
openssl@4 4.1.0 (Apache-2.0), libmagic 5.48 (BSD-2-Clause), jansson 2.15.1
(MIT). This makes CI and the MAS build hermetic — no `/opt/homebrew` prefix,
no separately-signed dylibs (the library-validation crash class), permissive
licenses. YARA rules ship in the bundle as before.

## Export

Two export paths, same `SOSMacMAS` scheme:

- **CI — `.github/workflows/mas-release.yml`** (tag `v*` push and
  `workflow_dispatch`): manual signing with the `mas-release` GitHub
  environment. It imports the Apple Distribution and Mac Installer p12s
  into a temporary keychain, installs the **"SOSMac MAS"** provisioning
  profile, archives `SOSMacMAS` (Release; `CURRENT_PROJECT_VERSION` = commit
  count) and exports the `.pkg` with `Scripts/ExportOptions-MAS-CI.plist`
  (`signingStyle=manual`, profile "SOSMac MAS"). The plist pins both
  manual-signing identities: `signingCertificate` = Apple Distribution
  (the app) and `installerSigningCertificate` = "3rd Party Mac Developer
  Installer: Doan Duy Phuong (K2TYLYAWMK)" (the `.pkg`, via productbuild).
  The installer key is required — without it the app-store-connect engine
  tries to code-sign the app itself with the Mac Installer identity, which
  cannot sign code, and profile qualification fails. The workflow uploads
  `.pkg` + dSYMs as GitHub artifacts and stops there — it never uploads to
  App Store Connect and holds no ASC API key; Store Ops downloads the
  artifact and uploads with `asc` from the trusted machine.
- **Local — `Scripts/ExportOptions-MAS.plist`** (`signingStyle=automatic`)
  stays for Xcode-based local exports.

Secrets (environment `mas-release`):
`MAS_CERTIFICATE_APPLE_DISTRIBUTION` + `MAS_CERTIFICATE_APPLE_DISTRIBUTION_PASSWORD`
(p12, base64 + password), `MAS_CERTIFICATE_MAC_INSTALLER` +
`MAS_CERTIFICATE_MAC_INSTALLER_PASSWORD` (p12, base64 + password),
`MAS_PROVISIONING_PROFILE` (profile, base64) and `MAS_KEYCHAIN_PASSWORD`
(temp keychain). No ASC API key belongs here.

`Scripts/mas-secrets.sh [profile.mobileprovision]` sets all of them in one
run. The login-keychain export of the Apple Distribution identity triggers
keychain access prompts only Phương may approve, so the script must be run
interactively by Phương (an agent never clicks that dialog). Because
`security export` cannot select a single identity, the script exports all
identities into a temporary p12, extracts only the 18/06/2027 Apple
Distribution identity (serial 1149A6CA…), builds the Mac Installer p12
from the CSR files in `../certs/mac-installer/`, pipes the values into
`gh secret set`, and deletes every temporary file. The extraction logic
(cert picked by serial, key matched by public-key fingerprint) is tested.

`MenuBarHelperMAS` embeds with `ditto` and `SKIP_INSTALL=YES` (same fix as
the Developer ID helper) so the archive stays single-product and
`-exportArchive` accepts it.

## What Phương must do on App Store Connect / Apple Developer

1. Create the app record (`com.nextlabs.sosmac`), category Utilities.
2. Apple Distribution + Mac Installer Distribution certificates; a Mac App
   Store provisioning profile for the bundle id.
3. Privacy nutrition label (matches `PrivacyInfo.xcprivacy`: no collection).
4. Export compliance: answer the ASC questionnaire consistently with
   `ITSAppUsesNonExemptEncryption = NO` — the app only hashes (SHA-256/MD5 via
   the vendored libcrypto) and verifies Ed25519 signatures for malware
   detection; it never encrypts user data.
5. Screenshots from the MAS build, not the DMG build.
6. Sign the Paid Applications agreement, tax + banking before IAP/submit.
