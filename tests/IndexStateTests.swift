import Foundation
import CoreServices
import Testing
@testable import Allofit

// Tests for the index bookkeeping rules (IndexState), stable ids, the
// top-N result selection and the cache file round trip.
@Suite("IndexState")
struct IndexStateTests {

	// shorthand for a file record at an absolute path
	static func file(_ inPath: String, size inSize: Int64 = 0) -> FileRecord {
		let vUrl = URL(fileURLWithPath: inPath)
		return FileRecord(
			name: vUrl.lastPathComponent,
			parentPath: vUrl.deletingLastPathComponent().path,
			size: inSize,
			dateCreated: Date(timeIntervalSince1970: 1),
			dateModified: Date(timeIntervalSince1970: 1),
			isDirectory: false
		)
	}

	// shorthand for a directory record at an absolute path
	static func dir(_ inPath: String) -> FileRecord {
		let vUrl = URL(fileURLWithPath: inPath)
		return FileRecord(
			name: vUrl.lastPathComponent,
			parentPath: vUrl.deletingLastPathComponent().path,
			size: 0,
			dateCreated: Date(timeIntervalSince1970: 1),
			dateModified: Date(timeIntervalSince1970: 1),
			isDirectory: true
		)
	}

	// sorted full paths of the state, for readable comparisons
	static func paths(_ inState: IndexState) -> [String] {
		return inState.records.map { $0.fullPath }.sorted()
	}

	// a small tree rooted at /r
	static func sampleState() -> IndexState {
		return IndexState(inRecords: [
			dir("/r"),
			dir("/r/a"),
			file("/r/a/1.txt"),
			dir("/r/a/b"),
			file("/r/a/b/2.txt"),
			file("/r/c.txt")
		])
	}

	@Test func idIsStableAndMatchesPathHash() {
		let vRecord = Self.file("/Users/me/x.txt")
		#expect(vRecord.id == FileRecord.pathHash("/Users/me/x.txt"))
		#expect(FileRecord.pathHash(inParent: "/", inName: "etc") == FileRecord.pathHash("/etc"))
	}

	@Test func duplicatesAreDropped() {
		let vState = IndexState(inRecords: [Self.file("/r/x"), Self.file("/r/x")])
		#expect(vState.count == 1)
	}

	@Test func removingADirectoryRemovesItsSubtree() {
		var vState = Self.sampleState()
		let vRemoved = vState.removeSubtrees(inPaths: ["/r/a"])
		#expect(vRemoved == 4)
		#expect(Self.paths(vState) == ["/r", "/r/c.txt"])
		// lookup stays consistent after swap-removal
		for (vPos, vRecord) in vState.records.enumerated() {
			#expect(vState.position(of: vRecord.id) == vPos)
		}
	}

	@Test func siblingWithSharedPrefixIsKept() {
		var vState = IndexState(inRecords: [Self.dir("/r"), Self.dir("/r/a"), Self.file("/r/a/x"), Self.file("/r/ab")])
		vState.removeSubtrees(inPaths: ["/r/a"])
		#expect(Self.paths(vState) == ["/r", "/r/ab"])
	}

	@Test func applyRequiresAnIndexedParentAndRescansNewFolders() {
		var vState = Self.sampleState()
		var vChanges = ResolvedChanges()
		vChanges.upserts = [
			Self.file("/r/a/new.txt"),           // parent indexed: accepted
			Self.file("/r/hidden/x.txt"),        // parent not indexed: dropped
			Self.dir("/r/moved"),                // new folder: accepted + rescanned
			Self.file("/r/moved/inside.txt")     // its parent arrives in the same batch
		]
		let vResult = vState.apply(inChanges: vChanges, inRoots: ["/r"])
		#expect(vResult.changed)
		#expect(vResult.newFolders == ["/r/moved"])
		#expect(vResult.rescans.isEmpty)
		#expect(vState.contains(inPath: "/r/a/new.txt"))
		#expect(!vState.contains(inPath: "/r/hidden/x.txt"))
		// the new folder and its content come from its walk, merged at once
		#expect(!vState.contains(inPath: "/r/moved"))
		#expect(!vState.contains(inPath: "/r/moved/inside.txt"))
		vState.mergeNewFolders(inRecords: [Self.dir("/r/moved"), Self.file("/r/moved/inside.txt")])
		#expect(vState.contains(inPath: "/r/moved/inside.txt"))
	}

	@Test func renameRemovesOldSubtree() {
		var vState = Self.sampleState()
		var vChanges = ResolvedChanges()
		vChanges.removals = ["/r/a"]
		vChanges.upserts = [Self.dir("/r/renamed")]
		let vResult = vState.apply(inChanges: vChanges, inRoots: ["/r"])
		#expect(!vState.contains(inPath: "/r/a/b/2.txt"))
		#expect(vResult.newFolders == ["/r/renamed"])
	}

	@Test func newFolderInsideKernelRescanIsWalkedOnce() {
		var vState = Self.sampleState()
		var vChanges = ResolvedChanges()
		vChanges.upserts = [Self.dir("/r/a/fresh")]
		vChanges.rescans = ["/r/a"]
		let vResult = vState.apply(inChanges: vChanges, inRoots: ["/r"])
		#expect(vResult.rescans == ["/r/a"])
		#expect(vResult.newFolders.isEmpty)
		// merging a new folder's walk only upserts (no removal pass)
		vState.mergeNewFolders(inRecords: [Self.dir("/r/a/fresh"), Self.file("/r/a/fresh/x.txt")])
		#expect(vState.contains(inPath: "/r/a/fresh/x.txt"))
		#expect(vState.contains(inPath: "/r/a/b/2.txt"))
	}

	@Test func fullSortMatchesComparatorForNumericKeys() {
		let vRecords = RecordStore((0..<3000).map { Self.file("/r/f\($0)", size: Int64(($0 * 7919) % 97)) })
		let vPositions = (0..<Int32(vRecords.count)).map { $0 }
		for vSort in [FileSortDescriptor.sizeAscending, .sizeDescending] {
			let vFull = ResultSorter.topPositions(inRecords: vRecords, inPositions: vPositions, inLimit: vRecords.count, inDescriptor: vSort)
			let vHeap = ResultSorter.topPositions(inRecords: vRecords, inPositions: vPositions, inLimit: 100, inDescriptor: vSort)
			#expect(Array(vFull.prefix(100)) == vHeap, "sort \(vSort.rawValue)")
		}
	}

	@Test func textSortsMatchTheirComparator() {
		// shared prefixes, case and accents (decomposed on disk), same names
		// in different folders, and names shorter than the 8-byte prefix
		let vNames = ["report_2024_final.txt", "report_2024_draft.txt", "Report_2024_a.txt", "a", "ab", "abc",
					  "Re\u{0301}sume\u{0301}.pdf", "résumé.doc", "zeta", "Zeta", "été", "eta", "readme"]
		let vFolders = ["/r/Alpha", "/r/alpha2", "/r/b\u{0301}", "/r/beta/sub", "/r/Beta"]
		var vRecords: [FileRecord] = []
		for (vI, vName) in vNames.enumerated() {
			for vFolder in vFolders where (vI + vFolder.count) % 2 == 0 || vName.count < 4 {
				vRecords.append(Self.file(vFolder + "/" + vName))
			}
		}
		let vStore = RecordStore(vRecords)
		let vPositions = (0..<Int32(vRecords.count)).map { $0 }
		for vSort in [FileSortDescriptor.nameAscending, .nameDescending, .pathAscending, .pathDescending] {
			let vFull = ResultSorter.sorted(inRecords: vStore, inPositions: vPositions, inDescriptor: vSort)
			// reference: String comparisons on the search forms, ties by id
			// (its low 32 bits first, like the sorter)
			let vDescending = vSort == .nameDescending || vSort == .pathDescending
			let vByPath = vSort == .pathAscending || vSort == .pathDescending
			let vReference = vPositions.sorted { vA, vB in
				let vRa = vRecords[Int(vA)]
				let vRb = vRecords[Int(vB)]
				if vByPath && vRa.parentLower != vRb.parentLower {
					return vDescending ? vRa.parentLower > vRb.parentLower : vRa.parentLower < vRb.parentLower
				}
				if vRa.nameLower != vRb.nameLower {
					return vDescending ? vRa.nameLower > vRb.nameLower : vRa.nameLower < vRb.nameLower
				}
				let vLowA = UInt32(truncatingIfNeeded: vRa.id)
				let vLowB = UInt32(truncatingIfNeeded: vRb.id)
				return vLowA != vLowB ? vLowA < vLowB : vRa.id < vRb.id
			}
			#expect(vFull == vReference, "sort \(vSort.rawValue)")
			// and the first rows agree with the complete order
			let vHeap = ResultSorter.topPositions(inRecords: vStore, inPositions: vPositions, inLimit: 7, inDescriptor: vSort)
			#expect(vHeap == Array(vReference.prefix(7)), "top \(vSort.rawValue)")
		}
	}

	@Test func sortStopsWhenCancelled() {
		let vRecords = RecordStore((0..<100_000).map { Self.file("/r/f\(($0 * 7919) % 100_003)") })
		let vPositions = (0..<Int32(vRecords.count)).map { $0 }
		for vSort in [FileSortDescriptor.nameAscending, .sizeDescending] {
			#expect(ResultSorter.sorted(inRecords: vRecords, inPositions: vPositions, inDescriptor: vSort,
										inIsCancelled: { true }) == nil)
			#expect(ResultSorter.sorted(inRecords: vRecords, inPositions: vPositions, inDescriptor: vSort)?.count == vRecords.count)
		}
	}

	@Test func changesInsideHiddenFoldersAreNotStatted() {
		let vRoots = ["/r", "/u/.config"]
		#expect(IndexState.isInsideHiddenFolder(inPath: "/r/p/.git/objects/ab/cd", inRoots: vRoots))
		#expect(IndexState.isInsideHiddenFolder(inPath: "/r/.DS_Store", inRoots: vRoots))
		#expect(!IndexState.isInsideHiddenFolder(inPath: "/r/p/a.b/c", inRoots: vRoots))
		// a dot-named root is indexed as usual, its hidden subfolders aren't
		#expect(!IndexState.isInsideHiddenFolder(inPath: "/u/.config/app/x", inRoots: vRoots))
		#expect(IndexState.isInsideHiddenFolder(inPath: "/u/.config/.cache/x", inRoots: vRoots))
		#expect(!IndexState.isInsideHiddenFolder(inPath: "/elsewhere/.git/x", inRoots: vRoots))
		#expect(IndexState.isInsideHiddenFolder(inPath: "/.Trash/x", inRoots: ["/"]))
		// rescans in there are dropped too (no walk of a .build folder)
		let vChanges = [
			FSChange(path: "/r/p/.build/debug/x.o", flags: 0, eventId: 1),
			FSChange(path: "/r/p/.build", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs), eventId: 2)
		]
		let vResolved = IndexState.resolve(inChanges: vChanges,
										   inExclusions: ExclusionMatcher(inExclusions: []),
										   inRoots: vRoots)
		#expect(vResolved.rescans.isEmpty)
		#expect(vResolved.upserts.isEmpty)
		#expect(Set(vResolved.removals) == ["/r/p/.build/debug/x.o", "/r/p/.build"])
	}

	@Test func caseOnlyRenameDropsTheOldSpelling() throws {
		let vDir = FileManager.default.temporaryDirectory.appendingPathComponent("allofit-case-\(UUID().uuidString)")
		try FileManager.default.createDirectory(at: vDir, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: vDir) }
		let vOld = vDir.appendingPathComponent("Report.txt")
		let vNew = vDir.appendingPathComponent("report.txt")
		try Data("x".utf8).write(to: vOld)
		try FileManager.default.moveItem(at: vOld, to: vNew)
		// the old spelling still opens on a case-insensitive volume, but must
		// not be re-added as a separate entry
		#expect(FileIndexer.makeRecord(inURL: vOld, inSkipHidden: true) == nil)
		#expect(FileIndexer.makeRecord(inURL: vNew, inSkipHidden: true)?.name == "report.txt")
	}

	@Test func unchangedUpsertIsNotAChange() {
		var vState = Self.sampleState()
		var vChanges = ResolvedChanges()
		vChanges.upserts = [Self.file("/r/c.txt")]
		#expect(!vState.apply(inChanges: vChanges, inRoots: ["/r"]).changed)
	}

	@Test func pruneDropsOrphansExclusionsAndOldRoots() {
		var vState = Self.sampleState()
		// orphan: parent /r/hidden is not indexed
		vState.upsert(Self.file("/r/hidden/x.txt"))
		// leftover of a root that is no longer configured
		vState.upsert(Self.dir("/old"))
		vState.upsert(Self.file("/old/y.txt"))
		let vRemoved = vState.prune(inRoots: ["/r"], inExclusions: ExclusionMatcher(inExclusions: ["/r/a/b"]))
		#expect(vRemoved == 5)
		#expect(Self.paths(vState) == ["/r", "/r/a", "/r/a/1.txt", "/r/c.txt"])
	}

	@Test func pruneDropsHiddenEntries() {
		var vState = Self.sampleState()
		vState.upsert(Self.dir("/r/Library"))
		vState.upsert(Self.file("/r/Library/deep.txt"))
		vState.upsert(Self.dir("/r/a/.git"))
		vState.upsert(Self.file("/r/a/.git/HEAD"))
		let vRemoved = vState.prune(
			inRoots: ["/r"],
			inExclusions: ExclusionMatcher(inExclusions: []),
			inIsHidden: { $0 == "/r/Library" }
		)
		#expect(vRemoved == 4)
		#expect(Self.paths(vState) == Self.paths(Self.sampleState()))
	}

	@Test func composedAndDecomposedNamesShareAnId() {
		let vComposed = Self.file("/r/Envoy\u{00E9}s.msf")
		let vDecomposed = Self.file("/r/Envoye\u{0301}s.msf")
		#expect(vComposed.id == vDecomposed.id)
		#expect(IndexState(inRecords: [vComposed, vDecomposed]).count == 1)
		#expect(FileRecord.pathHash("/r/Envoye\u{0301}s.msf") == vComposed.id)
	}

	@Test func replaceSubtreesSwapsContent() {
		var vState = Self.sampleState()
		vState.replaceSubtrees(inRoots: ["/r/a"], inRecords: [Self.dir("/r/a"), Self.file("/r/a/fresh.txt")])
		#expect(Self.paths(vState) == ["/r", "/r/a", "/r/a/fresh.txt", "/r/c.txt"])
	}

	@Test func rootsAreCanonicalized() {
		// /tmp is a symlink: FSEvents and the walker report /private/tmp
		#expect(VolumeManager.canonicalPath(inPath: "/tmp") == "/private/tmp")
		#expect(VolumeManager.canonicalPath(inPath: "/Users/") == "/Users")
		#expect(VolumeManager.canonicalPath(inPath: "/no/such/root/") == "/no/such/root")
	}

	@Test func recordStoreChunksAndCopiesOnWrite() {
		var vStore = RecordStore()
		let vTotal = RecordStore.kChunkSize * 2 + 10
		for vI in 0..<vTotal { vStore.append(Self.file("/r/f\(vI)")) }
		#expect(vStore.count == vTotal)
		#expect(vStore[RecordStore.kChunkSize].name == "f\(RecordStore.kChunkSize)")
		// a snapshot keeps its values when the original changes
		let vSnapshot = vStore
		vStore[5] = Self.file("/r/changed")
		#expect(vSnapshot[5].name == "f5")
		#expect(vStore[5].name == "changed")
		for _ in 0..<11 { vStore.removeLast() }
		#expect(vStore.count == RecordStore.kChunkSize * 2 - 1)
		#expect(vStore.last?.name == "f\(RecordStore.kChunkSize * 2 - 2)")
		// result lists read through the snapshot
		let vList = ResultList(inStore: vSnapshot, inPositions: [3, 1])
		#expect(vList.map(\.name) == ["f3", "f1"])
		#expect(vList.removing(inIds: [vSnapshot[3].id]).map(\.name) == ["f1"])
	}

	@Test func minimalRootsDropsNestedPaths() {
		let vRoots = SubtreeMatcher.minimalRoots(inPaths: ["/a/b", "/a", "/a b/c", "/a", "/c"])
		#expect(vRoots.sorted() == ["/a", "/a b/c", "/c"])
	}

	@Test func subtreeMatcherAgreesWithPrefixChecks() {
		// names chosen so that siblings share prefixes and sort around "/"
		let vNames = ["a", "b", "a b", "a-b", "a.b", "ab", "\u{00E9}", "a/b"]
		var vGenerator = SystemRandomNumberGenerator()
		func randomPath() -> String {
			let vDepth = Int.random(in: 1...4, using: &vGenerator)
			return "/" + (0..<vDepth).map { _ in vNames.randomElement(using: &vGenerator)! }.joined(separator: "/")
		}
		for _ in 0..<50 {
			let vFolders = (0..<Int.random(in: 1...40, using: &vGenerator)).map { _ in randomPath() }
			let vMatcher = SubtreeMatcher(inRoots: vFolders)
			for _ in 0..<200 {
				let vParent = randomPath()
				let vExpected = vFolders.contains { vParent == $0 || vParent.hasPrefix($0 + "/") }
				#expect(vMatcher.containsChild(inParentPath: vParent) == vExpected, "\(vParent) in \(vFolders)")
			}
		}
		#expect(SubtreeMatcher(inRoots: ["/"]).containsChild(inParentPath: "/anything"))
		#expect(SubtreeMatcher(inRoots: ["/a/"]).containsChild(inParentPath: "/a"))
		#expect(!SubtreeMatcher(inRoots: ["/a/b"]).containsChild(inParentPath: "/a/b-c"))
		#expect(!SubtreeMatcher(inRoots: []).containsChild(inParentPath: "/a"))
	}

	@Test func removingThousandsOfFoldersIsFast() {
		// a test suite deleting its 5,000 temp folders from a large index
		var vRecords: [FileRecord] = [Self.dir("/r")]
		for vI in 0..<5_000 {
			vRecords.append(Self.dir("/r/tmp\(vI)"))
			vRecords.append(Self.file("/r/tmp\(vI)/out.txt"))
		}
		for vI in 0..<200_000 {
			vRecords.append(Self.file("/r/src/f\(vI)"))
		}
		var vState = IndexState(inRecords: vRecords)
		var vChanges = ResolvedChanges()
		vChanges.removals = (0..<5_000).map { "/r/tmp\($0)" }
		let vStart = Date()
		_ = vState.apply(inChanges: vChanges, inRoots: ["/r"])
		let vSeconds = Date().timeIntervalSince(vStart)
		#expect(vState.count == 200_001)
		// was several seconds with one prefix check per folder per record
		#expect(vSeconds < 2, "took \(vSeconds) s")
	}

	@Test func pruneOfALargeIndexIsFast() {
		// 300,000 entries in 3,000 folders, one excluded folder
		var vRecords: [FileRecord] = [Self.dir("/r")]
		for vFolder in 0..<3_000 {
			vRecords.append(Self.dir("/r/d\(vFolder)"))
			for vFile in 0..<100 {
				vRecords.append(Self.file("/r/d\(vFolder)/f\(vFile)"))
			}
		}
		var vState = IndexState(inRecords: vRecords)
		let vStart = Date()
		let vRemoved = vState.prune(inRoots: ["/r"], inExclusions: ExclusionMatcher(inExclusions: ["/r/d7"]))
		let vSeconds = Date().timeIntervalSince(vStart)
		#expect(vRemoved == 101)
		#expect(vSeconds < 3, "took \(vSeconds) s")
	}

	@Test func topSelectionMatchesFullSort() {
		let vRecords = RecordStore((0..<5000).map { Self.file("/r/f\($0 % 977)-\($0).txt", size: Int64(($0 * 7919) % 1013)) })
		let vPositions = (0..<Int32(vRecords.count)).map { $0 }
		for vSort in FileSortDescriptor.allCases {
			let vTop = ResultSorter.top(inRecords: vRecords, inPositions: vPositions, inLimit: 100, inDescriptor: vSort)
			let vFull = ResultSorter.top(inRecords: vRecords, inPositions: vPositions, inLimit: vRecords.count, inDescriptor: vSort)
			#expect(vTop.map(\.id) == Array(vFull.prefix(100)).map(\.id), "sort \(vSort.rawValue)")
		}
	}

	@Test func cacheRoundTrip() throws {
		let vUrl = FileManager.default.temporaryDirectory
			.appendingPathComponent("allofit-test-\(UUID().uuidString).bin")
		defer { try? FileManager.default.removeItem(at: vUrl) }
		// several chunks, names with accents (both forms), upper case, a
		// garbage-holding arena (replaced and removed entries)
		var vState = IndexState(inRecords: [Self.dir("/r")])
		let vNames = ["Report.TXT", "re\u{0301}sume\u{0301}.pdf", "Été", "a", "ß.md", String(repeating: "x", count: 200)]
		for vI in 0..<(RecordStore.kChunkSize * 2 + 77) {
			vState.upsert(Self.file("/r/d\(vI % 50)/\(vNames[vI % vNames.count])-\(vI)", size: Int64(vI)))
		}
		for vI in 0..<50 { vState.upsert(Self.dir("/r/d\(vI)")) }
		vState.upsert(Self.file("/r/d3/Report.TXT-3", size: 999_999))
		vState.removeSubtrees(inPaths: ["/r/d7"])
		let vRecords = Array(vState.records)
		IndexStore.save(inStore: vState.records, inLastEventId: 42, to: vUrl)
		let vLoaded = try #require(IndexStore.load(from: vUrl))
		#expect(vLoaded.lastEventId == 42)
		#expect(Array(vLoaded.store) == vRecords)
		// the loaded state finds every entry and shares folders
		let vReloaded = vLoaded.makeState()
		#expect(vReloaded.count == vState.count)
		#expect(vReloaded.contains(inPath: "/r/d3/Report.TXT-3"))
		#expect(vReloaded.contains(inPath: "/r/d1/re\u{0301}sume\u{0301}.pdf-1"))
		#expect(vReloaded.contains(inPath: "/r/d1/résumé.pdf-1"))
		#expect(!vReloaded.contains(inPath: "/r/d7/a-7"))
		#expect(vLoaded.folders.count == 50 + 1)
	}

	@Test func legacyCacheStillLoads() throws {
		let vUrl = FileManager.default.temporaryDirectory
			.appendingPathComponent("allofit-test-\(UUID().uuidString).bin")
		defer { try? FileManager.default.removeItem(at: vUrl) }
		// version 2: [magic][2][payload size] + LZ4 of [event][count] and
		// whole records (id, size, created, modified as seconds since 1970,
		// flags, name, parent)
		var vPayload = Data()
		func u32(_ inV: UInt32) { var vV = inV.littleEndian; withUnsafeBytes(of: &vV) { vPayload.append(contentsOf: $0) } }
		func u64(_ inV: UInt64) { var vV = inV.littleEndian; withUnsafeBytes(of: &vV) { vPayload.append(contentsOf: $0) } }
		func text(_ inV: String) { u32(UInt32(inV.utf8.count)); vPayload.append(contentsOf: Array(inV.utf8)) }
		u64(77)
		u64(2)
		for (vName, vParent, vDir) in [("r", "/", true), ("Notes.txt", "/r", false)] {
			u64(0)
			u64(12)
			u64(Double(1_000).bitPattern)
			u64(Double(2_000).bitPattern)
			vPayload.append(vDir ? 1 : 0)
			text(vName)
			text(vParent)
		}
		let vCompressed = try (vPayload as NSData).compressed(using: .lz4) as Data
		var vFile = Data()
		var vHeader: [UInt32] = [0x415A_4C46, 2]
		vFile.append(Data(bytes: &vHeader, count: 8))
		var vSize = UInt64(vPayload.count)
		vFile.append(Data(bytes: &vSize, count: 8))
		vFile.append(vCompressed)
		try vFile.write(to: vUrl)
		let vLoaded = try #require(IndexStore.load(from: vUrl))
		#expect(vLoaded.lastEventId == 77)
		let vState = vLoaded.makeState()
		#expect(vState.contains(inPath: "/r/Notes.txt"))
		let vNotes = try #require(Array(vLoaded.store).first { $0.name == "Notes.txt" })
		#expect(vNotes.dateModified == Date(timeIntervalSince1970: 2_000))
		#expect(vNotes.size == 12)
		#expect(vNotes.nameLower == "notes.txt")
	}

	@Test func folderIdsMatchPathHashes() {
		for vParent in ["", "/", "/r", "/Users/Me/Été", "/u/cafe\u{0301}", "/x/日本"] {
			let vFolder = Folder(path: vParent)
			for vName in ["a.txt", "/", "Re\u{0301}sume\u{0301}", "résumé", "\u{0301}x", "日本語.md"] {
				#expect(vFolder.childId(inName: vName) == FileRecord.pathHash(inParent: vParent, inName: vName),
						"\(vParent) + \(vName)")
			}
		}
		#expect(Folder(path: "/u/cafe\u{0301}").lower == "/u/café")
	}

	@Test func columnStoreReplacesMovesAndCompacts() {
		var vStore = RecordStore()
		let vTotal = RecordStore.kChunkSize + 100
		for vI in 0..<vTotal { vStore.append(Self.file("/r/File\(vI).txt")) }
		let vSnapshot = vStore
		// a longer name, then the same name again (no new bytes)
		vStore[3] = Self.file("/r/" + String(repeating: "Long", count: 30))
		vStore[4] = Self.file("/r/File4.txt", size: 5)
		#expect(vStore[3].nameLower == String(repeating: "long", count: 30))
		#expect(vStore[4].size == 5)
		#expect(vSnapshot[3].name == "File3.txt")
		// moving the last entry into another chunk, then within a chunk
		let vLastId = vStore.id(at: vTotal - 1)
		#expect(vStore.removeSwapping(at: 10) == vLastId)
		#expect(vStore[10].name == "File\(vTotal - 1).txt")
		let vMoved = vStore.removeSwapping(at: RecordStore.kChunkSize + 2)
		#expect(vMoved == vStore.id(at: RecordStore.kChunkSize + 2))
		#expect(vStore.count == vTotal - 2)
		// many replacements leave garbage that compaction drops
		for vRound in 0..<40 {
			for vI in 0..<1000 { vStore[vI] = Self.file("/r/Round\(vRound)-\(vI).txt") }
		}
		#expect(vStore[999].name == "Round39-999.txt")
		let vCompact = vStore.compacted()
		#expect(Array(vCompact) == Array(vStore))
		#expect(vSnapshot[999].name == "File999.txt")
		// files created and deleted over and over while a window holds a
		// snapshot: the last chunk's arena can't be truncated in place, but
		// its garbage is reclaimed
		for vRound in 0..<3000 {
			let vHeld = vStore
			for vI in 0..<20 { vStore.append(Self.file("/r/temp-\(vRound)-\(vI)-with-a-long-name.tmp")) }
			for _ in 0..<20 { vStore.removeLast() }
			withExtendedLifetime(vHeld) {}
		}
		#expect(vStore.chunk(at: vStore.chunkCount - 1).arena.count < 1 << 20)
		#expect(Array(vStore.compacted()) == Array(vStore))
	}

	@Test func positionTableAgreesWithADictionary() {
		// random upserts and removals, enough to grow the table several
		// times and to exercise backward-shift deletion in long runs
		var vState = IndexState(inRecords: [Self.dir("/r")])
		var vExpected = Set<String>(["/r"])
		var vSeed: UInt64 = 42
		// deterministic pseudo-random numbers
		func next(_ inBound: Int) -> Int {
			vSeed = vSeed &* 6364136223846793005 &+ 1442695040888963407
			return Int((vSeed >> 33) % UInt64(inBound))
		}
		for vRound in 0..<20_000 {
			let vPath = "/r/f\(next(3000))"
			if next(3) == 0 {
				vState.removeSubtrees(inPaths: [vPath])
				vExpected.remove(vPath)
			} else {
				vState.upsert(Self.file(vPath, size: Int64(vRound)))
				vExpected.insert(vPath)
			}
		}
		#expect(Set(Self.paths(vState)) == vExpected)
		for (vPos, vRecord) in vState.records.enumerated() {
			#expect(vState.position(of: vRecord.id) == vPos)
		}
		for vI in 0..<3000 where !vExpected.contains("/r/f\(vI)") {
			#expect(!vState.contains(inPath: "/r/f\(vI)"))
		}
		let vCompact = vState.compacted()
		for (vPos, vRecord) in vCompact.records.enumerated() {
			#expect(vCompact.position(of: vRecord.id) == vPos)
		}
	}

	@Test func siblingsShareTheirFolder() {
		var vState = IndexState(inRecords: [Self.dir("/r"), Self.dir("/r/a")])
		vState.upsert(Self.file("/r/a/1.txt"))
		vState.upsert(Self.file("/r/a/2.txt"))
		vState.upsert(Self.file("/r/a/1.txt", size: 9))
		let vFolders = vState.records.filter { $0.parentPath == "/r/a" }.map(\.folder)
		#expect(vFolders.count == 2)
		#expect(vFolders[0] === vFolders[1])
		// folders of deleted entries are dropped when the state is compacted
		for vI in 0..<500 { vState.upsert(Self.file("/r/a/tmp\(vI)/x.txt")) }
		vState.removeSubtrees(inPaths: (0..<500).map { "/r/a/tmp\($0)/x.txt" })
		#expect(vState.compacted().folderCount == 3)	// "/", "/r", "/r/a"
	}

	// ===========================
	// MARK: Root guard
	// ===========================

	// a root /p holding a folder of inCount files, plus another root /r
	static func bigState(inCount: Int) -> IndexState {
		var vRecords = [dir("/p"), dir("/p/big"), file("/p/keep.txt")]
		for vI in 0..<inCount { vRecords.append(file("/p/big/f\(vI)")) }
		return IndexState(inRecords: vRecords + sampleState().records)
	}

	@Test func changesBelowAnOfflineRootAreIgnored() {
		// an unmounted share reports its root as gone
		let vChanges = [
			FSChange(path: "/p", flags: 0, eventId: 5),
			FSChange(path: "/p/big", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs), eventId: 6),
			FSChange(path: "/p", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagUnmount), eventId: 7)
		]
		let vResolved = IndexState.resolve(inChanges: vChanges,
										   inExclusions: ExclusionMatcher(inExclusions: []),
										   inGuard: RootGuard(inOffline: ["/p"]))
		#expect(vResolved.removals.isEmpty)
		#expect(vResolved.rescans.isEmpty)
		#expect(vResolved.maxEventId == 7)
	}

	@Test func rescanOfAnOfflineRootKeepsItsEntries() {
		var vState = Self.bigState(inCount: 10)
		let vBefore = vState.count
		vState.replaceSubtrees(inRoots: ["/p", "/r/a"], inRecords: [Self.dir("/r/a")], inGuard: RootGuard(inOffline: ["/p"]))
		// /p untouched, /r/a replaced
		#expect(vState.count == vBefore - 3)
		#expect(vState.contains(inPath: "/p/big/f9"))
		#expect(!vState.contains(inPath: "/r/a/1.txt"))
	}

	@Test func protectedRootRefusesAWipe() {
		var vState = Self.bigState(inCount: 200)
		let vBefore = vState.count
		let vGuard = RootGuard(inProtected: ["/p"])
		// the root itself
		var vChanges = ResolvedChanges()
		vChanges.removals = ["/p"]
		#expect(vState.apply(inChanges: vChanges, inRoots: ["/p", "/r"], inGuard: vGuard).spared == ["/p"])
		// almost all of it
		vChanges.removals = ["/p/big"]
		#expect(vState.apply(inChanges: vChanges, inRoots: ["/p", "/r"], inGuard: vGuard).spared == ["/p"])
		// a rescan finding nothing
		#expect(vState.replaceSubtrees(inRoots: ["/p"], inRecords: [Self.dir("/p")], inGuard: vGuard) == ["/p"])
		#expect(vState.count == vBefore)
		// unprotected roots change as usual
		vChanges.removals = ["/r/a"]
		#expect(vState.apply(inChanges: vChanges, inRoots: ["/p", "/r"], inGuard: vGuard).changed)
		#expect(!vState.contains(inPath: "/r/a/b/2.txt"))
	}

	@Test func protectedRootAcceptsPartialChanges() {
		var vState = Self.bigState(inCount: 200)
		let vGuard = RootGuard(inProtected: ["/p"])
		var vChanges = ResolvedChanges()
		vChanges.removals = (0..<150).map { "/p/big/f\($0)" }
		let vResult = vState.apply(inChanges: vChanges, inRoots: ["/p"], inGuard: vGuard)
		#expect(vResult.spared.isEmpty)
		#expect(vState.count(inRoot: "/p") == 53)
		// a small protected root can empty
		var vSmall = Self.bigState(inCount: 5)
		vChanges.removals = ["/p/big"]
		#expect(vSmall.apply(inChanges: vChanges, inRoots: ["/p"], inGuard: vGuard).spared.isEmpty)
		#expect(vSmall.count(inRoot: "/p") == 2)
	}

	@Test func reachabilityNeedsAMountedVolume() {
		#expect(VolumeManager.isReachable(inPath: "/Users"))
		#expect(!VolumeManager.isReachable(inPath: "/no/such/root"))
		#expect(!VolumeManager.isReachable(inPath: "/Volumes/NoSuchShare-Allofit"))
	}
}
