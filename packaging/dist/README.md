# Desktop distribution

These sources package Agent Garrett 1.1.80. The Microsoft Store package has its own version and identity. Keep its existing Store identity when publishing an update. Store submissions are separate from the desktop and Linux release.

## Automatic stable releases

Push the reviewed source to main and create its stable `vMAJOR.MINOR.PATCH` tag as the repository owner. The tag must match the versions in `src/main.zig` and `build.zig.zon`. Leave the previous distribution pins in place for the builder. Release-specific copy can go in `packaging/dist/notes/VERSION.md`. Complete the documentation and product review before tagging. This is the release signal. The signing host handles the installers, signed repositories and website.

The local release task checks at sign-in and every ten minutes while the release account is signed in. It requires network access, the provisioned Windows and Ubuntu build tools, GitHub and Cloudflare access, and the existing protected signing key. The next check picks up a tag created while the host was offline. A build can take considerably longer than ten minutes. Only one run can publish at a time.

The runner requires a stable tag and confirmation from the owner’s tag or release activity. If the creation event is missing, it checks that the owner is the only writer and pushed or merged that exact revision to main. An owner-created draft for the same stable tag can confirm a release when those events have expired. Pull requests, untagged changes and previews cannot start a release. Wait for the verified distribution commit on main before tagging the next version.

1. The installed runner checks the owner, tag revision, ancestry and preceding release receipts. It uses separate checkouts for the desktop, Linux, Scoop and Homebrew repositories. It writes no private runner configuration or signing material to the checkout.
2. The host builds the desktop, updater and server files, Windows Setup, Chocolatey, the universal Mac app and both Linux architectures. It checks the native package contents and the Flatpak catalog before signing. The tag stays on the source commit.
3. The builder updates both Linux archive pins, signs the installer list, then signs the full list including the first signature. The publisher verifies both signatures against the pinned key and checks every hash, platform list and required filename. An interrupted upload can add missing files. A changed file, unexpected uploader or moved tag stops publication.
4. Both GitHub drafts must match the verified inputs before promotion. The publisher downloads every public desktop asset again before changing Linux traffic. It checks the signed APT metadata and both DEBs, the RPM and Arch feeds, the Flatpak catalog and all public feed bytes. It restores the previous Linux deployment if live verification fails while it still owns traffic.
5. After verification the publisher advances the Linux, Scoop and Homebrew branches, then the desktop download page. The next scheduled checks compare both latest releases with the local receipts and validate the signed APT index and both package digests again.

Use the release host's task result and local status file to diagnose a delayed release. The last approved package feed remains available when a build fails. Keep the same tag and reviewed input directory for retries. Never overwrite an existing asset, skip verification or move a published tag. Store certification, notarization and third-party catalog review have their own processes.

The public release logic is in `automatic.py`, `release_plan.py`, `release_assets.py`, `publish.py` and `linux_feeds.py`. The private build adapter and scheduled launcher are installed on the signing host. Changes to release tooling take effect after a reviewed local installation. Run `python -B -m unittest test_automatic test_publish test_mac_signing` from this directory. Use `node packaging/dist/test-copy.cjs --live` from the project root to check copy controls with Chrome and Playwright Core.

## Publish a prepared release

For recovery of a prepared release, run the checked-in publisher from the matching release checkout after building, testing, signing and uploading both tagged drafts. It reads the version from `linux.json` and checks it against `inputs.json`. The release computer uses Git, the authenticated GitHub CLI, Python 3.11+, Wrangler 4 and Linux or Ubuntu under WSL. GitHub Actions is offline.

```powershell
python packaging/dist/publish.py --ship "$env:SHIP" --dry-run
python packaging/dist/publish.py --ship "$env:SHIP" --publish
```

The second command handles both GitHub releases, the Cloudflare deployment and all four package clients. Publishing directly on GitHub bypasses these checks. A dry run checks the drafts, local packages, signatures, catalogs and Wrangler configuration without publishing. Use `--verify-live` to repeat the public checks without promoting a draft or changing traffic.

The release computer's `SHIP/tools/publish.py` template delegates to this publisher. For a checkout created before the publisher was added, run `python "$env:LOCALAPPDATA\AgentGarrett-Releases\publisher\publish.py" --ship "$env:SHIP" --publish` from that checkout. The installed copy uses the checkout's own manifests.

The release directory needs the existing build outputs and review records.

- `assets/` contains the signed desktop checksum list and its detached signature, both DEBs, both RPMs and both Arch packages. `stage/` holds the signed Flatpak repository tar and detached signature.
- `linux-repo/`, `scoop-repo/` and `brew-repo/` are the prepared companion checkouts. The Linux tag must contain the signed indexes, package manifests, public key, `stage-feeds.py` and `wrangler.jsonc`. Keep the signing key outside all checkouts and release directories.
- `evidence/` contains `publish.txt` (the desktop release commit), `expected.json`, `draft-verified.json`, `linux-verified.json` and `companion-{linux,scoop,brew}.json`. These are the verified upload records and the approved heads and parents from release preparation. Keep them for retries.
- Install Docker, Git, Python 3.11+, GnuPG, rpmkeys, Flatpak and OSTree in the Linux environment. The publisher uses isolated Flatpak directories and disposable Debian, Fedora and Arch containers. It can pull the three pinned client images if missing. The clients download packages without installing them on the host.
- Wrangler uses its normal login. Set `WRANGLER_CLI` for a nonstandard executable and `GARRETT_LINUX_TOOLS` for the existing Linux packaging tool prefix. On Windows, `%LOCALAPPDATA%\AgentGarrett-Releases\release-tools.json` can supply `wrangler`, `wsl` and `linux_tools` as local path and distribution defaults. Never store credentials there.

### What happens during publication

1. Verify both GitHub tags and release manifests. Stage a clean copy of the signed Linux revision, check the signed indexes against the package digests, and install both Flatpak architectures without runtime dependencies in a temporary profile.
2. Save the current Cloudflare deployment. Upload any changed assets as an inactive version of `agent-garrett-linux`. Promote both reviewed GitHub drafts and confirm that both are latest before activating that specific version. A rerun with matching indexes goes straight to live verification.
3. Wait for three consecutive matches across the public indexes, signatures and Flatpak references. The first check starts after 30 seconds. A stale response restarts the count, with up to eleven checks separated by 15 seconds. Compare every published HTTPS asset against the signed inputs. Verify both architectures with APT, DNF, pacman and Flatpak, including both software center catalogs and the exact app commits. Only after these checks pass does the publisher advance the main branches. The existing stable hostname and any separate version-specific archive routes stay attached.
4. If a new deployment fails verification, restore the previous Worker version while the candidate still owns traffic and exit with a failure. A different concurrent deployment is left alone. Review `logs/feed-*.log` and `evidence/feed-*.json`. Fix the cause, then rerun the same publish command. Already published tags and assets remain available.

For an independent check, run `python packaging/dist/test_publish.py`. It simulates failures, retries and racing deployments without contacting either service. The full live check uses the signed release directory and the public [Linux repositories](https://linux.garrettstimpson.ca/).

## What to update

1. Verify the desktop tag, Neuron revision and licenses. Update the version, archive and payload digests in `inputs.json` and `linux.json`. For local packaging, the Linux manifest records the source commit and leaves the remote run ID null. The desktop and Neuron files are verified separately.
2. Run the local native builds for Linux x86-64 and ARM64 and Windows ARM64. Build each architecture with the matching helper. For managed distributions, omit the portable updater marker and all local data. Keep the Windows Setup AppId unchanged.
3. Stage only verified public ZIP components with `stage.py`. Verify the Windows and Mac installers with Inno Setup, both Mac architectures and the universal launcher. Sign and notarize externally before describing any build as verified by Apple. The standalone Windows builds use a different layout from the Store product.
4. Build Linux formats with `python3 packaging/dist/linux.py ARCH ARCHIVE RUNTIME OUTPUT`. Pass the native bundle, matching AppImage Type 2 runtime and a new output directory. The builder uses dpkg-deb, rpmbuild, bsdtar, readelf, zstd and mksquashfs. It checks architecture, ABI and input hashes. Build the Flatpak catalog from the matching staged tarballs before publication.
5. Update URLs, versions and hashes in the package templates, the Scoop manifest and the Homebrew formula and cask. Keep the corresponding public tap and bucket in sync after the install tests pass. Nix uses a filesystem environment to preserve the original ELF layout. Arch metadata comes from `makepkg --printsrcinfo`.
6. Add new files to a release without replacing a previously published digest. Verify the server-side SHA-256 values before linking to the files in the release notes and download page. Keep the desktop and script checksum files in sync.
7. Run the local package checks and verify published downloads. The migration test uses a disposable profile initialized by the pinned 1.1.43 executable on Windows x64, Linux x64 and both Mac architectures. It checks explicit profile selection, the portable default location, a subsequent restart and database integrity. The Linux tests check all five native formats on each CPU and try concurrent DEB and AppImage launches. UI, store certification, real accounts and live user histories require separate checks.
8. Update the pinned Linux tarball hashes in `scripts/install.sh` with the desktop tag. Keep those builds free of the portable updater marker. Test the user installers on both Linux CPUs with glibc 2.35 and 2.39. Test the staged installers before promotion. The website redirects to `install.sh` and `install.ps1` on the latest release. Include both in the signed checksum list. After publishing, fetch and compare the public scripts with the reviewed source and exercise the original installer upgrade path, application launchers, Windows registration and profile retention.

## Signed Linux updates

Build and sign the RPMs, APT metadata, RPM metadata, pacman databases and Flatpak catalog locally. Verify both architectures before uploading the two draft releases. Keep the Linux signing key fingerprint at `E6A2 1C1C F0EB AA4E 35ED 1F69 12B6 DBA0 30A6 9177`. The [repository preparation guide](https://github.com/gary23w/agent-garrett-linux#releasing) covers the signed build inputs. Use the publisher above for normal releases.

## Test switching installers

Flatpak builds include AppStream metadata and two icon sizes. Update the version and date in the MetaInfo file at release time. Keep the app ID and data directory stable. Check that both signed repository commits descend from the previous release. Verify each CPU’s catalog in Flatpak search before announcing the update. The public Flatpak test uses an isolated catalog client so that a previously installed copy cannot hide missing metadata.

After publishing, check the live tap and bucket against the reviewed manifests, verify the companion download and test each pair on fresh x64 and ARM64 systems.

* Homebrew shares the default profile with the Mac app or Linux AppImage. The desktop cask must reinstall and remove cleanly while the formula and profile survive. Each copy must decline to start a second server on that profile while the other remains healthy. Both must be able to reopen the saved database once the other closes.
* Windows Setup and Scoop each use their own profile and can run on separate test ports. Point both at one synthetic profile to check writer exclusion, repair and remove Setup, then reinstall Scoop and check for saved data.

All server tests bind to loopback and use temporary data. The tests only check local startup, state and database integrity. They do not sign in or make billable AI calls.

## AM catalog tests

The AM tests fetch each published AppImage recipe and verify the recipe and selected download before execution in an empty container. Review upstream changes before updating the recipe digests. The tests cover the catalog script, launcher, update check and removal. They do not run the interactive package manager.

## Snap Store candidates

Build native amd64 and arm64 snaps. Verify strict confinement, the app version, loopback health, isolated state and removal on fresh Ubuntu test systems using `snap try` on the extracted package. Publish the verified binaries separately from a registered publisher account.

## Local verification

Check the download page from the repository root. Use the tag from `inputs.json` for the signed packages. The `--live` check compares `build.zig.zon` and `inputs.json` with the latest desktop and Linux releases on GitHub.

```sh
gh api repos/gary23w/agent-garrett/releases/tags/v1.1.80 | python3 packaging/dist/check-links.py --live
```

For recovery of a historical portable-only release, explain the gap in `portable-notice`. Keep the installer links, script commands and MeshTor version on the verified package release. Remove the notice when the two versions match. For new releases, assemble all platforms before promotion. Sign the installer list first and the complete SHA256SUMS.txt last. Update both checksum lists and their signature hashes in the link checker. Run the live check after upload to compare each public checksum to the corresponding GitHub file.

Use only disposable runners for jobs that install or remove system packages. Keep real profiles and signing credentials out of build archives, reports and test fixtures.
