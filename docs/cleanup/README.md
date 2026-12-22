# In-app space cleanup

**Design reference** — select specific files, remove them inside DiskPulse and see the measured change in free space. A person who needs room for an update can finish the entire task in one window. Monitoring stays read-only. Each cleanup requires an explicit action.

The [native implementation](../../ARCHITECTURE.md#in-app-cleanup) adds a separate confirmation checkbox and uses the dashboard toolbar as the main entry point. The design below records the original proposal.

[Try the interactive mock](index.html) locally. All data, file operations and APFS readings are simulated. The example buttons above the window are for exploring scenarios. Actual sessions start with zero files selected.

## Two ways to finish

| Goal | Flow in DiskPulse | End state |
| --- | --- | --- |
| Free space now | Choose files → Review cleanup → Delete permanently… → confirm exact files | DiskPulse removes the confirmed files directly, bypassing Trash. No undo. Measure free space again. |
| Keep a recovery option | Choose files → Review cleanup → Move to Trash | Show what moved. Offer **Put back**, **Leave in Trash** or **Delete permanently…** for this batch only. A move alone frees no space. |
| Recover from a problem | Try **Changed file** or **Partial failure** | A changed item drops out of the eligible total. A failure after confirmation gets its own result. Successful operations stand. |

Neither path launches another app, runs a shell command or empties the user's entire Trash. The first release is complete only when an opted-in user can actually reclaim space inside DiskPulse.

## What appears in the picker

Use **Explore → Cleanup** as the starting point. **What Changed** and low-space alerts can take the user to a matching category. Keep existing snapshot browsing available. No shortcut preselects a file or grants permission to remove it.

Show the folder, filename, age since modification, allocated size and consequence of removal. Use checkboxes for individual files. Preserve selection across categories and show a running count and size. Review shows full paths across all categories. Category headers and aggregate rows never act as deletion targets.

| Category | Proposed scope | Why the user might keep it |
| --- | --- | --- |
| Downloaded installers | Start with local, unmounted, individual disk images and flat installer packages directly under Downloads. | May be the only copy or needed offline. Age alone says nothing about usefulness. |
| Package downloads | Add recognized, completed Homebrew download cache files only after validating the format and idle checks. | Future installs may need another download. Leave installed packages, links and partial downloads alone. |
| Xcode build logs | Add closed activity logs for inactive builds under verified build-log roots after testing Xcode compatibility. | Deletion loses that build record. Leave source, archives, signing assets and full DerivedData directories alone. |
| Protected | Explain blocked items including Docker disks, VM bundles, Git worktrees, app databases, backups, system files, synced folders and unknown paths. | These can contain irreplaceable data or require an owner-specific operation. No checkbox. |

Start with the installer path end to end. Package downloads and build logs are proposed extensions in the mock. Defer broad cache cleaning, duplicate detection, unattended cleanup, whole directories and privileged helpers.

## Interaction and safety contract

1. **Choose.** Use the existing snapshot for discovery. If only a folder total exists, request bounded, on-demand metadata for the specific supported location. Never infer individual files from an aggregate. Preserve no-follow traversal, mount boundaries, cloud exclusions, throttling and the default ban on content reads. Distinguish no matches, incomplete scan and missing access.
2. **Review.** Recheck identity, parent, location, permissions and activity. Show blocked items with reasons outside the ready subtotal. No automatic additions. **Back** edits the selection. **Move to Trash** authorizes only that move. **Delete permanently…** opens a separate confirmation with exact paths, count, allocated size, irreversibility and whether Trash is bypassed. Default focus and Escape cancel. No remembered consent.
3. **Execute once.** Bind approval to the immutable list, operation and session. Serialize execution, disable repeat submission and revalidate every item immediately before acting. Show progress and allow stopping before the next item. Stop on systemic loss of access or cancellation. Report each success, skipped item, error and unattempted file independently. Never fall back from Trash to permanent deletion.
4. **Recover.** Track only successful moves, using the exact Trash destination and identity returned by the operation. In the current session recheck each destination before restoring or deleting. Never search the whole Trash by name. Never overwrite a replacement at the original path. If access or identity is lost, leave the item in Trash and report the problem. Closing the session leaves files in Trash with no pending removal.
5. **Verify.** Refresh impacted rows and APFS telemetry. Compare fresh, matching container readings before and after permanent removal using `after.strictFreeBytes - before.strictFreeBytes`. Show the timestamps and signed net change separately from the size of files deleted. Shared blocks, snapshots, other writes and open handles can offset the increase. No purgeable estimate. Show a pending or unavailable reading with retry when stale, missing, fallback or from a different container. The mock's More, Same and Less controls simulate those first three measured outcomes.

## Native implementation plan

| Milestone | Deliverable | Acceptance test |
| --- | --- | --- |
| 1 · Safety boundary | Design a narrow opt-in operation interface. Prototype file identity checks, recoverable same-volume Trash, restoration and permanent removal with a virtual filesystem before enabling writes. | Changing a file or any ancestor between selection, confirmation and execution cannot remove a substitute. No path from monitoring, alerts or demo mode can execute a write. |
| 2 · End-to-end installer cleanup | Add the picker, review, confirmation and executor for individual local installers. Add progress and a result for each file. | In an isolated disposable fixture, two selected files can be removed from DiskPulse. An unselected neighbor survives. Cancel makes no change. A failed item stays visible. |
| 3 · Trash and measurement | Add same-session Put back and scoped permanent removal, then integrate the APFS comparison and incremental refresh. | Round-trip a selected file, reject a restore collision, preserve unrelated Trash contents and show increased, unchanged, decreased or unavailable free space accurately. |
| 4 · Expand supported categories | Validate each cache or log rule independently. Add only categories that pass the same operation tests. | Active tools, unexpected formats, partial downloads, unsupported layouts and incomplete coverage stay excluded. |

### Engineering constraints

- Keep [item actions](../../Sources/DiskPulseCore/Models/ItemAction.swift) and [classification](../../Sources/DiskPulseCore/Models/StorageModels.swift) as inputs. Neither the existing stage flag nor preflight eligibility proves a file is removable. Replace the disabled inspector action with **Clean up…** for supported items. Keep the [coordinator](../../Sources/DiskPulseCore/Engine/DiskPulseCoordinator.swift) read-only outside a user-initiated operation. Preserve the boundary between the core model and AppKit.
- Carry the volume, parent and file identities, type, link count, modification and change times, size and relevant flags. Reject symlinks at any level, mount crossings, hard links, nonregular files, protected roots, dataless or sync-managed paths, mounted images and uncertain ownership or activity. A past process sample cannot prove idleness. Never treat a matching filename as proof of identity.
- A path check followed by a separate path-based mutation leaves a race. Before enabling any backend, demonstrate a platform-supported operation that binds the action to the verified object or otherwise prevents substitution. Test parent renames and concurrent replacement. If a backend cannot meet this condition, keep that operation disabled. Verify Trash permissions on supported macOS versions before promising recovery.
- The [architecture](../../ARCHITECTURE.md) and [safety gate](../../scripts/check.sh) currently protect a read-only app. Document the new permission boundary and update enforcement alongside the narrowly reviewed executor. Keep the ban everywhere else. No network, elevated privileges, command execution, automatic retries, path telemetry or persistent deletion queue.
- Use deterministic in-memory doubles for unit, integration and fuzz runs. Test duplicate clicks, expired consent, blocked-only batches, mid-operation changes, permission loss, cancellation, partial failure, restore collisions and relaunch. Verify real operations only in a disposable environment with synthetic files. Exercise keyboard, VoiceOver, light/dark and narrow layouts. Run standard and release gates before native handoff.

## Regression checks for the implemented flow

Use a disposable guest and synthetic files for these checks. Record the guest OS, SIP and privacy settings. Never use a real Downloads folder or Trash for destructive tests.

- Start with SIP enabled and an empty Full Disk Access list. Deny Downloads, verify that Review is disabled, then grant only Downloads. Queue a test installer and exercise Move to Trash. Check the exact destination in Finder. Verify restoration by checksum, then repeat with a new selection and explicit permanent deletion. Recheck the Full Disk Access list and neighboring checksums.

- Queue a small installer in Explore, close and reopen the picker, then replace the queued file. Its replacement must stay unchecked.
- Mount a test image and review it with another installer. The image must be blocked. Disable write access to the guest Trash, review again and check that Move to Trash is disabled. Restore permissions before continuing.
- Put a different file of the same name in Trash. Move the installer to Trash, verify the displayed unique location, then put it back. The unrelated file must keep its checksum. The restored row must show its original location.
- Enable the Dock icon in Settings. Open the picker and choose Quit in the Dock menu. The process must exit. Repeat with Command-Q and menu bar Quit, including during review. If a write has started, let it finish or roll back before termination. Verify no automatic retry on launch.
- Delete a disposable large file through the confirmation screen. Check the per-file result, the APFS reading and the refreshed Explore list. Verify every unselected fixture by checksum.
