# Installomator Tracker

Automated, historical version/download-URL tracking for every [Installomator](https://github.com/Installomator/Installomator) label.

[Installomator](https://github.com/Installomator/Installomator) is a shell-based tool that resolves the current download URL and version for ~1,163 macOS applications, then installs whichever one you tell it to. It always resolves to *whatever is current right now* - it has no memory of what a given version's download URL used to be.

This repo runs that resolution logic for every label, every 1 hour, and keeps a running history: for each label, every version ever seen, with the download URL and metadata that were live for that version at the time it was discovered. The result is a queryable archive you can use to answer "what was the download URL for version X of label Y?" - something Installomator itself was never designed to answer.

## How it works

A scheduled GitHub Actions workflow ([.github/workflows/track-labels.yml](.github/workflows/track-labels.yml)) runs on a self-hosted macOS runner every 1 hour (00:00, 01:00, ... 23:00 UTC, plus on-demand via `workflow_dispatch`) and does four things in order, committing after each step that writes files:

1. **Sync labels from upstream** ([sync_labels.sh](sync_labels.sh)) - pulls the current [`fragments/labels`](https://github.com/Installomator/Installomator/tree/main/fragments/labels) directory from Installomator's `main` branch via a shallow sparse-checkout clone, and mirrors it into [`Labels/`](Labels/): new labels are added, changed labels are updated, and labels removed upstream are deleted locally. A removed label's version history is moved from `TrackedLabelDetails/` to [`DisabledLabelDetails/`](DisabledLabelDetails/) rather than deleted, and moved back if the label later returns upstream.
2. **Track open label PRs** ([track_label_prs.sh](track_label_prs.sh)) - looks at every [open pull request](https://github.com/Installomator/Installomator/pulls) on Installomator, finds the ones that change a file in `fragments/labels/` (including disabling a label by moving it to `fragments/disabled/`), and writes [`LabelPRs/<label>.json`](LabelPRs/) for each label they touch, plus a [`label_prs.csv`](label_prs.csv) summary (see [Open label PRs](#open-label-prs)).
3. **Run the label tracker** ([update_tracked_labels.sh](update_tracked_labels.sh)) - resolves every label in `Labels/` (via [process_label.sh](process_label.sh), a trimmed-down harness that evaluates a single label fragment the same way Installomator itself does) and records any newly-discovered version into [`TrackedLabelDetails/<label>.json`](TrackedLabelDetails/), then rewrites the [`label_status.csv`](label_status.csv) and [`label_status.json`](label_status.json) snapshots.
4. Commits whatever changed in `Labels/`, `DisabledLabelDetails/`, `LabelPRs/`, `label_prs.csv`, `TrackedLabelDetails/`, `failed_labels.json`, `label_status.csv` and `label_status.json` back to this repo.

### Open label PRs

[`LabelPRs/<label>.json`](LabelPRs/) has one file per label that at least one open upstream PR adds, modifies, deletes, or disables. It lists every open PR touching that label, with the PR's title, URL and author, its draft state, `reviewDecision` (`APPROVED`, `CHANGES_REQUESTED`, `REVIEW_REQUIRED`), each reviewer's latest review, requested reviewers, mergeability, the CI checks state, and what the PR does to that label file (`labelChange`). `labelChange.changeType` is GitHub's (`ADDED`, `MODIFIED`, `DELETED`, `RENAMED`), except that moving a label from `fragments/labels/` to `fragments/disabled/` is recorded as `DISABLED` under the label's name, and the reverse move as `ENABLED`. For renames, `labelChange` also has `path` and `previousPath`. `labelsInPR` lists every label the same PR touches. Like `label_status.csv`, it's a current snapshot: a file is rewritten when its PRs change and deleted once no open PR touches that label (merged, closed, or the file was dropped from the PR). Nothing in it is a fetch timestamp, so a file only changes when its PR data actually changes.

A PR that touches several labels appears in each of those labels' files, so `LabelPRs/magicbullet.json` and `LabelPRs/vfx.json` both list a PR that changes both labels.

[`label_prs.csv`](label_prs.csv) is the same data flattened to one row per label/PR pair (so a PR touching two labels gets two rows): `label`, `prNumber`, `title`, `author`, `isDraft`, `reviewDecision`, `reviewers` (each reviewer's latest review, as `login:STATE`), `requestedReviewers`, `mergeable`, `checksState`, `changeType`, `labelsInPR`, `createdAt`, `updatedAt` and `url`. Multi-value columns are space-separated.

### Status snapshot

[`label_status.csv`](label_status.csv) has one row per label with its `label`, `name`, `appName`, its current `appNewVersion`, and the `timeStamp` when that version was first seen. The `status` column says `success` for labels that resolve, or gives the [`failed_labels.json`](failed_labels.json) reason for those that don't. A failing label still shows its last tracked version if it ever resolved; if it never did, `name`/`appName` come from the label file when they're set there as plain strings. It's a current snapshot, rewritten in place on every run, with no history kept (git history aside).

[`label_status.json`](label_status.json) is the same snapshot as JSON: `{"schemaVersion": 2, "generatedAt": "<ISO 8601>", "labelsSHA256": "<hex>", "labels": [...]}`, one object per label. `generatedAt` is when the run that wrote it finished, so a client can tell when the tracker has stopped updating.

`labelsSHA256` fingerprints the whole label set as of that run, which is upstream Installomator `main`'s `fragments/labels`. It's the SHA-256 of one `<label>\t<SHA-256 of the label file>\n` line for every label, sorted bytewise by label name (the file name without `.sh`). A client can compute the same value from its own copy of `fragments/labels`: if they differ, labels were added, removed or changed upstream, even when `Installomator.sh` hasn't been rebuilt. Files written before this field was added don't have it.

Each label object has every `label_status.csv` field, plus `downloadURL`, `expectedTeamID`, `type` and the label's other settings (`appCustomVersion`, `CLIArguments`, `blockingProcesses`, `packageID`, ...), and these:

| Field | Meaning |
|---|---|
| `checkedAt` | When the label last resolved successfully. Every run resolves every label not in `failed_labels.json`, so for a `success` label this is normally under an hour old. |
| `labelSHA256` | SHA-256 of the `Labels/<label>.sh` file that produced these values. A client can compare it with its own copy of the label: if they match, the values here are what the label resolves to. |
| `downloadURLi386` | The Intel download URL, when it differs from `downloadURL`. |
| `appNameI386`, `appNewVersionI386` | The Intel `appName` or `appNewVersion`, when it differs from the Apple Silicon one. |
| `i386Error` | Why the Intel pass failed, e.g. `resolve failed (exit 95)` for a label that requires Apple Silicon. When it's present, the other values only apply to Apple Silicon. |
| `signedURL` | `true` when a download URL carries an expiring signature (CloudFront, S3, Azure and so on). It's fresh when `checkedAt` is, but it won't stay valid. |
| `osVersionDependent` | `true` when the label checks the macOS version. Its values are what it resolves to on macOS 27.2 (see below), which may not suit an older Mac. |

The optional fields are left out when they don't apply. The values are the label's state as of `checkedAt`: this run's output when the label resolved, otherwise its previous record, so a failing label keeps its last known values (and `checkedAt`) while `status` gives the failure. They're never taken from the newest entry in `TrackedLabelDetails`, which records when each version was *first* seen: after a one-off bad scrape, the newest entry there can stay wrong long after the label resolves correctly again. For labels that have never resolved, `expectedTeamID` and `type` come from the label file when they're set there as plain strings, and `downloadURL` is empty.

### Why a version only gets recorded once

Each label is resolved to a version number and download URL, same as running Installomator directly. If that version isn't already in `TrackedLabelDetails/<label>.json`, it's appended (for the handful of labels whose download URL never changes and always points at "latest" - see below - the previous entry's download URLs are also removed). Already-seen versions are left alone. Over time this builds a full version history per label instead of just "whatever is current today."

### Static-URL labels (version history only)

A few labels (e.g. `1password8`) never redirect to a version-pinned URL - they just always point at "latest," so once a newer version ships, the previous entry's download URL no longer downloads the version it's recorded against. For those, `update_tracked_labels.sh` detects the repeat, still appends the new version as its own entry, and removes `downloadURL` (and `downloadURLi386`, if present) from the previous entry. Only the newest entry carries a download URL. Older entries still record each version and when it was first seen.

### Dual-architecture labels

Some labels branch on `$(arch)` to serve different Intel vs. Apple Silicon download URLs. Since these runs happen on an Apple Silicon runner, the natural resolution only ever captures the arm64 URL. For any label that branches on architecture, the tracker does a second pass under Rosetta (`arch -x86_64`) and, if it resolves to a different URL, records it alongside the primary one as `downloadURLi386`. The status snapshot also records the Intel `appName` and `appNewVersion` (as `appNameI386` and `appNewVersionI386`) when they differ, and `i386Error` when the Intel pass fails.

### Skipping known-broken labels

Some labels can't be resolved through this lightweight method at all - about ~250 of the ~1,163, mostly because the label script itself never sets `appNewVersion` (it relies on Installomator's full install flow inspecting the downloaded installer after the fact, which this project doesn't do). Since those fail identically on every run, [`failed_labels.json`](failed_labels.json) records them and they're skipped on subsequent runs - no point re-paying the network cost for a label that hasn't changed and is going to fail the same way again. That cache resets automatically whenever the actual content of `Labels/` changes (so a label fixed upstream gets retried), with a 1-day fallback retry regardless, in case something was blacklisted from a one-off transient failure rather than a real problem.

#### Exit codes in failure reasons

A reason like `resolve failed (exit 98)` means the label itself stopped with `cleanupAndExit 98`. These are Installomator's exit codes, passed through unchanged, so they mean the same thing they do in Installomator. See the [Installomator Exit Codes](https://github.com/Installomator/Installomator/wiki/Installomator-Exit-Codes) wiki page, or the label's own `cleanupAndExit` line. Each label resolve is capped at 60 seconds. One that runs over is recorded as `timed out after 60s` rather than an exit code. Each `curl` call a label makes is also capped at 30 seconds (10 to connect) unless the label sets its own limit, so an unresponsive vendor site fails quickly instead of using up the whole 60 seconds.

A label that resolves but returns a `downloadURL` that isn't a full `http(s)://` URL with a real host (a bare path like `/determinate-pkg/tag/v3.24.3/Universal`, or a filename in place of the host like `http://IriunWebcam-2.9.1.pkg/`) is recorded as `invalid downloadURL`, and that version isn't tracked. So is a URL that's only a host (`https://github.com/`), which is what `downloadURLFromGit` builds when its asset lookup comes back empty. An invalid Intel `downloadURLi386` is just left out, with a warning in the log.

Each resolved `downloadURL` is also requested (first byte only, following redirects) to confirm the file is really there. If the server answers `404 Not Found` or `410 Gone`, the label is recorded as `downloadURL not found (HTTP 404)` (or `410`), and that version isn't tracked. Other errors, like `403`, `429`, `5xx` or no response, don't fail the label. Those are often bot protection, rate limiting or a brief outage rather than a missing file. If only the Intel `downloadURLi386` is missing, the label still counts as a success: the Apple Silicon URL is recorded, the Intel one is left out, and a warning goes in the log.

An `appNewVersion` that can't be a version number is recorded as `invalid appNewVersion`: one with no digit (`h.t.t`), a leading dot (`.0.1.0`), HTML, or a leaked HTTP header (`location: /nova/...`). Surrounding whitespace is trimmed.

Labels are resolved as if they were running on macOS 27.2: `installedOSversion` and `sw_vers -productVersion` both report it, whatever macOS the runner has, so labels that pick an OS-specific download get the latest one. A label that only supports older macOS versions can be given a lower version in `osVersionOverrides` in `process_label.sh`.

## Repo layout

| Path | What it is |
|---|---|
| `Labels/` | Mirror of Installomator's `fragments/labels`, kept in sync automatically. Not hand-edited. |
| `TrackedLabelDetails/<label>.json` | Version history for one label - a JSON array of entries, oldest to newest. |
| `DisabledLabelDetails/<label>.json` | Version history for a label that's no longer in upstream Installomator (removed or moved to `fragments/disabled`). Same format, no longer updated. |
| `LabelPRs/<label>.json` | Open upstream PRs that touch one label, with author and review status. Current snapshot. |
| `label_prs.csv` | Every open label PR, one row per label/PR pair. Current snapshot. |
| `failed_labels.json` | Labels that currently can't be resolved, and why, so they're skipped instead of retried every run. |
| `label_status.csv` | Current-state snapshot of every label: latest version, timestamp, and `success` or failure reason. |
| `label_status.json` | Same snapshot as JSON, plus every label setting, `checkedAt`, `labelSHA256` and the Intel values. |
| `process_label.sh` | Resolves a single label file to one JSON result (version, download URL, metadata). |
| `sync_labels.sh` | Mirrors `Labels/` from upstream Installomator and archives/restores history for removed/returning labels. |
| `track_label_prs.sh` | Updates `LabelPRs/` from Installomator's open pull requests. |
| `update_tracked_labels.sh` | Runs `process_label.sh` over every label and updates `TrackedLabelDetails/`. |
| `retry_failed_labels.sh` | Retries every label currently in `failed_labels.json`, one at a time. |
| `.github/workflows/track-labels.yml` | The scheduled automation tying it all together. |

## Tracked entry format

Each element of `TrackedLabelDetails/<label>.json` looks like this (from `gimp.json`, a dual-architecture label):

```json
{
  "appName": "",
  "appNewVersion": "3.2.4",
  "blockingProcesses": [],
  "downloadURL": "https://southfront.mm.fcix.net/gimp/gimp/v3.2/macos/gimp-3.2.4-arm64.dmg",
  "downloadURLi386": "https://southfront.mm.fcix.net/gimp/gimp/v3.2/macos/gimp-3.2.4-x86_64.dmg",
  "expectedTeamID": "T25BQ8HSJF",
  "label": "gimp",
  "name": "GIMP",
  "timeStamp": "2026-07-03T15:46:49Z",
  "type": "dmg"
}
```

`downloadURLi386` is only present for labels where the Intel download URL genuinely differs from the Apple Silicon one. `timeStamp` is when this tracker discovered the version - not the vendor's release date, which isn't reliably available across every label.

## Running it locally

```sh
./sync_labels.sh --verbose                    # mirror Labels/ from upstream Installomator
./update_tracked_labels.sh --verbose          # resolve every label, update TrackedLabelDetails/
./update_tracked_labels.sh --label firefoxpkg --verbose   # just one label, bypasses failed_labels.json
./update_tracked_labels.sh --dry-run --verbose            # preview changes, write nothing
./track_label_prs.sh --verbose                # update LabelPRs/ from open upstream PRs (needs gh auth)
```

Both scripts require `jq` and `perl` (both ship with macOS). A full run across all labels takes roughly 30-40 minutes on first run; subsequent runs are faster once `failed_labels.json` has something to skip.

## FAQ

### Why do some labels only have one download link, even though they list several versions?

Those are [static-URL labels](#static-url-labels-version-history-only). The label resolves to a URL that always serves "latest" (for example `https://vendor.example.com/download/latest`), not a URL tied to one version. When a new version ships, the old URL starts downloading the new version, so keeping it on the old entry would be wrong. The tracker still records every version it sees and when it first saw it, but only the newest entry keeps a `downloadURL`.

**Want full per-version download history for one of these labels?** The fix belongs upstream, not here. If the vendor publishes version-specific download URLs (a versioned path, a release/CDN listing, a GitHub release asset, etc.), rework the label in the [Installomator repo](https://github.com/Installomator/Installomator) so it resolves to that versioned URL, and submit a PR. Once it's merged, the next sync here picks up the new label, and from then on each new version is recorded with its own download URL. Versions recorded before the change keep only their version and timestamp. The tracker can't go back and find URLs it never saw.

### Why is a label missing from `TrackedLabelDetails/`, or why did it stop updating?

It's most likely listed in [`failed_labels.json`](failed_labels.json), along with the reason it failed. The most common reason is that the label never sets `appNewVersion` itself (see [Skipping known-broken labels](#skipping-known-broken-labels)). A failure can also come from the vendor's site being down or changed, or from a label that's broken upstream. As with static-URL labels, the lasting fix is to update the label in Installomator so it sets both `appNewVersion` and `downloadURL` up front. Failed labels are retried automatically when `Labels/` changes, and at least every 1 days. To retry right away, run `./retry_failed_labels.sh` (or `./update_tracked_labels.sh --label <name>` for just one).

### Can I fix a label by editing it in this repo?

No. `Labels/` is an automatic mirror of upstream Installomator, and the next sync overwrites any local edits. Label changes go to the [Installomator repo](https://github.com/Installomator/Installomator). This repo picks them up within about 1 hour of the change landing on Installomator's `main` branch.

### Why doesn't a label's history go back further?

The tracker only records versions it actually sees while it's running. It started in July 2026, so nothing earlier is here. Because it checks every 1 hour, a version that is released and replaced between two runs can also be missed.

### Is `timeStamp` the vendor's release date?

No. It's when this tracker first saw that version, which is usually within about 1 hour of the version going live in Installomator's resolution. Vendor release dates aren't reliably available across labels.

### Will a recorded download URL still work?

Not necessarily. The tracker records the URL that was live when the version was found. It doesn't mirror the installers or re-check old URLs later. Vendors often delete or move old builds, so older links can break over time. Treat the history as a record of where a version was published, not a guaranteed download archive.

### Why is there no `downloadURLi386` for a label I know supports Intel?

`downloadURLi386` is only recorded when the label branches on architecture *and* the Intel resolution gives a different URL from the Apple Silicon one. Universal binaries, and labels that serve one URL for both architectures, only get `downloadURL`. See [Dual-architecture labels](#dual-architecture-labels).

## License

MIT - see [LICENSE.md](LICENSE.md).
