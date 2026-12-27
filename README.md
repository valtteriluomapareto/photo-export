# Photo Export

Export photos and videos from Apple Photos to ordinary folders on your Mac, an external drive, or a mounted network share. Browse the files in Finder, organized by month or by album. If you use iCloud Photos, macOS can download originals as needed.

**[Download free on GitHub](https://github.com/valtteriluomapareto/photo-export/releases/latest)** · [Mac App Store](https://apps.apple.com/app/photo-export-local-backup/id6761410742) · [Getting started](https://valtteriluomapareto.github.io/photo-export/getting-started/) · [Support](https://valtteriluomapareto.github.io/photo-export/support/)

Requires **macOS 15 or later** on Apple silicon or Intel. Both editions have the same features. The paid App Store edition includes automatic updates and supports development.

[![Photo Export showing November in the Timeline, a grid of photos and a northern lights preview](website/src/assets/photo_export_screenshot_timeline.png)](https://valtteriluomapareto.github.io/photo-export/#screenshots)

## Make your first backup

1. Open Photo Export and grant it access to Photos.
2. Choose a writable folder. If it already contains a Photo Export backup, use [File → Import Existing Backup](https://valtteriluomapareto.github.io/photo-export/export-icloud-photos/#rebuilding-state-from-an-existing-backup) to rebuild progress first. The result counts matched files across Timeline and Collections. If Photos access is interrupted while matching files, restore access and choose **Retry**.
3. To try one month first, choose **Let me pick months** and **Continue** during setup. In **Timeline**, select a month and click **Export Month**. Open the result in Finder. Choose **Export All** when you’re ready for the whole library.

In **Collections**, select Favorites or one album and use the button above the grid. The toolbar’s **Export All Albums** includes Favorites and nested albums, but skips shared albums. For example, exporting a month, Favorites and a nested album into the same folder can produce this layout.

```text
Photo Backup/
├── 2026/
│   └── 07/
│       ├── IMG_3124.HEIC
│       └── IMG_3125.MOV
└── Collections/
    ├── Favorites/
    │   └── IMG_3124.HEIC
    └── Albums/
        └── Trips/
            └── Helsinki/
                └── IMG_3124.HEIC
```

Photo Export remembers progress for each destination and skips completed files on repeat runs. You can add a month or album to a running or paused queue. Overlapping selections share work in the same folder and keep separate album copies. The bottom bar keeps the queue count in place as files change. In **Details**, each selection has one read-only progress row. Hover over the active row for the full filename, settings and remaining work. You can leave **Details** open to see the result and press Escape to close it. Long queues follow the active selection until you scroll away. A photo saved to two locations counts once in each. Files shared by overlapping requests count only once. **Pause** lets the current item finish. Choose **Keep Exporting** to undo a pause in progress or **Resume** once paused. The manual export count excludes identical files it finds already on disk. [Auto Export](https://valtteriluomapareto.github.io/photo-export/auto-export/) adds new photos while the app is running. Removing a photo from Photos leaves its exported copies in place.

Open the destination menu in the toolbar to check the full backup path and available space, open the folder in Finder or import an existing backup. For months and albums with saved files, you can also reveal their folder in Finder.

If a drive fills up or disconnects during a manual export, keep Photo Export open. Free up space or reconnect the original drive, then choose **Check Again**. When Photo Export verifies the folder, choose **Resume** to continue. Only the export histories needed for remaining items must be available. Resuming an interrupted export may require temporary space on your Mac for the current file. If only half of a Live Photo was saved, Resume keeps the matching filename for the other half. The File menu also offers the available recovery actions. **Stop Queue** and quitting both clear pending work. Files already saved stay on disk.

Choose **Last Export** from the destination menu to revisit the latest manual or automatic result for that backup, even when the drive is offline. The summary describes what happened during that export. Dismissing it leaves unresolved issues in **Export Issues**.

Click the Auto Export status in the toolbar to open **Settings → Auto Export**. If it says **Action needed — pick what to export**, choose at least one category under **What to Export**.

Automatic retry times show when a file becomes eligible. After stopping a manual queue, use **Export Now** to resume Auto Export immediately.

Use **Retry** in **Settings → Export Issues** to retry just the failed file. To retry a Live Photo video, enable **Export Live Photos as paired image + video** in **Settings → Advanced**. You can also retry failed files from a photo or an export summary. This works with Auto Export off and keeps successful copies in place. A successful retry clears the previous automatic retry for that file. Retrying both parts of a Live Photo together counts as one item per location. Settings shows the retry result separately from other exports in the queue.

Switch between **Timeline** and **Collections** without losing your place. Each window remembers which years and folders you opened and how far you scrolled in each section until you close it.

The sidebar shows each row’s total. A count like **44 / 728** means 44 items have been exported. A checkmark means all items meet the current export settings for this destination. When Photos reports a change, unaffected rows keep their progress. While Photo Export checks the active month, the sidebar and grid can briefly show the last verified progress. A checkmark disappears while Photo Export verifies a change that could affect completion. The app checks files on disk separately.

Look at the right edge for a clock (queued), an arrow (exporting) or a pause icon. When you queue a whole year or folder, one clock covers the group. Expand it to see which month or album is exporting.

In a month or album, a blue dot marks a photo that still needs exporting. Completed thumbnails have no status badge. Select a thumbnail to see which files were saved for that month or album, which are queued, and what still needs exporting. **Show in Finder** looks for saved copies under their recorded filenames. If only some files are accessible, Finder opens those files and Photo Export reports how many it found.

VoiceOver announces the current group, progress milestones, pauses and results. Focus the destination menu to hear the full backup path.

Check **File** for the current export actions and their shortcuts. **⌘E** runs the named toolbar action. **Export N Selections** counts selected scopes, with each year covering its months. Use **⌥⌘E** to export the current pane or selected folder tiles. **Stop Queue** keeps saved files and clears the whole queue. Stopping a manual export leaves Auto Export enabled if it was on. Stopping an automatic run asks you to turn it off.

## What gets saved

| In Photos | On disk |
| --- | --- |
| Edited photos and videos | The edited version when available. Turn on **Include originals** to keep the unmodified file too. |
| Live Photos | A still image by default. Enable paired video to keep the motion as well. |
| HEIC photos | Keep HEIC or enable JPEG conversion for compatibility. Each export keeps the setting it started with, even after a pause. |
| iCloud Shared Albums | Apple provides reduced-resolution JPEGs. Full-resolution originals and paired video are unavailable here. |
| Locations and keywords | Original files keep embedded metadata. Turn on **Location** to save a location changed in Photos into exported JPEGs. Dates, keywords and captions changed in Photos aren’t written into files. |

Photo Export saves media files. It doesn’t recreate a Photos library or its edit history. Smart albums other than Favorites are unsupported.

[All export options](https://valtteriluomapareto.github.io/photo-export/features/) · [iCloud Photos guide](https://valtteriluomapareto.github.io/photo-export/export-icloud-photos/) · [Roadmap](https://valtteriluomapareto.github.io/photo-export/roadmap/)

## Privacy and file safety

Photo Export reads your library through Apple’s PhotoKit. It doesn’t change your Photos library, upload your photos, or ask for your Apple Account password. Existing backup files are never overwritten. Temporary file cleanup leaves folders and their contents intact. Photo Export marks filenames, paths and asset identifiers as private in macOS logs. [Privacy](https://valtteriluomapareto.github.io/photo-export/privacy/) · [How file matching works](https://valtteriluomapareto.github.io/photo-export/features/#files-already-at-the-destination)

## Help and development

- [Troubleshooting and support](https://valtteriluomapareto.github.io/photo-export/support/) · [Report a bug or request a feature](https://github.com/valtteriluomapareto/photo-export/issues)
- [Build, test and contribute](CONTRIBUTING.md#local-setup) · [Architecture](docs/reference/architecture-conventions.md) · [Developer documentation](docs/README.md)
- [Release notes](https://github.com/valtteriluomapareto/photo-export/releases) · [CI](https://github.com/valtteriluomapareto/photo-export/actions/workflows/ci.yml) · [MIT license](LICENSE)
