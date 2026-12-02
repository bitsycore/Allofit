import Foundation

// ResolvedChanges is a coalesced set of FSEvents changes whose filesystem
// lookups (stat) are already done, so merging it into an IndexState is pure
// in-memory bookkeeping. Built off the main thread by IndexState.resolve.
struct ResolvedChanges: Sendable {
	// fresh records for reported paths that exist and are indexable
	var upserts: [FileRecord] = []
	// reported paths that are gone (or no longer indexable: hidden, excluded)
	var removals: [String] = []
	// subtrees the kernel asked us to rescan (history lost / coalesced)
	var rescans: [String] = []
	// highest FSEvents id covered by this set of changes
	var maxEventId: UInt64 = 0
	// true when the end-of-replay marker was part of this set
	var historyDone = false
}

// IndexState is the in-memory index: the record array plus an id -> position
// lookup. Records are kept in no particular order (search results are sorted
// on demand), which lets removals swap the last element into the hole in O(1)
// instead of shifting the array and rebuilding the whole lookup.
//
// Indexing rules shared by the initial walk and live updates:
//   - a record is only kept if its parent directory is itself indexed (or it
//     is a root). That mirrors the walker skipping hidden directories,
//     package contents and exclusions without re-checking every ancestor.
//   - removing a directory removes everything below it (a folder moved to the
//     Trash only produces one FSEvents entry for the folder itself).
//   - a directory that appears (created, moved or renamed in) is rescanned,
//     since FSEvents does not report the entries moved along with it.
//
// Value type: callers own it on one thread (AppModel on main, the service
// under its lock).
struct IndexState {

	// all indexed entries, unordered
	// (chunked: snapshots are cheap and a change copies only one chunk)
	private(set) var records = RecordStore()
	// FileRecord.id -> position in records
	private var positions = PositionTable()
	// the folders of the entries, so new entries share them
	private var folders = FolderTable()

	// builds the state from a list of records, dropping duplicate paths
	init(inRecords: [FileRecord] = []) {
		positions = PositionTable(minimumCapacity: inRecords.count)
		for vRecord in inRecords where position(of: vRecord.id) == nil {
			records.append(sharingFolder(vRecord))
			positions.insert(vRecord.id, at: records.count - 1, in: records)
		}
	}

	// builds the state around a loaded store whose entries already share
	// inFolders. Duplicate paths (a damaged cache) are dropped.
	init(inStore: RecordStore, inFolders: [Folder]) {
		records = inStore
		for vFolder in inFolders {
			_ = folders.shared(vFolder)
		}
		positions = PositionTable(minimumCapacity: inStore.count)
		var vDuplicates: [Int] = []	// positions of second copies
		indexPositions(inDuplicates: &vDuplicates)
		if !vDuplicates.isEmpty {
			// the first copy of each path stays
			for vPos in vDuplicates.sorted(by: >) {
				records.removeSwapping(at: vPos)
			}
			positions = PositionTable(minimumCapacity: records.count)
			vDuplicates.removeAll()
			indexPositions(inDuplicates: &vDuplicates)
		}
	}

	// fills positions from the store, collecting the positions of entries
	// whose id was already seen
	private mutating func indexPositions(inDuplicates: inout [Int]) {
		for vChunkIndex in 0..<records.chunkCount {
			let vBase = vChunkIndex << RecordStore.kShift
			let vIds = records.chunk(at: vChunkIndex).ids
			for vI in 0..<vIds.count {
				if position(of: vIds[vI]) == nil {
					positions.insert(vIds[vI], at: vBase + vI, in: records)
				} else {
					inDuplicates.append(vBase + vI)
				}
			}
		}
	}

	// inRecord with its folder replaced by the shared one for that path
	private mutating func sharingFolder(_ inRecord: FileRecord) -> FileRecord {
		let vFolder = folders.shared(inRecord.folder)
		if vFolder === inRecord.folder { return inRecord }
		return inRecord.moved(toFolder: vFolder)
	}

	// number of indexed entries
	var count: Int { records.count }

	// true when the given absolute path is indexed
	func contains(inPath: String) -> Bool {
		return position(of: FileRecord.pathHash(inPath)) != nil
	}

	// number of folders the state keeps for sharing
	var folderCount: Int { folders.count }

	// position in records of the entry with id inId, if indexed
	func position(of inId: UInt64) -> Int? {
		return positions.position(of: inId, in: records)
	}

	// ===========================
	// MARK: Mutations
	// ===========================

	// inserts or replaces a record; returns true if the index changed
	@discardableResult
	mutating func upsert(_ inRecord: FileRecord) -> Bool {
		if let vPos = position(of: inRecord.id) {
			if records.isSame(at: vPos, as: inRecord) { return false }
			// same id, same path: the stored folder is the right one
			let vFolder = records.folder(at: vPos)
			records[vPos] = vFolder === inRecord.folder ? inRecord : inRecord.moved(toFolder: vFolder)
			return true
		}
		records.append(sharingFolder(inRecord))
		positions.insert(inRecord.id, at: records.count - 1, in: records)
		return true
	}

	// removes the records at the given positions (swap-with-last, O(k))
	private mutating func remove(inPositions: [Int]) {
		for vPos in inPositions.sorted(by: >) {
			// the table first, while it still agrees with the store: it
			// reads the ids of the entries it probes from there
			positions.remove(records.id(at: vPos), in: records)
			let vLast = records.count - 1
			if vPos != vLast {
				positions.move(records.id(at: vLast), to: vPos, in: records)
			}
			records.removeSwapping(at: vPos)
		}
	}

	// removes each path and, for directories, everything below it.
	// Returns the number of records removed.
	@discardableResult
	mutating func removeSubtrees(inPaths: [String]) -> Int {
		let vPositions = subtreePositions(inPaths: inPaths)
		remove(inPositions: Array(vPositions))
		return vPositions.count
	}

	// positions of the records removeSubtrees(inPaths:) would remove
	private func subtreePositions(inPaths: [String]) -> Set<Int> {
		var vPositions = Set<Int>()
		var vDirPrefixes: [String] = []
		for vPath in inPaths {
			guard let vPos = position(of: FileRecord.pathHash(vPath)) else { continue }
			vPositions.insert(vPos)
			if records.isDirectory(at: vPos) {
				vDirPrefixes.append(vPath)
			}
		}
		if !vDirPrefixes.isEmpty {
			vPositions.formUnion(records.positions(coveredBy: SubtreeMatcher(inRoots: vDirPrefixes)))
		}
		return vPositions
	}

	// number of records at or below inRoot, and at or below one of
	// inWithin's folders when given
	func count(inRoot: String, inWithin: SubtreeMatcher? = nil) -> Int {
		let vPositions = records.positions(coveredBy: SubtreeMatcher(inRoots: [inRoot]))
		guard let vWithin = inWithin else { return vPositions.count }
		return vPositions.reduce(0) { $0 + (vWithin.covers(inId: records.id(at: $1), inFolder: records.folder(at: $1)) ? 1 : 0) }
	}

	// replaces everything at and below each root with the given records
	// (the result of re-walking those subtrees). Subtrees of an offline
	// root of inGuard are left as they are, as are those of a protected
	// root the new records would wipe. Returns the roots spared that way.
	@discardableResult
	mutating func replaceSubtrees(inRoots: [String],
								  inRecords: [FileRecord],
								  inGuard: RootGuard = RootGuard()) -> [String] {
		var vRoots = inRoots
		var vRecords = inRecords
		var vSpared: [String] = []
		if !inGuard.isEmpty {
			// a walked folder of an offline root found nothing real
			vRoots.removeAll { inGuard.isOffline(inPath: $0) }
			for vProtected in inGuard.protected {
				let vTouching = vRoots.filter {
					RootGuard.isAtOrBelow(inPath: $0, inRoot: vProtected) || RootGuard.isAtOrBelow(inPath: vProtected, inRoot: $0)
				}
				guard !vTouching.isEmpty else { continue }
				let vReplaced = SubtreeMatcher(inRoots: vTouching)
				let vRootMatcher = SubtreeMatcher(inRoots: [vProtected])
				let vBefore = count(inRoot: vProtected)
				let vRemoved = count(inRoot: vProtected, inWithin: vReplaced)
				let vAdded = vRecords.filter { vRootMatcher.covers(inRecord: $0) && vReplaced.covers(inRecord: $0) }.count
				if RootGuard.isWipe(inBefore: vBefore, inAfter: vBefore - vRemoved + vAdded) {
					vSpared.append(vProtected)
					vRoots.removeAll { vTouching.contains($0) }
				}
			}
			if vRoots.count != inRoots.count {
				let vKept = SubtreeMatcher(inRoots: vRoots)
				vRecords.removeAll { !vKept.covers(inRecord: $0) }
			}
		}
		guard !vRoots.isEmpty else { return vSpared }
		remove(inPositions: records.positions(coveredBy: SubtreeMatcher(inRoots: vRoots)))
		for vRecord in vRecords {
			upsert(vRecord)
		}
		return vSpared
	}

	// merges resolved FSEvents changes. Returns whether anything changed,
	// the subtrees that must be (re)walked (kernel-requested rescans plus
	// directories that newly appeared) and the protected roots of inGuard
	// whose wipe was refused. inRoots are the configured roots, whose own
	// records are allowed without an indexed parent.
	mutating func apply(inChanges: ResolvedChanges,
						inRoots: Set<String>,
						inGuard: RootGuard = RootGuard())
		-> (changed: Bool, rescans: [String], newFolders: [String], spared: [String]) {
		var vChanged = false
		var vRescans: [String] = []
		var vNewFolders: [String] = []

		// removals first: a rename shows up as old path gone + new path present
		let (vRemovals, vSpared) = guardRemovals(inPaths: inChanges.removals, inGuard: inGuard)
		if !vRemovals.isEmpty {
			vChanged = removeSubtrees(inPaths: vRemovals) > 0 || vChanged
		}

		// parents before children, so a new folder and its new files arriving
		// in the same batch are accepted in one pass
		let vUpserts = inChanges.upserts.sorted { $0.folder.pathBytes.count < $1.folder.pathBytes.count }
		for vRecord in vUpserts {
			let vIsRoot = inRoots.contains(vRecord.fullPath)
			guard vIsRoot || position(of: vRecord.folder.id) != nil else { continue }
			let vIsNew = position(of: vRecord.id) == nil
			// a folder that just appeared is not added here: its walk adds
			// it (with its contents) once complete. Until then it looks
			// missing, so an interrupted walk is redone on the next launch
			// or replay instead of leaving a folder with partial contents.
			if vIsNew && vRecord.isDirectory {
				vNewFolders.append(vRecord.fullPath)
				continue
			}
			if upsert(vRecord) { vChanged = true }
		}

		// kernel rescans only for subtrees that belong to the index
		for vPath in inChanges.rescans where inRoots.contains(vPath) || contains(inPath: vPath) {
			vRescans.append(vPath)
		}
		let vMinimalRescans = SubtreeMatcher.minimalRoots(inPaths: vRescans)
		// a new folder inside a kernel rescan is walked by that rescan
		let vCovered = SubtreeMatcher(inRoots: vMinimalRescans)
		let vFolders = SubtreeMatcher.minimalRoots(inPaths: vNewFolders).filter { vFolder in
			!vMinimalRescans.contains(vFolder) && !vCovered.containsChild(inParentPath: (vFolder as NSString).deletingLastPathComponent)
		}
		return (vChanged, vMinimalRescans, vFolders, vSpared)
	}

	// drops the removals that would wipe a protected root of inGuard: the
	// root itself (or a folder above it), or a batch taking more than
	// RootGuard.kMaxRemovedShare of its entries. Returns the removals to
	// apply and the roots spared.
	private func guardRemovals(inPaths: [String], inGuard: RootGuard) -> (kept: [String], spared: [String]) {
		guard !inGuard.protected.isEmpty, !inPaths.isEmpty else { return (inPaths, []) }
		var vKept: [String] = []
		var vByRoot: [String: [String]] = [:]
		var vSpared = Set<String>()
		for vPath in inPaths {
			if let vRoot = inGuard.protectedRootRemoved(by: vPath) {
				if contains(inPath: vRoot) { vSpared.insert(vRoot) }
			} else if let vRoot = inGuard.protectedRoot(of: vPath) {
				vByRoot[vRoot, default: []].append(vPath)
			} else {
				vKept.append(vPath)
			}
		}
		for (vRoot, vPaths) in vByRoot {
			let vRemoved = subtreePositions(inPaths: vPaths).count
			if vRemoved >= RootGuard.kMinimumWipe {
				let vBefore = count(inRoot: vRoot)
				if RootGuard.isWipe(inBefore: vBefore, inAfter: vBefore - vRemoved) {
					vSpared.insert(vRoot)
					continue
				}
			}
			vKept.append(contentsOf: vPaths)
		}
		return (vKept, Array(vSpared))
	}

	// adds the records found by walking folders that just appeared. Nothing
	// below such a folder can be indexed yet (except entries upserted from
	// the same FSEvents batch, which upsert replaces), so unlike
	// replaceSubtrees no O(n) removal pass over the whole index is needed.
	mutating func mergeNewFolders(inRecords: [FileRecord]) {
		for vRecord in inRecords {
			upsert(vRecord)
		}
	}

	// drops records that fall outside the current configuration: excluded
	// paths, entries under removed roots, entries whose parent isn't indexed,
	// and hidden entries the walker would have skipped (content added by
	// older versions' live updates). Hidden means a dot-name anywhere, or a
	// hidden flag (inIsHidden, e.g. ~/Library) on a folder directly under a
	// root - deeper folders aren't stat'ed so a prune stays cheap even on
	// network roots. Run on load and after the roots/exclusions change.
	// Returns the number removed.
	@discardableResult
	mutating func prune(inRoots: Set<String>,
						inExclusions: ExclusionMatcher,
						inIsHidden: ((String) -> Bool)? = nil) -> Int {
		// Thanks to the parent rule, a record below an exclusion is dropped
		// with its excluded ancestor, so apart from roots only exact matches
		// need checking, by id. Everything is compared by path hash: no full
		// path is built except for the few folders directly under a root.
		let vRootIds = Set(inRoots.map { FileRecord.pathHash($0) })
		var vKept = Set<UInt64>()
		vKept.reserveCapacity(records.count)
		var vDrop: [Int] = []
		for vPos in positionsByDepth() {
			let vId = records.id(at: vPos)
			let vParentId = records.folder(at: vPos).id
			var vKeep: Bool
			if vRootIds.contains(vId) {
				// a root under an exclusion (rare): full check
				vKeep = !inExclusions.isExcluded(inPath: records[vPos].fullPath)
			} else {
				vKeep = vKept.contains(vParentId)
					&& records.nameBytes(at: vPos).first != UInt8(ascii: ".")
					&& !inExclusions.pathIds.contains(vId)
				if vKeep, records.isDirectory(at: vPos), vRootIds.contains(vParentId), let vCheck = inIsHidden {
					vKeep = !vCheck(records[vPos].fullPath)
				}
			}
			if vKeep {
				vKept.insert(vId)
			} else {
				vDrop.append(vPos)
			}
		}
		remove(inPositions: vDrop)
		return vDrop.count
	}

	// every position, shallow entries first (by parent path length), so a
	// parent is always visited before its children. A counting sort over
	// the lengths: linear, and no record is copied to compare.
	private func positionsByDepth() -> [Int] {
		var vLengths = [Int](repeating: 0, count: records.count)
		var vMaxLength = 0
		for vChunkIndex in 0..<records.chunkCount {
			let vBase = vChunkIndex << RecordStore.kShift
			let vFolders = records.chunk(at: vChunkIndex).folders
			for vI in 0..<vFolders.count {
				let vLength = vFolders[vI].pathBytes.count
				vLengths[vBase + vI] = vLength
				vMaxLength = max(vMaxLength, vLength)
			}
		}
		var vStarts = [Int](repeating: 0, count: vMaxLength + 2)
		for vLength in vLengths {
			vStarts[vLength + 1] += 1
		}
		for vI in 1..<vStarts.count {
			vStarts[vI] += vStarts[vI - 1]
		}
		var vOrder = [Int](repeating: 0, count: records.count)
		for (vPos, vLength) in vLengths.enumerated() {
			vOrder[vStarts[vLength]] = vPos
			vStarts[vLength] += 1
		}
		return vOrder
	}

	// returns a copy with array/dictionary capacity trimmed to the content.
	// Swift collections never shrink on their own, so after heavy churn
	// the slack can amount to hundreds of MB.
	func compacted() -> IndexState {
		var vResult = IndexState()
		vResult.records = records.compacted()
		vResult.positions = positions.compacted(in: vResult.records)
		// rebuilt from the entries (the folders of deleted entries go):
		// sweeping a copy of the table can't tell, since self still shares it
		for vChunkIndex in 0..<vResult.records.chunkCount {
			var vLast: Folder?
			for vFolder in vResult.records.chunk(at: vChunkIndex).folders where vFolder !== vLast {
				_ = vResult.folders.shared(vFolder)
				vLast = vFolder
			}
		}
		return vResult
	}

	// ===========================
	// MARK: Change resolution
	// ===========================

	// resolves raw FSEvents changes against the filesystem. Each unique path
	// is stat'ed once however many times it was reported (a multi-day replay
	// repeats hot files thousands of times). Changes below an offline root of
	// inGuard are dropped: its volume isn't mounted, so its files only look
	// gone. Safe to call on any thread.
	static func resolve(inChanges: [FSChange],
						inExclusions: ExclusionMatcher,
						inGuard: RootGuard = RootGuard(),
						inRoots: [String] = []) -> ResolvedChanges {
		var vResult = ResolvedChanges()
		var vSeen = Set<String>()
		var vRescanSeen = Set<String>()
		var vPaths: [String] = []
		for vChange in inChanges {
			vResult.maxEventId = max(vResult.maxEventId, UInt64(vChange.eventId))
			if vChange.isHistoryDone {
				vResult.historyDone = true
				continue
			}
			if vChange.isVolumeEvent || inGuard.isOffline(inPath: vChange.path) {
				continue
			}
			// inside a hidden folder (.git, .build, node caches...): nothing
			// there is indexed, so no stat and no rescan, just a removal
			// (a no-op unless the entry itself was indexed). Builds and
			// test runs churn such folders at thousands of files a second.
			if isInsideHiddenFolder(inPath: vChange.path, inRoots: inRoots) {
				if vSeen.insert(vChange.path).inserted {
					vResult.removals.append(vChange.path)
				}
				continue
			}
			if vChange.mustScanSubDirs {
				if !inExclusions.isExcluded(inPath: vChange.path), vRescanSeen.insert(vChange.path).inserted {
					vResult.rescans.append(vChange.path)
				}
				continue
			}
			if vSeen.insert(vChange.path).inserted {
				vPaths.append(vChange.path)
			}
		}

		// package check cache: the walker doesn't descend into bundles, so
		// changes inside a .app / .photoslibrary / ... are dropped as well
		var vPackageCache: [String: Bool] = [:]
		for vPath in vPaths {
			// per-path pool: the URL + resourceValues objects autorelease
			autoreleasepool {
				if inExclusions.isExcluded(inPath: vPath) {
					vResult.removals.append(vPath)
					return
				}
				let vUrl = URL(fileURLWithPath: vPath)
				let vParent = vUrl.deletingLastPathComponent().path
				let vInPackage: Bool
				if let vCached = vPackageCache[vParent] {
					vInPackage = vCached
				} else {
					let vValues = try? URL(fileURLWithPath: vParent, isDirectory: true)
						.resourceValues(forKeys: [.isPackageKey])
					vInPackage = vValues?.isPackage ?? false
					vPackageCache[vParent] = vInPackage
				}
				if !vInPackage, let vRecord = FileIndexer.makeRecord(inURL: vUrl, inSkipHidden: true) {
					vResult.upserts.append(vRecord)
				} else {
					// normalized form (no trailing slash) so it hashes like the record
					vResult.removals.append(vUrl.path)
				}
			}
		}
		return vResult
	}

	// true when inPath lies below a dot-named folder (or is dot-named
	// itself) somewhere under the deepest of inRoots holding it: such
	// entries are hidden and never indexed. The root's own path doesn't
	// count, so a root like ~/.config is indexed as usual. False when no
	// root holds inPath.
	static func isInsideHiddenFolder(inPath: String, inRoots: [String]) -> Bool {
		var vRoot: String?	// deepest root holding inPath
		for vCandidate in inRoots where RootGuard.isAtOrBelow(inPath: inPath, inRoot: vCandidate) {
			if vRoot == nil || vCandidate.utf8.count > vRoot!.utf8.count { vRoot = vCandidate }
		}
		guard let vFound = vRoot else { return false }
		let vRest = inPath.utf8.dropFirst(vFound == "/" ? 0 : vFound.utf8.count)
		var vAfterSlash = false	// previous byte was a "/"
		for vByte in vRest {
			if vAfterSlash && vByte == UInt8(ascii: ".") { return true }
			vAfterSlash = vByte == UInt8(ascii: "/")
		}
		return false
	}
}

// RecordStore scans by folder, shared by IndexState and snapshots
extension RecordStore {

	// positions of the records covered by inMatcher (the folders and
	// everything below them). Reads records in place, chunk by chunk, and
	// reuses the answer while consecutive records share a parent folder.
	// Reads the columns: no record is built.
	func positions(coveredBy inMatcher: SubtreeMatcher) -> [Int] {
		var vResult: [Int] = []
		var vLastFolder: Folder?
		var vLastInside = false
		for vChunkIndex in 0..<chunkCount {
			let vBase = vChunkIndex << RecordStore.kShift
			let vChunk = chunk(at: vChunkIndex)
			for vI in 0..<vChunk.count {
				let vFolder = vChunk.folders[vI]
				if vFolder !== vLastFolder {
					vLastInside = inMatcher.containsChild(inParentBytes: vFolder.pathBytes)
					vLastFolder = vFolder
				}
				if vLastInside || inMatcher.isRoot(inId: vChunk.ids[vI]) {
					vResult.append(vBase + vI)
				}
			}
		}
		return vResult
	}
}

// SubtreeMatcher answers "is this entry at or below one of these
// directories?" using byte-level prefix checks on the parent path, so the
// O(n) passes over the index don't allocate a full path per record.
// The folders are kept as a sorted list of non-nested "path/" prefixes, so
// a check is a binary search: removing thousands of folders at once (a
// test suite cleaning up) costs O(log k) per record instead of O(k).
struct SubtreeMatcher {

	// the byte "/"
	private static let kSlash: UInt8 = 0x2F

	// minimal folders as "path/" bytes ("/" alone for the root), sorted
	private let prefixes: [[UInt8]]
	// record ids of the folders themselves
	private let rootIds: Set<UInt64>

	// builds a matcher for the given directory paths
	init(inRoots: [String]) {
		let vRoots = inRoots.map(Self.normalized)
		rootIds = Set(vRoots.map { FileRecord.pathHash($0) })
		prefixes = Self.minimalPrefixes(inPaths: vRoots).map { $0.bytes }
	}

	// true when there is no folder to match
	var isEmpty: Bool { prefixes.isEmpty }

	// true if a record whose parent is inParentPath lies below a folder
	// (the folder's own record is matched by isRoot instead)
	func containsChild(inParentPath: String) -> Bool {
		guard !prefixes.isEmpty else { return false }
		var vParent = inParentPath
		return vParent.withUTF8 { containsChild(inParentBytes: $0) }
	}

	// containsChild on the parent path's bytes. The parent is below a
	// folder when "parent/" starts with "folder/". Among non-nested
	// prefixes, only the greatest one sorting at or before "parent/" can
	// be such a prefix (everything between a prefix and a string it starts
	// would start with it too, i.e. be nested in it).
	func containsChild(inParentBytes: UnsafeBufferPointer<UInt8>) -> Bool {
		guard !prefixes.isEmpty else { return false }
		var vLow = 0
		var vHigh = prefixes.count
		while vLow < vHigh {
			let vMid = (vLow + vHigh) / 2
			if Self.compare(inPrefix: prefixes[vMid], inParent: inParentBytes) <= 0 {
				vLow = vMid + 1
			} else {
				vHigh = vMid
			}
		}
		guard vLow > 0 else { return false }
		let vPrefix = prefixes[vLow - 1]
		guard vPrefix.count <= inParentBytes.count + 1 else { return false }
		for vI in 0..<vPrefix.count where vPrefix[vI] != Self.byte(at: vI, of: inParentBytes) {
			return false
		}
		return true
	}

	// true if the record is one of the folders itself
	func isRoot(inRecord: FileRecord) -> Bool {
		return rootIds.contains(inRecord.id)
	}

	// true if the record id is one of the folders'
	func isRoot(inId: UInt64) -> Bool {
		return rootIds.contains(inId)
	}

	// true if the record is one of the folders or lies below one
	func covers(inRecord: FileRecord) -> Bool {
		return isRoot(inRecord: inRecord) || containsChild(inParentBytes: inRecord.folder.pathBytes)
	}

	// covers for the entry of id inId in folder inFolder
	func covers(inId: UInt64, inFolder: Folder) -> Bool {
		return isRoot(inId: inId) || containsChild(inParentBytes: inFolder.pathBytes)
	}

	// removes duplicates and paths nested under another path of the list,
	// so overlapping subtrees are only walked once
	static func minimalRoots(inPaths: [String]) -> [String] {
		return minimalPrefixes(inPaths: inPaths.map(normalized)).map { $0.path }
	}

	// the non-nested paths among inPaths with their "path/" bytes, sorted
	// by those bytes: a path nested in another sorts right after it, so one
	// sweep comparing with the last kept path drops them all
	private static func minimalPrefixes(inPaths: [String]) -> [(path: String, bytes: [UInt8])] {
		let vSorted = Set(inPaths)
			.map { (path: $0, bytes: $0 == "/" ? [kSlash] : Array($0.utf8) + [kSlash]) }
			.sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
		var vResult: [(path: String, bytes: [UInt8])] = []
		for vEntry in vSorted {
			if let vLast = vResult.last, vEntry.bytes.starts(with: vLast.bytes) { continue }
			vResult.append(vEntry)
		}
		return vResult
	}

	// inPath without a trailing slash ("/" kept as is)
	private static func normalized(_ inPath: String) -> String {
		return (inPath.utf8.count > 1 && inPath.hasSuffix("/")) ? String(inPath.dropLast()) : inPath
	}

	// byte inIndex of "parent/" (the slash is virtual: no allocation)
	@inline(__always)
	private static func byte(at inIndex: Int, of inParent: UnsafeBufferPointer<UInt8>) -> UInt8 {
		return inIndex < inParent.count ? inParent[inIndex] : kSlash
	}

	// orders inPrefix against "parent/": negative, zero or positive
	private static func compare(inPrefix: [UInt8], inParent: UnsafeBufferPointer<UInt8>) -> Int {
		let vParentCount = inParent.count + 1
		let vCount = min(inPrefix.count, vParentCount)
		for vI in 0..<vCount {
			let vA = inPrefix[vI]
			let vB = byte(at: vI, of: inParent)
			if vA != vB { return vA < vB ? -1 : 1 }
		}
		return inPrefix.count - vParentCount
	}
}
