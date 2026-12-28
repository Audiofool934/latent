# Native macOS client

The native visual verification baseline is from 2026-10-01 with macOS 26.6.2, Swift 6.3.3, and the macOS 26.5 SDK.
Service readiness, navigation recovery, durable annotations, disconnected-sheet recovery, and preview paging passed isolated automated checks on 2026-10-02.
The retained search-card fix was visually accepted and activated on 2026-10-03.
The 2026-10-04 update adds inline grading, range selection, complete multi-photo Sequence creation, reference-image search, and nested Sequence folders.
The subsequent Locations update adds filesystem input and output selection, local and mounted-folder scanning, selected finished-photo exports with original directory structure, and Sequence folders made from symbolic links to originals.
The latest update consolidates navigation under Timeline and Sequences, adds structured search filters and smart Sequences, and supports recoverable deletion of originals on connected folders, including CloudDrive2 mounts.
Version 0.1.1 (build 3) adds the optional [time-lapse organizer](timelapse-audit.md#optional-native-organizer), with reversible groups, Timeline collapse and full-frame browsing.
The current [editing guide](archived-photo-editing.md) describes configuration, overlap protection, recovery, and the cloud verification boundary.
The first native client uses SwiftUI for the window, sidebar, controls, and sheets, with AppKit for the reusable masonry collection and reliable toolbar text focus.
It connects to the existing local Python service and uses the current catalog, cached JPEGs, Gemini search index, and independent Sequence workspace.

## Run

Build with the installed Apple Command Line Tools or Xcode:

```bash
scripts/build-macos.sh
open var/native/Latent.app
```

The build script creates a local application at `var/native/Latent.app`.
It signs with the first valid Developer ID Application identity in the keychain matching `LATENT_SIGNING_TEAM` (defaulting to the owner's team, or falling back to the first valid Developer ID Application identity), so macOS privacy permissions, such as access to CloudDrive's data, survive rebuilds.
Without one, or if that signing fails, it warns and falls back to an ad hoc signature, which changes on every build; macOS then denies those permissions until they are reset and granted again.
This is a local build, not a notarized distribution release.
The app icon uses `assets/brand/Latent-Mark-v1.svg`, packaged at standard and Retina sizes in `macos/Resources/Latent.icns`.
The export places the original artwork on an inset white tile with continuous rounded corners, transparent margins, and a subtle shadow so its Dock footprint matches other macOS apps.
The app refreshes its Dock image from the bundled icon at launch to avoid stale artwork after local rebuilds.
After changing the artwork, run `scripts/build-macos-icon.sh` with librsvg's `rsvg-convert` available, then rebuild the app.
Normal app builds copy the packaged icon without requiring librsvg.
The application requires macOS 26 or newer and defaults to `http://127.0.0.1:8766`.
The **Imports** sidebar opens the [daily import workflow](import-workflow.md), including resumable previews, verified archive copies and explicitly confirmed photo embeddings.
Its **AI Search** tab also chooses the search engine, including [on-device EmbeddingGemma 2](local-embeddings.md) with validation before switching.
The build requires the project's existing `.venv/bin/python`, created with `uv sync`.
It packages that runtime path and the standard catalog, embedding and workspace paths in `Contents/Resources/LocalService.json`.
Opening the app from Finder or the Dock starts its local library service when needed, and quitting the app stops that owned service.
A compatible service already running for the same library is reused and left running on quit.
Rebuild the app if the project or its Python environment moves.
This local build depends on that project environment; it does not bundle a standalone Python distribution.

For an externally managed service, start it separately and explicitly select its address:

```bash
uv run latent serve --port 8766
open var/native/Latent.app --args --server-url http://127.0.0.1:8766
```

Gemini search needs an API key, which **AI Search > Add API Key…** saves in the login Keychain through the local service.
The app sends the key to the service once and never stores or displays it; `GEMINI_API_KEY` in the service environment still takes precedence.
Browsing dates, loading cached previews, similarity search, and Sequence editing use the local service.
A new semantic query uses the server's existing Gemini query embedding path.

An alternate loopback service can be selected at launch:

```bash
open var/native/Latent.app --args --server-url http://127.0.0.1:8765
```

`LATENT_SERVER_URL` also supplies the endpoint when launching the executable directly.
Either explicit endpoint option disables the bundled automatic startup configuration unless all four managed-service path arguments are also supplied.
Non-loopback endpoints are rejected.
Quit an already running copy before changing launch arguments.

### Service readiness and ownership

The app verifies `/health` before loading the library. The response identifies
Latent, protocol version 1, the service instance, and an opaque identity for its
catalog, embedding directory, and workspace. An unrelated service, an older
service without this contract, or an incompatible protocol produces a connection
message and **Retry connection**. Updating files does not update an already-running
Python process: arrange a controlled service restart before launching the rebuilt
native app. Do not stop a process merely because it occupies the configured port.

Connection attempts are bounded and concurrent retries share one attempt. A
disconnection disables library mutations and requires an explicit retry; there is
no automatic restart loop or persistent background autostart.

An explicit development launch can override the bundled local configuration.
Supply all four absolute paths as launch arguments, alongside an explicit `--server-url http://127.0.0.1:<port>`:

```text
--service-python /absolute/path/to/.venv/bin/python
--service-state-dir /absolute/path/to/existing/catalog
--service-embedding-dir /absolute/path/to/existing/embedding-index
--service-workspace-dir /absolute/path/to/workspace
```

Keep the virtual environment's `bin/python` path rather than resolving its symlink
to the base interpreter. No runtime is downloaded or installed by these options.
This is a launch contract for a supplied runtime, not a standalone distribution.

A compatible service already at that address is reused, provided its data identity
matches the configured directories. Only a refused connection allows a new child;
an occupied or unresponsive port is not replaced. A kernel lock allows one service
per writable workspace, including across different ports. The lock file remains
after exit; a crashed process releases the kernel lock automatically.
Services running older code do not hold this lock. Before enabling managed mode
for an existing workspace, arrange for its older service to be stopped through
its existing owner and restarted with the updated code.

The app gives its child a private stdin pipe. Closing the app closes that pipe,
which shuts down the child; an app crash also closes it. A reused service never
receives that pipe. No process is killed by a saved PID, port lookup, or process
name. Retry waits for a stopping child to exit before considering another launch.
An ongoing editing transfer may need time to finish stopping before retry can
start a replacement.

For other supervisors, `latent serve --ready-json` emits one JSON readiness record
after binding. `--exit-on-stdin-close` enables the explicit owner-pipe contract;
both flags are off for an ordinary external service.

The lifecycle tests use temporary workspaces and mocked endpoints. To additionally
exercise the real Swift-to-Python launch, reuse, and shutdown path without real
photos or model calls, run from the repository:

```bash
LATENT_TEST_PYTHON="$PWD/.venv/bin/python" PYTHONPATH="$PWD/src" \
  scripts/test-macos.sh -c release
```

## Current interaction

- The sidebar has two sections.
  Library holds Imports, Starred, Editing, a collapsible Timeline with Year / Month / Day navigation, and Sequences with both folders and saved sequences.
  Tools holds Visual motifs, Time-lapses, and Locations.
- Clicking Timeline opens the whole library; the footer provides Trash and sequence or folder creation.
- Months and dates are newest first, month rows show their total photo count, and the current date's year and month expand automatically.
- Cmd-click toggles individual photos; Shift-click selects the contiguous range from the selection anchor in displayed order, and Cmd-Shift-click adds that range to the current selection.
- Clicking one of several selected photos keeps the others until the mouse button is released, so the selection can be dragged.
- Number keys 1 through 5 rate the selected gallery photos or the current inline preview; 0 clears the rating.
- Q toggles the green Pick flag; R clears an existing Pick on the first press and marks Reject on the next press, or marks Reject immediately when the photo is not picked.
  U clears the flag.
- Pick and Reject are independent of ratings and never delete archive files.
- Shift with a rating or flag key also opens the next photo.
  A turns auto-advance on, which does the same without Shift.
  Only a new mark on a single photo moves on, and a held key grades one photo.
- Cmd-Z and Shift-Cmd-Z undo and redo ratings, flags, captions, and pasted develop settings, also after the gallery changed.
  One key press on several photos is one step, and each photo gets its own earlier value back.
  In the Develop view the same history includes the settings of the open photo.
  Text fields keep their own undo, and closing Latent clears the history.
- W and E or the left and right arrow keys move to the previous or next photo in either the gallery or preview.
  The up and down arrow keys move within a gallery column; Page Up, Page Down, Home, and End also work.
  Shift with any of them extends the gallery selection.
  Option with the left or right arrow opens the previous or next date.
- Cmd-A selects the loaded photos and says when more are not loaded yet; Escape returns to one selected photo.
- Back and Forward (Cmd-[ and Cmd-]) return to an earlier gallery with its selected photo, preview, and filters.
- Refreshing, moving photos to Trash, and saving in a filtered gallery keep the loaded photos and the position.
- Right-click a photo in the gallery, preview, or Develop view for its actions.
  The menu acts on the whole selection only when it opens on a selected photo.
- Drag selected photos onto a sequence in the sidebar to add them; Escape cancels the drag.
- View > Show Only narrows the current photos to unmarked, picked, rejected, or starred ones (Option-Cmd-1 to 5).
- Help > Keyboard Shortcuts, or the question mark key, lists every shortcut.
- Captions save with Save or Return; a successful save returns keyboard focus to photo review.
  Choosing another photo also saves the typed text, and Escape brings the saved caption back.
  Wide windows keep the caption field in the bottom bar, while compact windows open a small editor above it.
  The Edit in PhotoLab action downloads the selection into a persistent editing batch.
- The [archived-photo editing workflow](archived-photo-editing.md) covers PhotoLab handoff, completion review, uploads, and local retention.
- Masonry columns adapt to available width with a default minimum column width of 224 points.
- Photo height follows its oriented preview dimensions; there is no square crop, fixed image height, or aspect-fill rendering.
- Every photo displays its filename and capture date, with its rating at the right edge.
  A selected photo has a ring outside its edge, so the ring never covers the picture; a rejected photo is dimmed.
  The bottom review bar keeps the selected filename, shooting summary, ratings, flags, caption, and photo actions in stable positions.
  Copy source path, sequence ordering, sequence removal, and Trash are available in Photo actions.
- The transparent title area contains the name and count of the current view, the global search field, and the previous, next, and preview buttons.
  A row below it appears only for active filters, a smart Sequence, a search order, or an open import.
  Short confirmations appear just above the review bar.
- Search submits on Return and offers Most similar, Least similar, or More variety ordering for text queries, reference images, and stored-photo similarity.
- The filter button beside search combines inclusive capture-date bounds, a minimum rating, Starred or not starred, and Pick / Reject / Unmarked flags.
- Structured filters work without a query and restrict eligible photos before semantic ranking when combined with text, an image, or Find similar.
- The image button or a file dropped onto search accepts a local image, including phone JPEGs or HEICs, and optional text refines the image query.
- A local ImageIO conversion applies orientation, limits the preview to 512 pixels and 1 MiB, and omits original GPS, capture-time, and camera metadata before the server sends it to Gemini.
- Least similar selects the lowest cosine scores across the entire indexed library; switching order reuses the same cached query vector.
- Find similar uses local image vectors, and large date galleries append 250 photos at a time.
- Clicking a Timeline year, month or day displays all photos in that period, with pagination and restart restoration preserving the selected scope.
- Timeline disclosure arrows expand and collapse the sidebar independently of the selected gallery.
- Space, Return, or a double-click opens a proportional cached preview in the main image area above the review bar, keeping the sidebar, title, and search visible.
- Pinch or Option-scroll over the preview to zoom around the pointer, from Fit up to 8 times the fitted size.
- Double-click the preview to switch between 2 times the fitted size and Fit; the footer also provides zoom buttons, and the value between them returns to Fit.
- Drag or scroll a zoomed preview to pan within the image bounds; smaller image axes stay centered.
- Z switches between Fit and 2 times the fitted size, and Cmd-plus, Cmd-minus, and Cmd-0 zoom the open photo.
- Zoom and position stay the same on the next photo, so a series can be compared at one spot; closing the preview returns to Fit.
- At Fit, a two-finger sideways swipe opens the next or previous photo, and pinching in closes the preview.
- Previewing several selected photos pages only through those, and they stay selected afterwards.
  Ratings, flags, and other actions in the preview apply to the photo on screen.
- Preview scrolling does not move the retained gallery.
- Space toggles back to the gallery, Escape closes the preview, and W/E or left/right arrow keys move through it.
- Next in a Library or Starred preview loads the next page at the 250-photo boundary, keeping the current photo visible until it succeeds.
- A failed preview page offers explicit retry, and closing the preview or changing results cancels its pending navigation.
- Search, similar-photo, and ordinary Sequence previews remain within their finite result sets; filtered galleries and smart Sequences load additional pages when needed.
- Sequences support creation, names, notes, adding photos, moving photos earlier or later, and removing references from a sequence.
- **Delete sequence** is available in the sidebar and Sequences manager context menus, with a confirmation that leaves originals, annotations and editing files intact.
- Deleting the currently displayed sequence returns to its containing folder; a newer navigation choice is preserved if the deletion is still pending.
- Sequence folders support arbitrary nesting, with native disclosure controls and expansion state saved separately for each library.
- All Sequences and folder views display an expandable tree with indentation, branch guides, and empty-folder drop targets.
  Each sequence row shows its first five photos.
- Main-view and sidebar disclosure controls share the same saved expansion state; breadcrumbs can focus any subtree.
- Drag a sequence or folder onto a folder in either view to move it; drop on Sequences or All sequences to move it to the root.
- Drag payloads retain their library identity, and moves reject missing items, invalid destinations, and folder cycles.
- **New folder**, **Rename**, and **Move to** are available through context menus; the manager also has creation buttons.
- **Move to** browses destinations one level at a time and excludes a folder's own descendants.
- **Remove folder** promotes its subfolders and sequences to the parent after confirmation, preserving all sequence items.
- The **Add to sequence** menu follows the same folder hierarchy, and new-sequence drafts retain their chosen destination.
- New sequence captures every selected photo in displayed order when the sheet opens and retains that selection across dismissal, changes in gallery selection, and partial-save retries.
- Smart Sequences save structured filters in any Sequence folder and update their matching photos when ratings or flags change.
- Cmd-Backspace or Photo actions > Move selected photos to Trash opens a confirmation before moving originals to Latent Trash; the sidebar Trash button provides Restore.

Cmd-F selects the search text, Cmd-R refreshes the library, and Cmd-plus / Cmd-minus or a pinch adjust the minimum thumbnail width in the gallery.
The selected photo, or the one in the middle, stays in place when the thumbnail size changes.
The View, Photo, and Go menus expose the same commands.
The search field uses AppKit first-responder handling because the initial SwiftUI toolbar implementation did not reliably transfer focus from the gallery.
Gallery shortcuts leave search and caption text entry, sheets, and Editing controls to their normal keyboard handling.

## Photos on a cloud drive

An original on aDrive or Google Drive stays there until the user needs it.
Latent reads it through CloudDrive2's API and gets a photo on screen in three steps.

1. The preview shows the 512 px contact image, which is always on this Mac.
   While paging, the photo before stays for at most 120 ms, so there is no spinner between two photos and an old photo never passes for a new one.
2. After 140 ms on the same photo, the service fetches the large preview, then those of the next two photos and the previous one.
   For a RAW file it reads only the camera's embedded preview, whose place in the file is in the catalog.
   For a JPEG it asks the drive for its own preview.
   The footer says when a sharper preview is loading, and offers **Try again** when it fails.
3. The whole RAW file is downloaded only for Develop.
   View > **Download RAW of Viewed Cloud Photos** also starts it after three seconds on one photo; it is on by default.
   Photo actions > **Download RAW to this Mac** downloads up to 500 selected photos in the background, as far as the `originals` budget allows.

A RAW download uses two connections and 4 MiB parts, and Develop shows its size, speed, and time left.
Each finished part is recorded, so a dropped connection, an expired link, or a restart continues instead of starting again.
The photo on screen takes the connections from background downloads at once.
A finished copy is compared with the drive's hash before it opens.

Measured through the mounts on 2026-12-27, aDrive needed about 5 seconds before the first byte of a cold file, and a 41 MiB ARW took 17 to 38 seconds.
Google Drive needed 1.2 to 1.4 seconds before the first byte.
The API path was tested only against a stand-in drive (`tests/cloud_drive.py`), because an agent cannot read CloudDrive2's token.
The larger Google Drive preview, which Latent requests by changing the size in the preview link, also needs a check with a real account.

## Develop view

Press D, or choose **Develop** in the review bar, to edit the selected RAW photo.
The view replaces the preview and keeps the review bar, so ratings, flags, captions, and W/E paging work while editing.

- **Light:** exposure, contrast, highlights, shadows, whites, and blacks.
- **Color:** temperature, tint, vibrance, and saturation.
- **Detail:** sharpness and noise reduction.
- **Crop:** press C, or click the crop button, to crop and straighten.

The histogram above the controls shows the edited and cropped photo, and follows a slider while it moves.

In the crop tool, drag a handle to resize, or drag inside the crop to move it.
**Shape** keeps a ratio (original, 1:1, 3:2, 4:3, 5:4, or 16:9), and the button beside it swaps width and height.
**Straighten** turns the photo by up to 45 degrees each way, and makes the crop smaller where a corner would be empty.
Turning the photo back restores the size.
Return, Escape, or C closes the tool.

Click a value to type it, and double-click a setting's name to reset it.
In a value, the up and down arrow keys change it by one step, or by ten with Shift, and Escape leaves it without the typed text.
Cmd-Z and Shift-Cmd-Z undo and redo; one slider drag is one step.
Shift-Cmd-C copies the settings of a RAW photo, and Shift-Cmd-V pastes them to the open photo or to every selected RAW photo.
A crop belongs to its photo, so it is neither copied nor replaced.
Backslash shows the photo before the edits, with the same crop so that both pictures line up.
Double-click the photo for 1:1, where one photo pixel covers one screen pixel.
Escape closes the export panel first, then the view.

Edits save shortly after each change, and quitting waits for a save or an export that is still running.
If a save fails, the edit stays in the app and the panel offers **Save again**.
**Export…** (Shift-Cmd-E) writes a full-size HEIC (10-bit) or JPEG in Display P3 or sRGB, with the camera's EXIF data.
Exported files are named `<name>_Latent`, never replace an existing file, and are not imported as new photos.

### How it works

- `LatentDevelop` is a separate Swift module that draws on the GPU; pixels never pass through Python.
- Apple's RAW 9 engine demosaics, denoises, and sharpens.
  Latent's own Core Image kernels in `GradingKernels.swift` apply tone and color afterwards.
- The service copies each original into `<state-dir>/originals` before it opens, and copies the next two photos ahead of time.
  Copies are read-only and hash-checked, an interrupted copy resumes, and the oldest copies make room within the `originals` budget (8 GiB by default).
- One versioned recipe holds the settings.
  `DevelopRecipe.swift` and `latent/develop.py` must accept the same names and limits.
- A crop is stored as shares of the upright photo plus an angle, so it fits every size.
  Only a recipe with a crop is written as version 2; an older Latent refuses it instead of dropping the crop.
- A crop without an angle keeps the photo's own pixels.
  A turned one is resampled once, with linear filtering.
- When a frame shows the whole finished picture, the histogram counts a small copy of that frame.
  At 1:1 and in the crop tool it develops a small picture of its own.
  Counting runs on another queue, at most twenty times a second, and only for the newest edit.

- `DevelopShelf` keeps the photos that are ready to show: the open one, the next one, and up to four that were just left.
  Decoding a RAW file takes most of a second at any size on screen, so the next photo is developed while the current one is in view.
  Work ahead starts 150 ms after a photo opens, follows the direction of paging, and only uses an original that is already on this Mac.
  Photos that the view skips are not decoded.
- Each photo on the shelf keeps its fitted picture in its own graphics memory, 320 MB in total at most.
  The shelf empties 20 seconds after the develop view closes, and at once when macOS reports low memory.

Six macOS 27.0 behaviors shape this code, and each has a comment where it matters:

- RAW 9 returns a green cast unless the Core Image working space is extended linear sRGB.
- At half size or below, reading `outputImage` twice without changing a property halves the image again.
- Setting `scaleFactor`, even to the same value, decodes the photo again, which takes seconds.
- Core Image returns wrong values when it computes only part of the highlights and shadows guide, so the guide is always finished whole.
- Core Image holds about two decoded RAW photos for the whole process and drops older ones, also when their output is marked as cached.
- While Core Image decodes a RAW file, every other drawing in the same context waits, so each photo has its own context.

### Measured speed

Measured on 2026-12-24 on the Mac mini (M6, macOS 27.0) at a 2400-pixel fitted size, on an otherwise quiet Mac, with one 42-megapixel and one 60-megapixel Sony file already on this Mac:

| Action | Median | 95th percentile |
| --- | --- | --- |
| Exposure | 6-8 ms | 7-9 ms |
| Exposure with highlights and shadows in use | 14-15 ms | 16-18 ms |
| Shadows or vibrance | 4-6 ms | 5-8 ms |
| Temperature | 7-8 ms | 10-11 ms |
| Noise reduction | 12-16 ms | 16-26 ms |
| Moving the photo at 1:1 | 6-8 ms | 33-55 ms |

Opening a photo that was not developed ahead of time and drawing it took 0.8 to 1.3 seconds, the first 1:1 view 0.2 to 0.3 seconds, and a full-size HEIC export 2.1 to 3.4 seconds.
These times cover drawing into memory, not frame pacing on screen.
Heavy work in other apps makes them several times longer.

To measure slider changes on a copy of a RAW file, with the histogram running:

```sh
swift build --package-path macos -c release --product LatentDevelopBenchmark
"$(swift build --package-path macos -c release --show-bin-path)/LatentDevelopBenchmark" /path/to/copy.ARW 200
```

To measure opening and paging through several files, including how smooth a drag stays while the next photo is decoded:

```sh
"$(swift build --package-path macos -c release --show-bin-path)/LatentDevelopBenchmark" --open /path/to/copy-1.ARW /path/to/copy-2.ARW /path/to/copy-3.ARW
```

Measured on 2026-12-27 on the same Mac with four files of 42 and 61 megapixels, in a debug build of the app while other builds ran:

| Action | Before | After |
| --- | ---: | ---: |
| Page to the next RAW photo in the app, after 1.5 s on each, median | 965-1011 ms | 35-63 ms |
| Page through several RAW photos quickly, until the last one shows | 1.3-1.9 s | 26-32 ms |

The second row used photos that were still on the shelf.
A photo that was never developed still takes one full decode.

### Stable review controls and photo info

The gallery stays mounted beneath the inline preview, preserving its scroll position when Space returns to the same photo.
The review bar reserves a constant 80-point bottom region, with a 56-point glass control surface; selection, ratings, flags, and preview changes do not resize it.
The title and search stay in place in both gallery and preview, and the search field adapts to narrow windows without moving into the toolbar overflow.
Click Photo info or press Cmd-I to toggle a 312-point information card, initially above the bar.
It stays open through mouse selection, W/E navigation, ratings, and Space preview changes; Escape retains its existing preview-dismissal behavior.
Drag the card's header to place it anywhere on a connected display, including outside the library window.
The card is a nonactivating native panel, so dragging it does not take the gallery's keyboard focus or resize the photo canvas.
Its visibility and dragged position survive app restarts; disconnecting a display brings it back onto an available screen.
Right-click Photo info and choose **Reset info position** to return it to the gallery corner.
Cmd-I and the card's close button hide it without forgetting its position.
Multiple selections show common values or Multiple values, plus their combined file size.
Shooting settings and original image dimensions come only from EXIF already saved in the local catalog, with unavailable values labeled explicitly.
Opening info never downloads or probes an original photo, and the API exposes only shooting settings and dimensions from the cached EXIF object.
The application follows system light and dark appearance, using native materials for controls and an opaque photo canvas.
The compact caption editor also stays inside the main window; typing does not invoke gallery shortcuts, Return saves and closes it, and Escape closes it.

### Filters and smart Sequences

Starred means a rating greater than zero; Pick and Reject remain separate flags.
Opening filters from a selected Timeline period starts with that period's date bounds.
The applied filters persist while paging, refreshing, or recovering a disconnected service.
Selecting a different Timeline period, Starred, or another Sequence starts that destination's own scope.
Date bounds use complete editable date fields with calendar buttons; unchecked bounds mean any date.
An inverted date range disables Apply and saving a smart Sequence until corrected.

### Search history

The clock beside search opens the most recent 100 distinct text and reference-image queries for this library.
History retains the text, a small reference JPEG when present, filters, result order, and query embedding in the local workspace's `search-history.sqlite`.
It survives app and service restarts and begins with searches made after this update.
Reopening a saved query or changing only its filters or result order ranks the current library with its cached vector, without another Gemini request.
Submitting the same text or prepared reference image again also reuses the vector while it remains in history.
Changing the text or reference image creates a new query that can call Gemini.
History replay never silently calls the encoder if its record is missing or belongs to an incompatible model.
The remove button deletes that history entry, stored reference, and query vector; submitting it again can require a new API request.
Search results continue to reflect current ratings, flags, and available photos instead of a stale saved list.

### Saving smart Sequences

Choose **Save filters as smart sequence…** from the filter popover or **New smart sequence** from sequence creation controls.
The editor saves dates, minimum rating, Starred status, and flags, plus a name, note, and destination folder.
It does not save the natural-language query or reference image.
Membership is computed from the current catalog and annotations, including newly indexed photos that match the rules.
Smart Sequences cannot be manually reordered or have individual references added or removed; edit their rules or the photos' annotations instead.
Ordinary Sequences keep their explicit photo order and references.
**Update sequence links** resolves the current matching photos when projecting a smart Sequence to a folder.

### Recoverable photo deletion

Deletion moves each selected original into `.Latent Trash/<batch-id>/<original-relative-path>` on the same connected source.
The confirmation identifies the selected count and explains that originals move while editing copies remain.
The service checks the displayed library and photo identities before accepting the batch and verifies the original before moving it.
Trashed photos disappear from Timeline, search, Starred, and smart Sequence membership without deleting their ratings, captions, embeddings, or ordinary Sequence references.
Restore returns them to their original paths and makes those retained records available again.
Neither deletion nor restoration overwrites another file; a conflict remains visible for recovery.
Interrupted batches retain a manifest and can be resumed from Trash.
Working copies, finished exports, and adjacent sidecars are left in place.
There is no permanent-delete or empty-trash command in this release.

New editing batches put working RAWs, sidecars, and exports in `~/Pictures/Latent/<date>-<short-batch-id>/`.
Durable manifests remain in `~/Library/Application Support/Latent/workspace/editing/<batch-id>/manifest.json` and retain each batch's exact working folder.
The service's `--editing-dir` option changes where future batches are created, while existing batches remain at their saved locations.
The Editing view shows the path, Show folder opens it in Finder, and Open in PhotoLab opens the folder as a PhotoLab document so its browser can select the batch.
All editing data remains independent of the application bundle location.

Shared colors, spacing, and components live in `LatentStyle.swift`.
The larger sheets share one frame, `SheetFrame`, and every sheet follows the system appearance.
The canvas is a neutral gray, so it does not shift how a photo's color reads, and it stays opaque while standard sidebar, toolbar, sheet, and button treatments provide system materials and rounded controls.
No simulated glass shader, custom bounce animation, or webview is involved.
System components are intended to follow macOS appearance changes, but runtime testing has only covered macOS 26.6.2.
macOS 27 has not been tested locally.

### Saving ratings, flags, and captions

Rapid rating, flag, and caption saves are queued per photo, preserving the latest value for each field while earlier requests finish.
Navigation and sequence saves do not discard pending edits.
Starred invalidates its old page cursor and refreshes after queued saves finish, keeping photos and selection available during that refresh.

Pending fields are written to an atomic local draft before requests are sent.
The app stores drafts under `~/Library/Application Support/Latent/pending-edits/`, with a separate file for each settings suite.
`--annotation-drafts /absolute/path/to/drafts.json` selects an explicit file for isolated validation.
Only rating, flag, and caption edits use this queue; it does not queue archive transfers or sequence operations.
New drafts use version 2 to preserve flag fields, while existing version 1 drafts remain readable.
Ordinary pending saves use a compact progress indicator; failures and restored drafts retain the explicit recovery banner.

Failures and restored drafts require **Retry saving** and remain visible across navigation.
The pending-edits banner describes the retained edits without claiming that a healthy library is disconnected during startup.
An explicit **Discard pending edits** confirmation removes the draft; values already saved in the library remain.
If the draft cannot be written locally, the app retains the edit in memory, shows a persistent warning, and asks before ordinary quit because those edits would be lost on exit.
A process or system crash can still lose edits that could not reach disk.

Each replay verifies the library identity and each photo's provider, path, and fingerprint before the server writes any part of the batch.
A rebuilt catalog reusing an asset ID therefore cannot redirect a pending edit to another photo.
Requests stay within the service's 500-photo and 64 KiB body limits.
An older service must be updated before using these annotation checks; pending edits remain available when a request is rejected.

### Sequence and editing recovery

Sequence names and notes remain in a session draft when a sheet is closed, a save fails, or the service disconnects.
The sheet shows its own connection and save errors, and **Retry connection** does not resubmit a mutation.
Reopening the same sequence or ordered photo selection restores its draft; the disconnected library banner also provides **Resume draft**.
These sequence drafts last while the app is open, unlike the annotation drafts that also survive restart.
**Discard draft** removes unsaved text after confirmation and leaves any sequence or photo references already saved on the server intact.

Creation retries keep a stable UUID, send the current corrected fields, and reuse a sequence whose earlier response was lost.
After a partial save, retries write only fields the user changed and resume photo addition without creating another sequence.
Photo additions are chunked to the service's 100-photo and 64 KiB request limits while preserving selection order.
Each draft remains bound to its original library, and source-derived drafts use the identity that loaded the displayed content during reconnect.
Drafts with matching source keys in different libraries cannot coexist; the older draft must be saved or explicitly discarded before making another for that key.

The Editing sheet keeps the selected local-retention choice for the same reviewed file set when it closes or disconnects.
Editing remains available in the sidebar while disconnected, so the retained sheet can be reopened without sending requests.
Library navigation and editing mutations remain unavailable until the connection recovers.
Refreshing the review requires a new choice.
Before a retry, the app reads the current batch; the server checks the library and review revision again while accepting the action.
If an earlier action succeeded but its response was lost, **Check status** shows the current batch without automatically repeating preparation or transfer.
The existing upload verification and local-cleanup workflow remains in the editing service.

## Performance design

`NSCollectionView` reuses visible cells rather than constructing a view for every photo in the library.
Masonry geometry is rebuilt when the data or width changes, while viewport lookup uses a binary search within each column.
Appending a page preserves existing photo positions at the same width.
Changing results immediately discards obsolete layout geometry.
During a collection reload, item layout attributes are withheld until AppKit accepts the matching item count, including a smart Sequence becoming empty after an annotation change.
At end-display, cells clear their image, background, labels, selection styling and action, and accessibility identity, including while AppKit keeps the hidden item cached without calling `prepareForReuse`.
Later selection and annotation updates leave that retired presentation blank; redisplay restores current model data and loading without restarting an already active image request.
An item can also be released without another end-display callback while its view remains attached to the collection.
Its main-actor deinitializer retires and detaches only that already-loaded view and cancels its image consumer.
Image tasks keep the owner weak across contact and large-preview awaits, so outstanding image work cannot postpone this cleanup.
Composited GUI acceptance of the release cleanup passed before the October 3 activation.
Requests run asynchronously, navigation cancels obsolete work, and generation checks prevent late responses from replacing a newer gallery.

The image pipeline coalesces duplicate requests, limits local HTTP connections to six and ImageIO decode workers to four, and decodes off the main actor.
Decoded images use an explicit 128 MiB LRU budget.
Offscreen work is canceled, with a maximum 24-item prefetch lookahead.
The large preview loads the photos beside it after its own, two in the direction of paging and one behind.
The budget covers cached decoded images, not total process memory or images still retained by visible views.
The app uses an existing larger cached preview when available and otherwise displays the contact JPEG without fetching a RAW file.
The preview footer reports the pixels actually decoded and distinguishes contact previews from larger cached previews.
Preview zoom enlarges that cached image, with decoding still capped at 2048 pixels on the longest edge; it does not request the original file.

Measured on the real 25,793-photo catalog:

| Measurement | Observed |
| --- | ---: |
| Build full-catalog masonry geometry | 0.944 ms |
| Mean viewport lookup, 10,000 positions | 0.968 microseconds |
| First batch of 24 local contact JPEG fetches and decodes | 43.79 ms |
| Same 24 images from the decoded cache | 0.109 ms |
| Decoded cache after a 256-image stress pass | 133,640,192 bytes of 134,217,728 |
| Local similarity request, first / warm | 879.9 / 222.6 ms |

Whole-window measurements on 2026-12-27 with a copy of a 47,158-photo catalog, in a release build with no window on screen:

| Action | Before | After |
| --- | ---: | ---: |
| Select the next photo with 5,000 photos in the gallery, median | 19-21 ms | 2-3 ms |
| Load and show one more page of 250 photos, median | 71-81 ms | 18-21 ms |
| Show the next large preview, median | 37-70 ms | 34-39 ms |
| Scroll by 90 points, median / 95th percentile | 2.6-3.1 / 4.9-5.5 ms | 2.1-2.4 / 3.6-5.8 ms |

Reproduce them against a running service that holds a copy of a library:

```bash
LATENT_BENCHMARK_URL=http://127.0.0.1:8897 scripts/test-macos.sh --filter InteractionBenchmarks
```

These are component measurements, not a frame-rate result or a cold-filesystem benchmark.
The benchmark separately fetched the entire catalog in 21.18 seconds through 104 API pages; the application does not perform that full-catalog fetch at startup.
Provider latency for a new semantic query remains separate from native rendering speed.

Reproduce against a running loopback server:

```bash
swift run --package-path macos -c release LatentBenchmark http://127.0.0.1:8766
```

This benchmark reads the local catalog, local JPEG cache, and local similarity endpoint.
It does not call Gemini or access the original archive.

## Validation

```bash
scripts/test-macos.sh --filter GalleryOwnershipTests
scripts/test-macos.sh -c release
git diff --check
```

The October 4 validation copy passed 113 Swift Testing checks covering geometry, proportional sizing, pagination, API contracts, image cancellation and cache bounds, navigation races, service readiness and ownership, annotation persistence, and sheet recovery.
The actual repository checkout subsequently passed all 113 tests in 13 suites using Apple Swift 6.3.3; the package declares Swift tools version 6.2.
The earlier `sending 'item' risks causing data races` compile error at `Mutex(item)` was reproduced in this checkout and repaired with a private, release-only `@unchecked Sendable` test wrapper held by `Mutex`.
The wrapper exposes no access to `PhotoItem` state and preserves the deliberate detached final release, production actor isolation, and existing view-retirement assertions.
The initial isolated-copy workaround remains historical validation evidence.
The focused ownership run passed 2 tests in 1 suite, with both argument cases of the shared-image test passing.
The full Release run below includes the current Archive and Sequence-folder coverage.

| October 4 local run | Exact command from the repository root | Result |
| --- | --- | --- |
| Before repair | `scripts/test-macos.sh --filter GalleryOwnershipTests` | Compile failure reproduced, exit 1 |
| Focused after repair | `scripts/test-macos.sh --filter GalleryOwnershipTests` | 2 tests in 1 suite passed, exit 0 |
| Full after repair | `scripts/test-macos.sh -c release` | 113 tests in 13 suites passed, exit 0 |

The production release build compiles and is ad hoc signed successfully.
Annotation regressions include rapid per-photo edits, failures and retry, disk failure, interrupted requests and restoration, stale reads, Starred selection, concurrent sequence saves, and bounded bulk requests.
Sheet regressions cover offline startup, dismissal and reopening, repeated retries, partial and uncertain saves, corrected input, changed libraries, retained review choices, and obsolete responses.
Preview regressions cover Library and Starred page boundaries, coalesced input, dismissal and navigation races, failed-page retry, terminal pages, and clearing only the relevant error banner.
The GUI follow-up regressions cover reused-cell residue, obsolete layout attributes after shrinking or clearing results, offline Editing availability, and restored annotation status during the startup health check.
Two further regressions use a SwiftUI-hosted collection in a never-shown test window so AppKit installs its real scroll observers.
They exercise actual cell retirement, late state updates, empty results, restored results after resize, and redisplay with current annotations and selection.
They inspect cached view content as well as active items; they do not validate compositor pixels or the search error banner.
Three release regressions additionally cover a detached/inert orphan view with an unchanged selected sibling, an off-actor final release, and held contact/preview requests through the real shared image pipeline.
The image tests use generated PNGs on an owned loopback listener and require the surviving cell to finish its shared large-preview request.
The Python suite has 116 passing tests, including annotation identity checks, flag migration/import/export, image-query caching and validation, whole-index least-similar ranking, idempotent sequence creation, partial metadata updates, guarded editing actions, external working-folder recovery and cleanup, and concurrent first-workspace initialization.
The test script supplies the bundled Swift Testing framework paths when using Command Line Tools without full Xcode.

The 2026-10-01 native UI checks exercised semantic searches, both result orderings, mouse and keyboard photo selection, proportional preview navigation, similarity search, sequence creation/addition/reordering/renaming, restart persistence, date pagination, window resizing, and thumbnail resizing.
The rendered gallery was inspected at approximately 1291 x 949 and 972 x 692 points, including mixed landscape and portrait photos.
Sequence mutations used a separate temporary workspace on test port 8876.
The normal workspace was checked afterward and still contained zero sequences.
The temporary test service and test app are stopped after verification.
The normal app and the existing port-8766 library service can remain open for evaluation; Cmd-Q closes the app, and `tmux kill-session -t latent-library-server` stops that explicitly retained service.

The 2026-10-03 GUI run used 260 generated JPEGs and a separate catalog, embedding directory, workspace, settings suite, and annotation draft.
It verified offline recovery, explicit annotation retry and restart persistence, both preview page boundaries and retry, sequence partial-save recovery, uncertain editing-action reconciliation, Starred membership, and search navigation.
It found a retained card behind empty/error search results, an unavailable Editing row while offline, and misleading restored-edit status text.
Subsequent targeted retests passed two offline Editing reopens, reconnect, and accurate restored-edit wording with explicit annotation retry.
The stale card still survived empty/error searches, recovered results, and resize after the earlier layout, reuse, and end-display fixes.
Passive diagnostics and paired screenshots identified a live `PhotoCell` with the stale border/name/date beneath the collection after its item controller had deallocated.
The trace contained no later display or retirement callback after its last configuration; the exact caller that requested that temporary item was not captured.
Controller-release teardown and weak image-task ownership now have failing-before and passing-after regression coverage.
The subsequent targeted visual acceptance passed, and the gallery fix was activated on October 3.
Headless checks do not replace visual verification.
The run did not capture every intermediate delayed state or test the browser against this fixture, and independent sheet identity was tested with a separate draft because creating another photo-derived draft was disabled during the first save.

The October 4 workflow run reproduced the old modal-preview rating and Space-key failures before the change.
Its isolated 260-photo native fixture then verified inline preview, 1-5 ratings, Q/R transitions, W/E navigation, Space dismissal, and text entry without accidental grading.
The New sequence flow saved both selected photos through the actual sheet, and the API confirmed their order.
An oversized generated reference image exercised the native image picker, preparation, and all three search orderings with a stubbed provider; the encoder recorded only one image request across order changes.
Native regressions exercise actual Shift/Cmd mouse events, ordered multi-photo draft recovery, independent flags and ratings, and reference-image orientation and metadata removal.
After service activation, a generated 512-pixel image exercised a real Gemini query against all 25,793 indexed photos.
The three orders returned 100 results each, closest and least-similar were correctly sorted and disjoint, and varied order retained the first closest match.
Final read-only native checks against the real library verified the transparent search toolbar, inline preview, W/E navigation, and Space dismissal.
The Archive hierarchy follow-up passed a release build and native visual checks of independent month expansion, month totals, initial selection visibility, and date navigation across months and years.
The consistent pre-migration workspace backup is kept under `var/backups/workflow-qa-20261003/`.

The October 4 year/month navigation and Sequence deletion follow-up passed 137 Python tests and 117 native tests in 14 suites.
Its native fixture verified direct year and month selection, independent disclosure arrows, cancellation, confirmed deletion, and return to the containing folder while all six original-file hashes and the other sequence stayed unchanged.
The updated normal app displayed 7,536 photos for 2026 and 1,053 for August 2026, with 250-photo pagination.
The existing 25,793-photo catalog, saved sequences, editing batch and locations were preserved through service activation.
Pre-change catalog and workspace backups are kept under `var/backups/navigation-delete-20261004/`; the temporary app and service were stopped.

## Remaining scope

The app does not yet bundle a Python runtime or replace the backend in Swift.
The Develop view does not yet offer local adjustments, retouching, or copying settings between photos.
Cached previews and Curator results still use the camera's picture, not the edit.
Explicit ownership of a supplied Python runtime is supported as described above.
Grounded Curator notes (for any selected photo) and global Visual motifs are available directly in the native client alongside the existing web interface and CLI.
Future performance claims about continuous scrolling should use frame pacing and Instruments on the target machine, including memory pressure and cold-cache conditions.

The October 4 folder verification used an isolated synthetic workspace.
Native UI checks created `Projects / Travel / 2026 / Mountain study`, renamed Travel to Journeys, restored the expanded hierarchy after restarting the app, collapsed and reopened the parent, added photos through the nested menu, and moved the sequence through the destination picker without changing its photo contents.
Model tests cover 1,100 nested folders, sibling ordering, explicit JSON null when moving to the root, per-library expansion persistence, stale-library draft rejection, and ordered additions split into requests of at most 100 photos.
Backend tests additionally cover concurrent moves, cycle rejection, folder removal preserving item order, schema 3 migration, and non-recursive import/export at 1,100 levels.
The sidebar caps visual indentation to retain readable labels and shows a depth indicator beyond that point; the stored hierarchy and manager navigation have no fixed depth limit.

## Release credentials on the Mac mini

The Mac mini uses the Keychain profile `mac-mini-notary` for all products in the same developer team.
`APPLE_NOTARY_PROFILE=mac-mini-notary` is set in the machine's shell configuration.
The profile holds the existing app-specific password; no password belongs in this repository.
Check authentication without uploading an artifact:

```sh
xcrun notarytool history --keychain-profile "${APPLE_NOTARY_PROFILE:-mac-mini-notary}"
```

This credential check does not turn the local development build into a notarized distribution.
Standalone packaging, Developer ID signing, artifact submission, stapling, and distribution verification remain separate release work.
