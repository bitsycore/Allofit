import Foundation
import CoreServices
import Darwin

// AllofitService is the headless runtime invoked by launchd when the binary
// is launched with the --service argument. It resumes from its cache (or
// builds an initial index), then listens to FSEvents and writes the cache to
// disk every few seconds.
//
// Holds a POSIX advisory lock on indexer.lock so a stray second instance
// (a leftover launchd job, or someone running --service manually) exits
// quietly instead of fighting for the cache file.
enum AllofitService {

	// Shared mutable state across the FSEvents callback queue and the
	// autosave loop. Wrapped in a class so closures capture by reference
	// and Swift 6's @Sendable closures can hold it cleanly. @unchecked
	// Sendable because every access goes through the NSLock below.
	private final class State: @unchecked Sendable {
		// the in-memory index (same rules as the GUI's built-in indexer)
		var index = IndexState()
		// true when the index changed since the last save
		var dirty: Bool = false
		// FSEvents id the index is complete up to. 0 while an initial walk
		// is in progress, so a partial cache saved mid-scan is never taken
		// for a complete one on the next start.
		var lastEventId: UInt64 = 0
		// guards every field above
		let lock = NSLock()
	}

	// runs the indexer/watcher loop forever (never returns)
	static func run() -> Never {
		// ensure files we create are world-readable (root daemon writes the
		// cache; the GUI runs as the user and must be able to read it)
		umask(0o022)
		NSLog("[Allofit] service starting (uid=\(getuid()))")

		// figure out whether we are the root daemon writing to /Library or
		// the user agent writing to ~/Library, then acquire the lock
		let vIsSystem = ProcessInfo.processInfo.environment["ALLOFIT_SYSTEM_INDEX"] == "1"
		let vLock = IndexerLock(path: IndexStore.lockURL(forSystem: vIsSystem).path)
		if !vLock.tryLock() {
			let vHolder = IndexerLock.readHolderPid(path: vLock.path).map(String.init) ?? "unknown"
			NSLog("[Allofit] another indexer is running (pid \(vHolder)), exiting")
			exit(0)
		}

		let vPrefs = Preferences.shared
		let vRoots = VolumeManager.effectiveRoots(inPreferences: vPrefs).map { $0.path }
		let vRootSet = Set(vRoots)
		let vMatcher = ExclusionMatcher(inExclusions: vPrefs.excludedPaths)
		let vProtected = vPrefs.protectedRoots
		// log the actual configuration so the user can verify owner-prefs sync
		// (root daemon reads from /Users/<owner>/Library/Preferences/...)
		NSLog("[Allofit] roots: %@", vRoots.joined(separator: ", "))
		NSLog("[Allofit] excluded paths (%d): %@",
			  vPrefs.excludedPaths.count,
			  vPrefs.excludedPaths.joined(separator: ", "))

		let vState = State()

		// fast resume: load the cache, drop what no longer matches the
		// configuration and replay FSEvents from the saved id. Only roots
		// missing from the cache are walked. Without a usable cache (none,
		// incomplete, or an id from another FSEvents database) every root
		// is walked from scratch.
		let vCurrentId = UInt64(FSEventsGetCurrentEventId())
		var vSinceId = vCurrentId
		var vToScan = vRoots
		// the loaded cache is let go before the prune: its store shares
		// chunks with the state, so each chunk the prune changes would
		// otherwise be copied
		var vResumed: (index: IndexState, eventId: UInt64, isLegacy: Bool)?
		do {
			if let vCache = IndexStore.load(), vCache.lastEventId > 0, vCache.lastEventId <= vCurrentId {
				vResumed = (vCache.makeState(), vCache.lastEventId, vCache.isLegacy)
			}
		}
		if var vIndex = vResumed?.index, let vEventId = vResumed?.eventId {
			let vIsLegacy = vResumed?.isLegacy ?? false
			vResumed = nil
			let vPruned = vIndex.prune(inRoots: vRootSet, inExclusions: vMatcher, inIsHidden: FileIndexer.isHidden)
			vToScan = vRoots.filter { !vIndex.contains(inPath: $0) }
			vSinceId = vEventId
			vState.index = vIndex
			// saves during the walk below keep the resume point: with 0, a
			// restart mid-walk would throw this cache away and rescan all
			vState.lastEventId = vEventId
			// an index read from the older format is saved again soon in
			// the current one
			vState.dirty = vPruned > 0 || vIsLegacy
			NSLog("[Allofit] resumed %d records from cache (%d pruned), replaying from event %llu",
				  vIndex.count, vPruned, vSinceId)
		}

		// periodic save loop, started before any walk so that a long initial
		// scan publishes partial progress for the GUI
		startAutosaveLoop(inState: vState)

		// walk whatever the cache doesn't cover. The batch callback runs in
		// its own autoreleasepool so the autoreleased NSURL / NSDate /
		// NSNumber from the enumeration don't pile up until the whole scan
		// finishes - on a million-file scan that peaked well over a gig.
		// (an unmounted root is walked by the volume check once it's back)
		vToScan.removeAll { !VolumeManager.isReachable(inPath: $0) }
		if !vToScan.isEmpty {
			for vRoot in vToScan {
				autoreleasepool {
					NSLog("[Allofit] scanning %@", vRoot)
					// the root's own entry goes in last: until then the root
					// looks missing, so a walk cut short (restart, crash) is
					// redone on the next start instead of counting as done
					let vRootId = FileRecord.pathHash(vRoot)
					var vRootRecord: FileRecord?
					FileIndexer.walkRoot(inRoot: URL(fileURLWithPath: vRoot), inExclusions: vMatcher) { vBatch in
						autoreleasepool {
							vState.lock.lock()
							for vRecord in vBatch {
								if vRecord.id == vRootId {
									vRootRecord = vRecord
								} else {
									vState.index.upsert(vRecord)
								}
							}
							vState.dirty = true
							vState.lock.unlock()
						}
					}
					if let vRecord = vRootRecord {
						vState.lock.lock()
						vState.index.upsert(vRecord)
						vState.lock.unlock()
					}
				}
			}
			vState.lock.lock()
			let vCount = vState.index.count
			vState.lock.unlock()
			NSLog("[Allofit] scan complete (%d entries)", vCount)
		}
		// the index is now complete up to vSinceId: replaying from there
		// fills in whatever happened during the walk
		vState.lock.lock()
		vState.lastEventId = vSinceId
		vState.dirty = true
		vState.lock.unlock()

		// FSEvents watcher. The callbacks of one stream run serially on
		// its dispatch queue, so resolve / apply / rescan never overlap.
		let vWatcher = FileWatcher()
		NSLog("[Allofit] starting FSEvents watcher on %d root(s)", vRoots.count)
		vWatcher.start(
			inRoots: vRoots,
			inSinceWhen: FSEventStreamEventId(vSinceId)
		) { vChanges in
			autoreleasepool {
				// stat() outside the lock so the autosave isn't blocked;
				// changes below an unmounted root are ignored (RootGuard)
				let vGuard = RootGuard.current(inRoots: vRoots, inProtected: vProtected,
											   inTouching: vChanges.map { $0.path })
				let vResolved = IndexState.resolve(inChanges: vChanges, inExclusions: vMatcher, inGuard: vGuard, inRoots: vRoots)
				vState.lock.lock()
				let vResult = vState.index.apply(inChanges: vResolved, inRoots: vRootSet, inGuard: vGuard)
				logKept(inRoots: vResult.spared)
				if vResult.changed { vState.dirty = true }
				// with no walk pending the batch is fully merged: advance the
				// saved event id now; otherwise only once the walks are in,
				// so a restart mid-walk replays the changes that caused them
				let vHasWalks = !vResult.rescans.isEmpty || !vResult.newFolders.isEmpty
				if !vHasWalks {
					vState.lastEventId = max(vState.lastEventId, vResolved.maxEventId)
				}
				vState.lock.unlock()
				if vResolved.historyDone {
					NSLog("[Allofit] FSEvents history replay done")
					vState.lock.lock()
					vState.dirty = true
					vState.lock.unlock()
				}
				guard vHasWalks else { return }

				// history lost (kernel rescans): replace those subtrees
				if !vResult.rescans.isEmpty {
					NSLog("[Allofit] rescanning %d subtree(s)", vResult.rescans.count)
					let vFresh = walk(inPaths: vResult.rescans, inExclusions: vMatcher)
					// checked after the walk: a share unmounted meanwhile looks empty
					let vAfter = RootGuard.current(inRoots: vRoots, inProtected: vProtected, inTouching: vResult.rescans)
					vState.lock.lock()
					logKept(inRoots: vState.index.replaceSubtrees(inRoots: vResult.rescans, inRecords: vFresh, inGuard: vAfter))
					vState.dirty = true
					vState.lock.unlock()
				}
				// folders that appeared (created, moved or renamed in)
				if !vResult.newFolders.isEmpty {
					let vFresh = walk(inPaths: vResult.newFolders, inExclusions: vMatcher)
					vState.lock.lock()
					vState.index.mergeNewFolders(inRecords: vFresh)
					vState.dirty = true
					vState.lock.unlock()
				}
				vState.lock.lock()
				vState.lastEventId = max(vState.lastEventId, vResolved.maxEventId)
				vState.lock.unlock()
			}
		}

		// drives and shares that come back are read again
		startVolumeCheck(inState: vState, inRoots: vRoots, inProtected: vProtected, inExclusions: vMatcher)

		// block forever on the runloop so launchd keeps us alive
		RunLoop.current.run()
		exit(0)
	}

	// logs the protected roots whose wipe was just refused
	private static func logKept(inRoots: [String]) {
		for vRoot in inRoots {
			NSLog("[Allofit] protected root %@: refused an update that would remove almost all of it", vRoot)
		}
	}

	// checks every kVolumeCheckSeconds which roots can be reached. A root
	// that comes back (its drive or share was mounted) is walked again: its
	// files may have changed while it was away, and changes made to a share
	// from other computers are never reported. Its entries were kept while
	// it was unreachable (RootGuard), so the walk replaces them.
	private static func startVolumeCheck(inState: State,
										 inRoots: [String],
										 inProtected: [String],
										 inExclusions: ExclusionMatcher) {
		let kVolumeCheckSeconds = 10
		DispatchQueue.global(qos: .utility).async {
			var vOffline = Set(inRoots.filter { !VolumeManager.isReachable(inPath: $0) })
			while true {
				sleep(UInt32(kVolumeCheckSeconds))
				autoreleasepool {
					let vNow = Set(inRoots.filter { !VolumeManager.isReachable(inPath: $0) })
					let vBack = vOffline.subtracting(vNow).sorted()
					vOffline = vNow
					guard !vBack.isEmpty else { return }
					NSLog("[Allofit] root(s) reachable again, re-reading: %@", vBack.joined(separator: ", "))
					let vFresh = walk(inPaths: vBack, inExclusions: inExclusions)
					let vGuard = RootGuard.current(inRoots: inRoots, inProtected: inProtected)
					inState.lock.lock()
					logKept(inRoots: inState.index.replaceSubtrees(inRoots: vBack, inRecords: vFresh, inGuard: vGuard))
					inState.dirty = true
					inState.lock.unlock()
				}
			}
		}
	}

	// walks the given subtrees, returning every indexable entry below them
	private static func walk(inPaths: [String], inExclusions: ExclusionMatcher) -> [FileRecord] {
		var vResult: [FileRecord] = []
		for vPath in inPaths {
			autoreleasepool {
				vResult.append(contentsOf: FileIndexer.indexRoot(
					inRoot: URL(fileURLWithPath: vPath),
					inExclusions: inExclusions
				))
			}
		}
		return vResult
	}

	// periodic save loop (background thread): checks every 3 s and saves
	// at most every 15 s, so new files reach the GUI within ~15 s.
	// Every N saves we also compact the in-memory containers so Swift's
	// Array/Dict capacity (which only grows on churn, never auto-shrinks)
	// doesn't drift into multi-GB territory after a day of heavy file
	// activity. RSS is logged each save so the trajectory is visible.
	//
	// CRITICAL: each iteration runs inside its own autoreleasepool. The
	// outer GCD block has an autorelease pool that drains when the block
	// returns - which for our `while true` never happens. Without an
	// inner pool, every save's autoreleased NSData (returned by
	// .compressed(using: .lz4) and friends) accumulates forever and the
	// daemon's RSS grows by tens of MB per save (500MB+/min in practice).
	private static func startAutosaveLoop(inState: State) {
		DispatchQueue.global(qos: .utility).async {
			let kCompactEvery = 20
			// minimum gap between two saves: a save writes the whole index
			// (~25 MB for 600k entries) and makes the app reload all of it,
			// so under constant file activity every 3 s was ~8 MB/s of disk
			// writes plus over a second of CPU per cycle across both processes
			let kMinSaveIntervalSeconds: TimeInterval = 15
			var vSavesSinceCompact = 0
			var vLastSaveAt = Date.distantPast
			while true {
				sleep(3)
				if Date().timeIntervalSince(vLastSaveAt) < kMinSaveIntervalSeconds { continue }
				autoreleasepool {
					inState.lock.lock()
					let vShouldSave = inState.dirty
					let vSnapshot = inState.index.records
					let vEventId = inState.lastEventId
					inState.dirty = false
					inState.lock.unlock()
					if !vShouldSave { return }
					NSLog("[Allofit] autosaving %d records (RSS %.1f MB)",
						  vSnapshot.count, processFootprintMB())
					if !IndexStore.save(inStore: vSnapshot, inLastEventId: vEventId) {
						// not written (disk full...): still unsaved, retried later
						inState.lock.lock()
						inState.dirty = true
						inState.lock.unlock()
					}
					vLastSaveAt = Date()
					vSavesSinceCompact += 1
					if vSavesSinceCompact >= kCompactEvery {
						vSavesSinceCompact = 0
						compact(inState: inState)
					}
				}
			}
		}
	}

	// replaces the index with a copy whose capacity matches its content,
	// releasing the slack accumulated by days of churn
	private static func compact(inState: State) {
		let vBefore = processFootprintMB()
		inState.lock.lock()
		inState.index = inState.index.compacted()
		let vCount = inState.index.count
		inState.lock.unlock()
		NSLog("[Allofit] compacted (%d records, RSS %.1f → %.1f MB)",
			  vCount, vBefore, processFootprintMB())
	}

	// resident-memory size in MB matching Activity Monitor's "Memory" column
	// on modern macOS (Catalina+). phys_footprint is the kernel's accounting
	// of pages owned by the task minus shared/clean pages.
	private static func processFootprintMB() -> Double {
		var vInfo = task_vm_info_data_t()
		var vCount = mach_msg_type_number_t(
			MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
		)
		let vResult = withUnsafeMutablePointer(to: &vInfo) { vPtr in
			vPtr.withMemoryRebound(to: integer_t.self, capacity: Int(vCount)) { vIntPtr in
				task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), vIntPtr, &vCount)
			}
		}
		if vResult == KERN_SUCCESS {
			return Double(vInfo.phys_footprint) / (1024.0 * 1024.0)
		}
		return -1
	}
}
