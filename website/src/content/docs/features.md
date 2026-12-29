---
title: Features
description: What Photo Export can do today.
---

Photo Export is a focused macOS app for exporting and tracking Apple Photos backups. These are the core capabilities available today.

## Auto Export

Photo Export can keep an external drive (or any folder) automatically in sync with your Apple Photos library — see the [Auto Export guide](/photo-export/auto-export/) for the full walkthrough.

- Optional **Enable Auto Export** toggle in Settings — off by default
- Pick what to back up: **Timeline**, **Favorites**, **Albums**, **Shared Albums**, or any combination
- Runs automatically while Photo Export is open; new photos in Apple Photos are added to your backup after a short delay
- Check Auto Export status in the toolbar, menu bar or Settings. Click the toolbar status to open **Settings → Auto Export**.
- **Export Now** in Settings and the menu bar fires a run immediately without waiting
- **Export Issues** explains when automatic retries are on hold or outside the selected scopes. An eligibility time is the earliest possible retry.
- **Retry policy** waits longer between each attempt for transient failures (Photos library momentarily busy, iCloud download failed, etc.); hard failures (destination full, asset missing) need user action
- **Export Issues** groups failures by category. Choose **Retry** to retry a single failed version, even with Auto Export off. The photo inspector and export summary also offer retries for matching failures.
- **Live Photo retries** that include a video require **Export Live Photos as paired image + video** in **Settings → Advanced**. You can still retry an individual still image from Export Issues. When you retry multiple versions of the same photo together, progress and Last Export count one item per location. If only one of two versions succeeds, the item counts as a partial failure.
- **Retry results** appear in Settings as soon as the selected retries finish. Last Export also includes other exports added to the same queue. A successful manual retry clears the earlier automatic retry for that file, even if a previous manual attempt failed. Newer failures keep their own retry schedule.
- **Open Photo Export at login** for a set-it-and-forget-it workflow — the app launches with your Mac and Auto Export starts watching
- **Open in the menu bar** (off by default) — Photo Export opens in the menu bar with no window or Dock icon; choose **Open Photo Export** from the menu bar icon to show the window
- **Manual exports always take precedence** — clicking any Export button (toolbar **Export All** or an in-pane **Export Year / Month / Folder / Album**) while an automatic run is in flight prompts to supersede the auto run
- **Safety scan** asks for confirmation when you point Auto Export at a folder that already contains files; the confirmation persists per destination

## Library browsing

- Switch between **Timeline** and **Collections** above the sidebar. Each section remembers its scroll position and expanded years or folders while the window stays open.
  - **Timeline**: year/month tree with asset counts and per-month export status
  - **Collections**: Favorites plus the user's albums and folders, grouped by Photos hierarchy
- Sidebar totals show the number of items in each row. **44 / 728** means 44 items have been exported out of 728. A checkmark appears when the current photos meet the selected destination’s export settings, including any required originals, JPEGs and Live Photo videos. Unchanged months and albums keep their progress during Photos updates. The active month and its year keep their last verified partial counts while Photos refreshes. The grid keeps its progress and queue counts visible during the check. You can add new items once the check finishes. If a change could affect completion, the checkmark disappears until Photo Export verifies the updated items. Disk checks happen separately.
- A clock on the right means queued, an arrow means exporting and a pause icon marks the next item to resume. Hover for details. A whole year or folder gets one clock. Expand it to follow the active month or album, or collapse it to see activity on the parent row.
- An exclamation mark flags a failed export. A question mark means the app can’t verify export history. An ellipsis means the item count is still loading.
- The month or album header shows how many items have been exported and how many are queued. Its export button disappears once all items are covered or queued and returns when new work arrives.
- **Year overview** — selecting a year in the Timeline sidebar opens a Photos.app-style grid of month tiles (four cover thumbnails per month, a green checkmark when fully exported). Click a tile to drill into that month.
- Switching folders clears selected albums immediately. Refreshing the same folder keeps the selection for albums that are still there. If Photos keeps changing during an album scan, retry after syncing settles.
- Collection headers, thumbnail badges, sidebar progress and folder summaries describe the current album name and folder location. Renaming or moving an album starts progress for the new target; existing files and historical records remain in their original folders.
- Thumbnail preheating follows the visible grid while export runs. Image resolution and pixel decoding run off the main thread, with static placeholders during loading and bounded four-image cover queries.
- Fast thumbnail grid with in-memory caching; the first available asset opens in the detail panel while the rest of the grid loads. Choosing another asset keeps your selection. After Photos changes, a surviving selection gets current details; removing it selects the first remaining asset, and an empty month or collection clears the detail panel.
- Photos changes refresh the grid in place without blanking it. Edits update thumbnails already on screen without navigating away; the current image stays visible while its replacement loads, and older refreshes or image responses cannot replace newer results
- Each thumbnail shows its export status independently of the selection ring. A clock marks queued work and an arrow marks an active export. A blue dot marks an item that needs exporting. Completed photos have no status badge. A half-filled circle marks a partial export and a warning triangle marks a failure.
- Select a photo to see the status of each required file for this month or album, including JPEG conversions and Live Photo videos. If Photos could only supply the original or the motion file was unavailable, the detail pane explains what was saved. Optional saved copies remain visible when you turn off **Include originals**.
- **Show in Finder** looks up the recorded filenames in the selected backup folder and reports when only some copies are accessible. If you changed the photo’s date after exporting it, Photo Export looks in the month where the file was saved.
- Full-size preview for any selected photo or video. Editing or reverting the selected asset in Photos refreshes the preview without changing selection; the existing image stays visible while replacement loads. Editing another asset leaves the selected preview stable. Switching selections or closing the detail view cancels obsolete requests, and late responses cannot replace revised content. If loading fails, the preview shows retry guidance
- Detail panel showing original filename, creation date, dimensions, file size, media type, and export status

## Export

- One-click export for a single month, a year, or the entire library
- One-click export for Favorites or any album you've created in Photos, written to `Collections/Favorites/` or `Collections/Albums/<Album>/`
- One-click batch export of Favorites and every user album (including albums nested in folders) via the **Export All Albums** toolbar button on the Collections tab
- Export a folder's descendant albums using **Export 1 Album** / **Export N Albums** in its content pane. Selecting child tiles narrows that pane action to their albums; selecting a single folder leaves the toolbar on **Export All Albums**
- Multi-select album tiles inside a folder with Cmd-click / Shift-click to enqueue an arbitrary subset (selected subfolders expand to their descendant albums)
- **Multi-select in the sidebar** with Cmd-click / Shift-click to enqueue an arbitrary mix in one run:
  - Timeline: any combination of years and months. A year covers all its months — selecting a year and a month inside it exports the year.
  - Collections: any combination of Favorites, albums, folders, and shared albums. Selected folders expand to their nested albums; duplicates dedupe.
  - **Edit → Select All Years** / **Select All Collections** (⌘A) picks every top-level row in the active sidebar. Right-clicking a folder that's part of a multi-selection acts on the whole selection, matching the toolbar's primary action.
- **iCloud Shared Albums** appear in their own Collections sidebar section and export when explicitly selected to `Collections/Shared Albums/<Album>/`. See the [reduced-fidelity note](#shared-albums-reduced-fidelity) below — Apple only serves shared photos as downscaled JPEGs
- Export scans count as active work immediately. Import Existing Backup and Auto Export wait while a manual export scans and processes its queue.
- Only copies assets that haven't been exported yet
- Automatic folder creation in `<year>/<month>/` for the timeline and `Collections/...` for albums and favorites
- Albums under folders preserve their hierarchy on disk (e.g. `Collections/Albums/Trips/Iceland/`)
- Handles both images and videos, including edits made in Photos
- When an export finishes with **Details** open, the result appears in the same panel. Press Escape to close it.
- VoiceOver announces the current group, progress milestones, pauses and results. Focus the destination menu to hear the full backup path.
- The bottom bar keeps the processed count in place and shows the month or album before the filename. In **Details**, hover over the active row for the full filename, download or render activity and remaining count. A photo or video counts once per location, even when it produces several files. Processed items include failures.
- **Details** shows up to six selections at a time under the destination name. It follows the active selection until you scroll. Reopen the panel to follow again. Rows in Details and Last Export are read-only. Hover over a row for the requested settings. Tab moves between controls and skips the rows. It separates newly exported items, files already present, previously recorded exports, failures and unfinished work. A partially saved item counts as one failure. Where two requests share work, the first owns it.
- A stopped scan can leave more items undiscovered. The unfinished count covers only jobs already found. A successful result stays visible while you read its details.

If a manual export finishes with failures, the **exported** count includes items
that wrote at least one new file and finished successfully. A photo saved to a
month and an album counts once in each location. An identical file recognized
on disk adds no new export. If a Live Photo’s still saves but its video fails,
the item counts once as failed and the still stays on disk.

### Album folder names

New sibling albums whose names differ only by case get distinct folder names, for example
`Trip/` and `trip_2/`. The same rule applies to Shared Albums. Existing folder names and
tracking records stay unchanged; the app does not move or merge backup files. Collisions
between different folder trees whose parent folder names differ only by case remain a
separate limitation.

If an older backup already mixed case-only sibling albums into one folder, choose a **new
empty destination folder** and export the affected albums there. That destination starts
with fresh tracking and separate album folders. Keep the old mixed backup until you have
verified the new copies; importing the old backup does not separate those mixed folders.

### Files already at the destination

Existing files are never overwritten. Temporary file cleanup leaves directories intact, even if a folder has the same name as a temporary file from an older version. When a name is taken, the export is written as
`IMG_0001 (1).JPG`, then `(2)`, and so on. A name that an exported item still records counts
as taken even if you deleted its file, so another photo with the same filename does not take
it. **File → Import Existing Backup…** clears records whose files are gone, and the next
export writes those items again under their own names. If the file already there has exactly the same
bytes and no other exported item uses it, for example after the export history was reset or
the folder was set up as a new destination, Photo Export records that file instead of
writing another copy, and leaves it as it is. This covers files exported on their own; an edit with its
`_orig` companion and a Live Photo with its paired video still get new copies. An `_orig`
companion or paired video added later fails, and appears in Export Issues, while another
exported file still records its name; if you deleted that file, Import Existing Backup clears
the record.

### Format options (Settings → Advanced)

Settings under **Settings → Advanced** (Cmd+,) shape what lands on disk. A Settings
cog in the toolbar opens the window in one click. The onboarding flow also exposes the first
two toggles inline on first launch.

#### Include originals for edited photos

- **Off (default)** — one file per photo, in the version Photos shows. Edited photos
  export the edit; unedited photos export the original. The file lands at the original
  Photos filename with the extension of the bytes being written, e.g. a HEIC original with
  a JPEG-rendered edit writes `IMG_0001.JPG`.
- **On** — same as off, plus a `_orig` companion for any photo with edits in Photos. The
  companion holds the unmodified original bytes alongside the user-visible edit. For an
  edited HEIC + JPEG-rendered edit the destination ends up with `IMG_0001.JPG` (the edit)
  and `IMG_0001_orig.HEIC` (the original).

Unedited photos produce a `_orig` companion only when their main file is changed, by
**Convert HEIC to JPEG** or **Location**. Otherwise there is nothing to pair with.

Edited videos export the user-visible version with the original container preserved (e.g.
an edited `.MOV` stays `.MOV`). With **Include originals** on, the companion is named
`IMG_xxxx_orig.MOV` — the `_orig` suffix is the only filename difference, since videos
keep their original container both times. Photos can change containers (an edited HEIC
may export as `.JPG` because Photos rendered the edit as JPEG); videos do not get that
asymmetric rename.

#### Convert HEIC to JPEG

- **Off (default)** — HEIC and HEIF captures keep their original format on export.
- **On** — HEIC and HEIF captures are re-encoded as high-quality JPEG on export. Useful
  if your destination (a NAS, a Windows PC, an older photo viewer) doesn't understand
  HEIC. Non-HEIC photos (already-JPEG captures, PNG, screenshots, edited photos that
  Photos rendered as JPEG) are unaffected.

Each export keeps the conversion setting it started with, including while Photos
prepares files and when you resume a paused queue. Changing this setting affects
future requests. To add JPEG copies of unedited HEIC originals, enable conversion
and export the selection again or wait for Auto Export. Existing files stay in place.
If an edited photo was already exported as HEIC to that location, Photo Export
still counts the edit as complete and skips it.

If you edit a photo in Photos after its JPEG was exported, the next export adds the edit
next to it, e.g. `IMG_0001 (1).JPG`. The earlier JPEG stays. If you edit the photo again
after that, the new edit isn't exported.

For photos exported with an older version of Photo Export, run one export of the same month
or album after updating, before you edit them. Auto Export does this for the locations it
covers. If you edited a photo before that, Photo Export can't tell whether the JPEG already
has the edit, so it skips the photo. To export the edit, move the old JPEG (and its `.MOV`,
for a Live Photo) out of the backup folder, choose **File → Import Existing Backup…**, and
export the photo again.

The two toggles compose naturally. Under **Include originals + Convert HEIC to JPEG**,
an unedited HEIC capture writes both the JPEG (at the natural filename) and the original
HEIC as a `_orig` companion (e.g. `IMG_0001.JPG` next to `IMG_0001_orig.HEIC`).

#### Location

When you add or change a location in Photos, the photo's file keeps the old one.

- **Off (default)** — files are exported with the location they already have.
- **On** — a JPEG whose location differs from the one in Photos is exported with the location
  from Photos. This includes edited photos that Photos rendered as JPEG and JPEGs made by
  **Convert HEIC to JPEG**. The picture itself is not compressed again, but the file and its
  checksum change.

A location can reveal where someone was. Think about who can open the exported files before
turning this on.

With **Include originals** on, each photo that gets a location also keeps its unmodified file:
`IMG_0001.JPG` with the location and `IMG_0001_orig.JPG` exactly as Photos has it. This uses
more space. Photos that already have the right location still produce one file.

- **Applies to new exports only.** Files already exported stay as they are, also when you
  change the location later.
- **JPEG photos only.** Other photos, such as HEIC without conversion, and videos are exported
  unchanged. The export result, the photo inspector and the diagnostic report say when a
  photo's location could not be added.
- **Removing a location in Photos** does not remove it from the file.
- After **Import Existing Backup**, the `_orig` next to an unedited JPEG is listed as
  unmatched. It stays in place.

### Live Photos

Live Photos export as still-only by default. Turn on Settings → Advanced →
**Export Live Photos as paired image + video** to also write the paired video as
a `.MOV` (or whatever extension PhotoKit reports for that resource — typically
uppercase `.MOV` on Apple hardware) next to the still (e.g. `IMG_0001.HEIC` +
`IMG_0001.MOV`). This matches the convention Photos.app uses for its own Live Photo
exports.

- **Default (toggle off)** — byte-identical to a non-Live-Photo still. Only the
  image is written.
- **Toggle on, Include originals off** — one paired set per asset, in the version
  Photos shows. An unedited Live Photo writes the still and the original paired video
  at the natural stem. An edited Live Photo writes the rendered still and the
  rendered paired video at the natural stem; if Photos didn't render a separate
  edited paired video (the common case for edits that don't touch motion), the
  original paired video is reused so the pair is always intact.
- **Toggle on, Include originals on** — same as above, plus `_orig.HEIC` and
  `_orig.MOV` companions for any edited Live Photo. An edited Live Photo ends up
  with four files: `IMG_0001.HEIC` + `IMG_0001.MOV` (the rendered pair) and
  `IMG_0001_orig.HEIC` + `IMG_0001_orig.MOV` (the unmodified originals).

**Disk footprint.** A Live Photo's paired video is typically 1–3 MB. Libraries with
thousands of Live Photos roughly double in size on disk when the toggle is on —
worth checking the destination's free space before flipping it. The setting is
remembered across launches and applies to both manual exports and Auto Export.

Shared-album Live Photos remain still-only regardless of the toggle because Apple
doesn't expose the paired video for assets that live only in a shared album.

### Separate videos into a subfolder

Default off — photos and videos share each month or album folder, e.g.
`2026/03/IMG_0001.JPG` alongside `2026/03/IMG_0002.MOV`.

Turn on Settings → Advanced → **Separate videos into a subfolder** to route
standalone videos into a `videos/` subfolder inside their placement, so a
backup browser doesn't have to scroll past every `.MOV` to find the photos:

- `2026/03/IMG_0001.JPG` (unchanged)
- `2026/03/videos/IMG_0002.MOV`
- `Collections/Albums/Trip/IMG_0003.JPG` and `Collections/Albums/Trip/videos/IMG_0004.MOV`

The paired video of a Live Photo is an exception — it stays next to its still
(e.g. `2026/03/IMG_LIVE.HEIC` + `2026/03/IMG_LIVE.MOV`), not in `videos/`.
Splitting the pair across folders would break the on-disk relationship that
Photos.app, the macOS Finder Quick Look, and other Live-Photo-aware tools use
to recognise the still + motion as a single Live Photo.

**Compose with Include originals.** An edited standalone video under both
toggles writes both `IMG_0002.MOV` and `IMG_0002_orig.MOV` into the same
`videos/` subfolder. An edited Live Photo with both toggles writes all four
files (`IMG_LIVE.HEIC`, `IMG_LIVE_orig.HEIC`, `IMG_LIVE.MOV`,
`IMG_LIVE_orig.MOV`) at the bare month folder so the pair stays intact.

**Applies to new exports only.** Videos already written under the previous
layout stay where they are — turning this on later produces a mixed layout
(old videos in the month root, new videos in `videos/`). The same is true in
reverse when turning the setting off. There's no in-app action to relocate
already-exported files: Photo Export tracks each variant as `.done` per
destination and skips it on subsequent runs, so deleting files on disk and
re-running Export Month alone won't rewrite them. To rebuild a month under
the new layout, delete the existing copies on disk, run **Import Existing
Backup** so the records reconcile against disk truth (missing variants get
pruned), then re-run the Export action.

### Shared albums (reduced fidelity)

iCloud shared albums (the kind you create in Photos to share with family or a partner) are surfaced under a "Shared Albums" section in the Collections sidebar. Selecting a shared album shows its photos in the same grid as a user album, and the **Export Shared Album** button on its pane writes everything to `Collections/Shared Albums/<Album>/`.

There's an important caveat that Photo Export can't work around: **iCloud only serves shared-album photos as downscaled JPEGs.** No API exists to fetch the full-resolution originals for an asset that lives only in a shared album. So:

- The exported files are the best version Apple makes available — typically a JPEG well under the original's resolution
- The **Include originals** and **Convert HEIC to JPEG** toggles are no-ops for shared albums; no `_orig` companion is written, also when **Location** changes a file, and shared-album JPEGs are already JPEG
- A photo that exists in both your library _and_ a shared album gets exported twice — once at full quality under its owned-library scope (`2025/...`, `Collections/Albums/...`), once downscaled under `Collections/Shared Albums/...`. Photo Export uses Photos' own per-asset identifiers, which differ between the two copies, so they're treated as distinct
- Shared albums are excluded from **Export All Albums**. Selecting one gives the toolbar an **Export Shared Album** action; selecting several sidebar items switches to **Export N Selections** and can explicitly include Shared Albums

The shared-album pane shows an in-app banner with the same warning so the choice is visible at the moment of export.

## Export destination

- Standard macOS folder picker for selecting the export root
- Works with local folders, external drives, or mounted network volumes
- Selection persists across app launches via security-scoped bookmarks
- Re-selecting the same folder keeps an active export and its history running; choosing a different folder cancels the old run
- The toolbar destination menu shows the selected volume, full path and available space when macOS reports it. Unknown space does not mean the drive is full.
- Choose **Open Backup Folder** to browse the destination or reveal a saved month, Favorites or an album in Finder. Browsing never creates a folder. **Choose Export Folder…** changes the destination. **Import Existing Backup…** uses the same checks as the File menu.
- Destination problems stay visible in the main window and disable export controls whether Auto Export is on or off. Reconnect an unavailable drive or share, or restore access with **Choose Folder**

### Last Export

Choose **View Summary** after an export or **Last Export** in the destination menu. The result belongs to the backup selected when the export started. It shows when the export finished, the groups you requested, what was written, what was already present and what failed or remains unfinished. A photo saved in two locations counts once in each. Files shared between overlapping requests count once.

Photo Export saves the latest result for each destination on this Mac. You can read it with the drive disconnected. Finder actions require access to the matching folder. Earlier versions recorded less detail for automatic runs and didn’t retain manual results. A result describes a past export, without checking files again. Dismissing it leaves unresolved issues and automatic retries in place.

## Tracking and resume

- Every exported asset is tracked by its Photos library identifier
- Per-destination tracking — switching destinations reconfigures automatically
- Starting another export checks the saved history for the selected destination.
- Tracking snapshots are replaced atomically, preserving previous export history if the replacement is interrupted
- Export preparation uses progressive Photos enumeration and yields between planning slices of at most 200 assets. Each scope commits after its scan succeeds. This bounds planning work per turn; buffers and staged jobs can still grow with the scope. Large-library responsiveness still needs real Photos validation.
- Sidebar badges update as exports complete

### When a drive fills up or disconnects

A **Low space** warning is an estimate. You can still export. If the drive fills up, free space on the destination. If it disconnects, reconnect the original drive or share. For a read-only drive, restore write access. For a permission problem, choose **Restore Access…** and select the original folder.

Keep Photo Export open. During a manual export, the bottom bar shows how many items remain. The File menu also offers the available recovery actions. Use **Check Again** or **Locate Folder…** if the drive returned under a different path. Photo Export checks the original folder, write access and export history. A queue with only Timeline items remaining can resume even if Collections history is damaged, and vice versa. A queue with both kinds of work remaining needs both histories. Reconnecting alone won’t start writing. Auto Export waits while you decide.

Choose **Resume** to check for missing files and continue with the same queued items and settings. New photos aren’t added to that queue. During recovery, Photo Export prepares one file at a time in temporary storage on your Mac before transferring it to the verified folder. Converting a HEIC photo can require room for both versions. If Mac storage fills up, free space on the Mac and check again. While history is unavailable, the grid hides export counts. If the scan was interrupted, run the same selection again after the queue ends. Completed items are skipped. An interrupted scan alone won’t turn off Auto Export.

If one half of a Live Photo was already saved, Photo Export uses the same base filename for the missing half. If another file occupies that name, check Export Issues. Photo Export leaves the existing file in place.

If the folder can’t be verified, including on some network shares, choose **Stop Queue…** and start a new export after choosing the correct folder. You can stop while offline. Stopping or quitting clears the pending queue. Files already saved and their recorded history stay in place. Wait for writes to finish and eject a removable drive in Finder before disconnecting it.

## Queue controls

- Pause and resume queued work. If the final file finishes while paused and no more files are being prepared, the export ends automatically.
- Use **Add to Queue** in a month or album to append pending items. Overlapping selections share work in the same location. Selecting the same photo in two albums keeps both copies. Adding work while paused leaves the queue paused until you choose **Resume**.
- Cancel and restart exports safely: a cancelled scan cannot change the new run’s progress or completion. A file already moved into place finishes its timestamps and history update for the original destination before a replacement export proceeds, avoiding a duplicate on retry. History storage failures retain the completed file for non-destructive Retry; process-crash recovery remains separate. An unfinished download, render or conversion cannot damage a restarted export or add failures to its result.
- Open **File** to check both export scopes. **⌘E** runs the toolbar action. **⌥⌘E** exports the current month, year, collection, folder or selected folder tiles. **⇧⌘E** runs Auto Export Now.
- **Stop Queue** asks before clearing the whole queue. Stopping a manual export keeps your Auto Export preference. Stopping an automatic export turns it off after confirmation.
- While **Pausing**, the current item can finish. Choose **Keep Exporting** to reverse the pause or **Resume** once paused. Queue controls are also available in the File menu.

## Existing backup import

- Rebuild local export state from an existing backup folder via **File → Import Existing Backup...** (Cmd+Shift+I). Failed imports, including failures saving history partway through, stop progress with an error and Close/Retry controls. Reconnect or reselect an unavailable folder; resolve export-history alerts before retrying
- If Photos can’t read a month during matching, the import stops before updating either history. Restore access and choose **Retry**.
- Suggests the export settings the backup was made with, when its files show them and they are off now. **Use These Settings** turns them on; Auto Export waits until you choose or close the window
- Five-stage process: scan backup folder, read Photos library, match files, rebuild state, reconcile against disk
- The reconcile step **prunes records for files that no longer exist** at the destination. Cancelled or superseded scans discard their results; switching destinations cannot apply an old scan to the replacement destination’s history, and newer record changes are preserved
- Rebuilds Favorites, album and shared-album history from the folders under `Collections/` too, so exporting those collections again skips files already there. Folders of albums renamed, moved or deleted in Photos since they were exported are reported and left in place
- Shows a detailed report with matched, ambiguous, unmatched, and pruned counts, album and Favorites files scanned and matched, and album folders not linked to an album
- Continue exporting on a fresh install without re-copying known assets

## Error handling

- Graceful handling when Photos library access is denied or limited
- Export folder unavailable or write-protected detection
- Individual asset failures are skipped and recorded — the batch continues
- Failed assets are logged with error details
- **Help → Save Diagnostic Report…** writes a plain-text file listing every photo whose export is in `failed` or `in-progress` state with its underlying error message — attach it to a bug report so the cause is visible. The report also includes the latest Photos library catch-up result
- When Photos can't provide an asset's edited version (`Edited resource unavailable`), the app **falls back to writing the original** with a `_orig` suffix so the asset still gets bytes on disk; the diagnostic report annotates the affected entries

Export progress storage errors stop further exports using the affected records and show a Retry action. Restore storage access or free disk space, then retry while the app remains open to save retained progress without resetting history. If Retry finds damaged history, the Reset prompt appears so recovery can continue. Dismissing a timeline storage alert also allows a collection recovery alert to appear. Export runs acknowledge record writes before reporting completion.

## Current boundaries

- macOS only (15.0+)
- Timeline exports use the fixed year/month hierarchy; collection exports land under `Collections/Favorites/` and `Collections/Albums/`
- Exports run sequentially (one asset at a time)
- Folder export actions queue their descendant albums; folders themselves do not contain photos
- Smart albums other than Favorites are not surfaced in the Collections sidebar
- Shared albums are surfaced but export at reduced quality (downscaled JPEGs) — see [Shared albums (reduced fidelity)](#shared-albums-reduced-fidelity) above
