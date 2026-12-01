# Applications launch flow verification

Verified on Apple Silicon, macOS 27.2.1, with an unsigned packaged build and an isolated native AppKit harness using `ApplicationInstallPrompt.continueLaunch(bundle:applications:)`. The injected Applications URL lets the harness exercise installation without modifying the owner's existing installation.

- `swift test`: 56 tests, two existing fixture-dependent skips, no failures. After adding resolved-parent-symlink coverage, all six `ApplicationInstallationTests` passed.
- `sh scripts/bundle.sh arm64`: optimized app bundle and unsigned ZIP built successfully.
- Packaged app from an isolated subfolder of `/Applications`: Settings opened normally without an installation alert, using fixture settings with server startup disabled. Quit completed normally. The existing installation was preserved.
- Packaged app outside Applications: foreground native alert correctly identified the existing Switchboard installation. Escape dismissed the alert. No destination replacement occurred.
- Isolated native move flow: initial Return left the prompt open after correcting AppKit's layout-time default shortcut assignment; explicit Move installed the bundle and presented the success alert. Open Switchboard launched the exact installed fixture (confirmed by its launch marker). Escape on success ended the launch (`continue=false`).
- Isolated manual flow with unavailable destination: correct Finder instructions and Show in Finder action; launch ended (`continue=false`). The Finder selection itself could not be confirmed through the available UI tool.
- Isolated failed move: revoked write permission on the fixture destination after presenting the initial prompt. Move produced the failure alert, preserved the source, and Escape returned `continue=true`.
- Filesystem tests cover publication conflict, a destination created during installation, dangling destination symlinks, partial-copy cleanup/source preservation, direct/development launch gating, and resolved Applications paths. The exclusive rename refuses replacement at publication time.

Remaining acceptance checks: signed/notarized downloaded app with quarantine and App Translocation; read-only disk image and cross-volume source; VoiceOver announcements; full forward/reverse keyboard navigation and visible focus; light/dark visual inspection. Available native screenshots returned blank images, so accessibility-tree inspection establishes alert text/buttons but does not establish visual quality. Finder selection and launch-open failure fallback also need an interactive check.

The install operation copies into a private staging directory on the destination volume and publishes using `renamex_np(..., RENAME_EXCL)`. Only after publication does it attempt to trash the source. If trashing is unavailable (such as a read-only source), the installed copy is still usable and the original remains. The prompt applies to app bundles with Switchboard's identifier; unbundled SwiftPM runs skip it. Prompt dismissal is per launch and stores no preference.

## Release gate preparation

The hosted checks exposed a fixture dependency: the parent-symlink test previously assumed `/Applications/Switchboard.app` already existed. It now constructs a complete temporary Applications/bundle/symlink fixture and injects that Applications directory into the same location check. All six installation tests pass without depending on an installed Switchboard.

The unattended lifecycle smoke now places its disposable app under a unique `/Applications/Switchboard-Smoke-*` directory, preserving existing installations and cleaning up its own copy. This exercises the normal installed launch instead of waiting at the expected outside-Applications prompt. Local build and release-tool/configuration checks pass. The local lifecycle smoke reached Settings but blocked while macOS Security read the existing GitHub Keychain item; its exact test process was stopped without granting access or changing Keychain settings. The hosted checks must establish the full unattended lifecycle result in their clean runner environment before merge.
