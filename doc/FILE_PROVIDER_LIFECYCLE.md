# File Provider Lifecycle

The extension implements `NSFileProviderReplicatedExtension`. The system owns the
local file-provider storage and calls the extension when it needs metadata,
bytes, mutations, or enumeration.

## Rate limits

The [read retry policy](KDRIVE_API_MAPPING.md#retry-and-error-evidence) runs
inside one logical operation. Cancelling a download stops its current request
or sleep. A working-set poll propagates HTTP 429 immediately so the existing
transaction and watermark rules apply. Mutations remain single-attempt.

## Runtime Loading

Most callbacks begin by loading `FileProviderRuntime`:

1. Load the domain configuration from app group JSON.
2. Load the account-scoped OAuth token from keychain using the domain
   configuration's `accountIdentifier`.
3. Refresh that account's token when needed and possible.
4. Create `PotassiumKDriveService`.
5. Open `KDriveSnapshotSQLiteStore`.

If configuration or credentials are missing, the callback fails with a mapped
File Provider error. Runtime-loading and authentication failures are also
recorded as sanitized failure activity when the activity database can be opened.

## Desktop & Documents Known Folders

On macOS 15 or later, registered domains advertise support for Desktop and
Documents together. The app owns explicit claim/release controls and reads
`NSFileProviderDomain.replicatedKnownFolders` for live state; this state is not
stored in app-group JSON or SQLite.

The extension adopts `NSFileProviderKnownFolderSupporting` on macOS.
`getKnownFolderLocations` resolves the existing root-level kDrive directory
named `Private`, then resolves or creates its exact
`Private/<current Mac name>` child and returns `Desktop` and `Documents`
locations with that namespace as their shared parent. It returns locations only
for the folders requested by macOS. Missing, non-directory, or ambiguous
parents fail closed.

For compatibility, an active domain whose stored configuration predates the
machine namespace continues to return `Private` itself. Once released, the next
claim upgrades that domain to the machine namespace. The transition does not
move or delete remote data.

Apple's [`NSFileProviderKnownFolderSupporting`](https://developer.apple.com/documentation/fileprovider/nsfileproviderknownfoldersupporting)
documentation is the source of truth for this callback and transition behavior.

For encrypted domains, preflight requires a device root key, authenticated
remote synchronization, and safe known-folder ownership before claiming. A
legacy plaintext Potassium owner blocks the claim because safe migration is not
implemented. Once macOS consents, ordinary create and modify callbacks encrypt
each revision before its opaque object-store upload. The app reports transfer
phases without treating a successful claim as proof that every initial file
uploaded.

File Provider reuses existing directory children or creates them at those
locations, keeps its default binary-compatibility symlink behavior, and manages
the local known-folder transition. Ordinary enumeration and mutation callbacks
then synchronize their contents like other provider items.

## `item(for:)`

Purpose: resolve metadata for one item identifier.

Behavior:

- `.rootContainer` returns a synthetic `FileProviderItem` from
  `ProviderDomainConfiguration`.
- `.workingSet` is a virtual enumeration container, not a kDrive item. Metadata
  lookup returns `.noSuchItem` immediately without loading a runtime, making a
  remote request, or recording an expected failure activity.
- Other identifiers are parsed as `KDriveItemIdentifier`; only identifiers with
  a concrete kDrive file ID proceed to remote metadata lookup.
- The extension calls `PotassiumKDriveService.item(...)`, which uses
  `KDriveService.getFile(...)`.
- The result is wrapped as `FileProviderItem`.

SQLite: successful lookups do not update snapshots. The expected `.workingSet`
rejection is not written to the activity audit.

## `fetchContents`

Purpose: materialize file bytes for a file the system wants to open or download.

Behavior:

- Parse the File Provider item identifier into a kDrive file ID.
- Return a cancellable file-kind `Progress` immediately so Finder can present a
  download operation before runtime or network setup finishes.
- Wait for the shared content-transfer limiter. The extension permits one
  whole-file download, create upload, or replacement upload at a time.
- Fetch metadata and reject a requested content version that is no longer
  available. macOS receives `.versionNoLongerAvailable`; platforms where that
  File Provider error is unavailable receive the retryable `.cannotSynchronize`.
- Create `downloadFileOperation(...)`, attach its live URL session progress to
  the returned parent, and await its bytes.
- Fetch metadata again and reject bytes whose content version changed during
  the download.
- Write bytes to `manager.temporaryDirectoryURL()` using a unique temporary
  filename, then release the limiter permit. Remove the file if cancellation
  wins the completion race.
- Return the temporary URL and matching `FileProviderItem`.

SQLite: not touched. SQLite stores listing metadata only, not file contents.

## `createItem`

Purpose: create a new file or folder from a File Provider template.

Behavior:

- Resolve the parent File Provider identifier to a kDrive parent ID.
- For folders, call `createDirectory(...)`.
- For files, expose upload byte progress, read the provided contents with mapped
  storage where available, and call `uploadFileOperation(...)` under the shared
  transfer permit.
- Return the server-created `KDriveRemoteItem` as a `FileProviderItem`.

SQLite: not updated directly. Listing/change enumeration later reconciles the
server-created item into snapshots.

## `modifyItem`

Purpose: update contents, parent, name, or metadata for an existing item.

Behavior:

- If the plaintext item is moved to `.trashContainer`, apply other requested fields,
  call `trashItem(...)`, and return the managed item's metadata with the Trash parent
  and `userInfo.isTrashed=true`. A nil callback result asks the system to delete the
  local replica. If the edit preserved a conflict copy, trash both versions and return
  the local copy's identity/version. Do not republish trashed metadata into the active
  working set. `ModificationCallbackTests` covers the simple and combined-field paths.
- If `.contents` changed, expose upload byte progress, read the local contents
  URL with mapped storage where available, and call `replaceFileOperation(...)`
  under the shared transfer permit.
- If parent changed, call `moveItem(...)`; if the filename also changed, pass
  the new name in the move options.
- If only the filename changed, call `renameItem(...)`.
- Otherwise fetch latest metadata with `item(...)`.
- Return the server-updated item when one is available.

SQLite: not updated directly. Later enumeration/change sync reconciles metadata.

## `deleteItem`

Purpose: permanently remove an item already in trash.

Behavior:

- Parse the item ID.
- Call `deleteTrashedItem(...)`.
- Return success or a mapped error.

SQLite: not updated directly. Later trash/root/folder enumeration reconciles the
missing item.

## Contextual Actions

The extension plist declares four single-item background actions and the
extension adopts `NSFileProviderCustomAction`:

- add to or remove from kDrive favorites
- duplicate on kDrive
- restore from kDrive trash

Activation predicates use the item's `userInfo.isFavorite` and
`userInfo.isTrashed` values. Favorite changes refetch authoritative metadata.
Duplicate stays entirely server-side and refetches the resulting item. Restore
uses the original parent when it still exists and otherwise restores to the
drive root.

All direct actions use `FileProviderOperationLifecycle`. On success they remove
the affected parent snapshots, signal those parent enumerators, and signal the
working set. Restore additionally invalidates and signals trash. Sanitized
activity uses dedicated favorite, duplicate, and restore kinds.

The separate `potassiumProviderActions` UI extension presents Share kDrive Link
and Version History. See [Contextual Actions](CONTEXTUAL_ACTIONS.md).

## Progress and Cancellation

Every replicated-extension callback returns a parent `Progress` synchronously
and retains its Swift task until one terminal callback wins. Metadata-only work
uses one discrete unit. File work uses byte units, `.file` kind, the appropriate
upload/download operation kind, and the local URL when available.

The parent adopts potassiumChannel's live `URLSessionTask.progress` as a child.
Cancelling it cancels the retained Swift task and then the underlying request.
Success, failure, and cancellation are gated so File Provider completion
handlers run exactly once. Failed and cancelled progress remains incomplete.

Whole-file `Data` remains the transfer representation in 0.2.0. The shared
single-transfer permit bounds concurrent buffers, but one large file can still
determine peak memory. Streaming and upload sessions remain deferred.

## `enumerator(for:)`

Purpose: create an `NSFileProviderEnumerator` for a container.

Behavior:

- The extension returns `FileProviderEnumerator`.
- The enumerator later handles `enumerateItems`, `currentSyncAnchor`, and
  `enumerateChanges`.

SQLite: enumeration uses SQLite for metadata snapshots and advanced-listing
state. See [Listing And Versioning](LISTING_AND_VERSIONING.md).

## Materialization And Remote Discovery

`materializedItemsDidChange` acknowledges File Provider immediately and then
enumerates the system-owned materialized set in the background. The identifiers
and container flags are persisted in SQLite. The active extension performs a
domain-throttled working-set poll every 60 seconds and signals `.workingSet`
when it finds remote changes. Successful local mutations and contextual actions
invalidate affected cached snapshots, signal the corresponding root, trash, or
folder enumerators, and also signal `.workingSet`.

This release intentionally uses client polling only. File Provider can receive
updates late when the containing app and extension are suspended.

## Error Mapping

`providerError(...)` preserves existing `NSFileProviderError` values, maps URL
errors to `.serverUnreachable`, preserves Cocoa/File Provider errors, and wraps
unexpected errors as an XPC reply invalid error.

The extension uses the same mapping decision to create a sanitized activity
diagnostic. File Provider callback behavior stays unchanged: recording failures
is best-effort, database write errors are sent only to `OSLog`, and the original
mapped callback error is still returned to the system.

Generic failure activity is recorded at File Provider callback boundaries:

- metadata lookups
- content fetches
- creates, modifies, trashes, and deletes
- item enumeration, change enumeration, and sync-anchor lookup
- thumbnail requests
- runtime loading, snapshot invalidation, and enumerator signaling

Cancellations are not recorded as failures. Conflict-specific failures that
already have `conflict_events` rows, such as stale mutation blocks and failed
conflict-copy uploads, are not duplicated as generic failure activity.
