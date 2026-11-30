---
name: release
description: Cut a release of this iOS repo the same way every time — an SPM package (a vX.Y.Z tag consumers pin) or an app (a TestFlight/App Store build) — reconcile the tracker, write the changelog, meet the gate, tag, publish the GitHub Release, mirror to LuxPM. Follow it end to end; never skip a step.
---

<!-- luxios:release-skill asset v5 - DO NOT edit this marker line; it is how luxios's wiring check knows your copy is current. Re-install with `bash $LUXIOS/scripts/install.sh`. -->

# iOS release ritual

The one runnable checklist for cutting a release of THIS repo. Installed from luxios (`bash $LUXIOS/scripts/install.sh`); re-install, never hand-edit. The rationale for each step lives in `$LUXIOS/docs/fleet/FLEET-RELEASE-PROCESS.md`; this is the iOS steps. Do them in order.

**In an app nested in a luxarch-guarded repo** (one with a `.luxarch.toml` at its root), this ritual is installed as `/release-ios`, beside the root's own `/release`. The repo has one version, one changelog and one set of tags, so its `VERSION`, `CHANGELOG.md` entry, tag, GitHub Release, sync receipt and LuxPM release are the root `/release`'s, done once for the whole repo. This ritual is the app's part of that release, run before the root `/release` pushes:

- from the app's directory, `make version V=<the root VERSION being cut>`, which writes the app target's `MARKETING_VERSION` (the build number comes from `BUILD_NUMBER` at build time);
- step 6, from the app's directory (`make ios-check`);
- step 9, the app build;
- step 10, the disclosure check.

The other steps are the root `/release`'s.

## Non-negotiables

- **Commit and tag as the fleet identity** (global git config: name `luxardolabs`, the GitHub noreply email). Never `-c user.email=…`. **No AI attribution** in any message.
- **The git tag is `vX.Y.Z`**, annotated (`git tag -a`). Everything else is bare: the `VERSION` file, `MARKETING_VERSION`, the LuxPM release.
- **`VERSION` at the repo root is the version source of truth.**
  - A **package** uses SemVer: SwiftPM resolves `from:` and `exact:` against tags, so MAJOR breaks the public API, MINOR adds to it, PATCH fixes.
  - An **app** declares `VERSION_SCHEME` in its Makefile, and its `MARKETING_VERSION` matches `VERSION`:
    - `calver`, the fleet's `YYYY.0M.MICRO`, for a new app, or one whose live App Store version is below this month's CalVer;
    - `monotonic`, `N.N.N` rising by one, for an app already live above CalVer. App Store Connect accepts only a marketing version greater than the live one, comparing each component as a number, so an app live at `4321.0.2` can never ship `2026.10.0`.
  - The build number (`CURRENT_PROJECT_VERSION`) goes up on every upload within a marketing version, per the declared `BUILD_NUMBER`: `commit-count`, or `datestamp` for an app whose existing builds are datestamps (a commit count would go backwards under them).
  - luxios installs the tooling into the app's `scripts/` (`version.sh`, `_version.sh`, `device-install.sh`, `release.sh`), driven by `make version`, `make ios-install` and `make ios-release` (`$LUXIOS/docs/FLEET-IOS-STANDARD.md`, app versioning).
- **Released tags are immutable.** Never move or delete one; cut the next version.
- **Publishing is the owner's call, and it is checked before it happens.** Pushing the tag, the GitHub Release, and an App Store submission all publish outward and cannot be taken back. Ask before the first push of a repo and before any push of a public one, and run the disclosure check (step 10) first: permission to publish is not a check of what is published.

## Steps — do every one, in order

1. **Preconditions.** Clean working tree, on the release branch, `git tag -l "v$(cat VERSION)"` prints the previous release (an unreleased version is never bumped past).
1. **Decide the version** per the rule above, and record the previous tag.
   - **Package:** bump `VERSION`.
   - **App:** `make version` prints `VERSION`, the app target's `MARKETING_VERSION`, the last released tag and the `next` version `VERSION_SCHEME` derives. Confirm that version is above the one live in App Store Connect: the last tag stands in for it only if every upload was tagged. Then `make version V=<it>`. It writes `VERSION` and `MARKETING_VERSION` together, and refuses a version that is not greater, per component as a number, than `VERSION` and the last released tag.
1. **Gather the window.** `git fetch --tags`, then `git log --no-merges <last-tag>..HEAD --pretty=format:'%h %s'` and `git diff --stat <last-tag>..HEAD`. Note the issue IDs, public API changes (a package), wire-contract changes, and new permissions or entitlements (an app).
1. **Reconcile the tracker (LuxPM).** `luxpm_list_issues` for open issues; close the ones that shipped in this window (`luxpm_update_issue state=done` + a `close_summary`), leave the rest open, and check every commit's issue ID resolves to a closed issue.
1. **Write the changelog now, from the complete window.** A `## X.Y.Z — <one line>` entry at the top of `CHANGELOG.md`: what changed for whoever consumes this (an app's users or a package's adopting apps), breaking changes first, and the steps an adopter must take. For an app, also the App Store "What's New" text, written to the user.
1. **Meet the gate.** `make ios-check` green, or every remaining red escalated (an open issue), approved by the owner to ship red, and listed under `## Known reds` in the entry. An unexamined red blocks the release.
1. **Commit** the bump and the changelog together.
1. **Tag:** `git tag -a "v$(cat VERSION)" -m "v$(cat VERSION)"`.
1. **Ship the artifact. Do not skip this step.**
   - **Package:** the tag IS the artifact; SwiftPM consumers resolve it. Confirm it from a scratch consumer, e.g. `swift package resolve` with `.package(url: …, exact: "X.Y.Z")`.
   - **App:** first `make version`: `MARKETING_VERSION` equals `VERSION`, and `VERSION` is above the previous tag you recorded in step 2. Then `make ios-release`. It archives with `VERSION` and the build number, signs with the Apple ID signed into Xcode (cloud signing, never an App Store Connect API key), and uploads. It refuses before archiving when `MARKETING_VERSION` differs from `VERSION` or a released tag is above it, and before uploading when the archived app reports another version or build. Confirm the build appears in App Store Connect with this version and its build number.
1. **Disclosure check, before anything leaves the machine.** `python3 "$LUXIOS/scripts/privacy.py" disclose --remote origin` scans every commit the remote does not have: patches, commit messages, and author and committer identities. It looks for the fleet's private identifiers (the org denylist) and for AI attribution, and it stops red on any hit. Use `--all` when the push replaces the remote's history (a force-push over a public repo), since every commit then becomes public. Also confirm `python3 "$LUXIOS/scripts/privacy.py" tracked-denylist` prints nothing. A hit is fixed by rewriting the history, never by waiving it. luxios's pre-push hook runs the same scan for a repo declared public, but run it here, where the release can still stop. In a nested app the pre-push hook is luxlint's and does not run it, so this step is the scan.
1. **Push** the commit and the tag (`git push && git push origin "v$(cat VERSION)"`), once the owner has cleared pushing this repo.
1. **Publish the GitHub Release.** `gh release create "v$(cat VERSION)" --title "$(cat VERSION)" --notes-file <this version's CHANGELOG section>`, then confirm it with `gh release view`. A tag is not a Release; skipping this leaves `/releases` empty.
1. **Re-issue the LuxPM sync receipt** (`luxpm_issue_sync_receipt`), written verbatim to `.luxpm-receipt`, then commit and push it. If it says `last_known_commit: none`, drain the commits with `luxpm_link_commits` (each with its `committed_at`) and re-issue.
1. **Close the issues this release fixes** with a `close_summary`. A comment is not a close.
1. **Mirror to LuxPM:** `luxpm_create_release(project=<this repo's project code>, version="X.Y.Z", status="released", release_date=<today>, changelog_md=<the entry>)`.

## Done when

`VERSION` is bumped and the changelog entry is written from the full window. The gate is met, and the disclosure check is clean on everything published. The annotated `vX.Y.Z` tag is pushed. The artifact exists: the tag resolves for a package, and the build is in App Store Connect for an app. The GitHub Release exists, and LuxPM mirrors it with every shipped issue closed. A tag with no artifact or no Release is not a release.
