import Foundation
import CoreServices
import Compression

// IndexStore persists the file index to disk. It also stores the FSEvents
// event id at save time so the watcher can replay events that happened
// while the app was closed - the fast-resume mechanism analogous to how
// Everything reads the USN journal on launch.
//
// On-disk layout (version 3), little-endian:
//   header: [magic "AZLF" u32][version u32][lastEventId u64]
//           [recordCount u64][folderCount u32][chunkCount u32]
//   then folderCount... as blocks, each [method u8][rawSize u32]
//   [storedSize u32][bytes], method 0 = stored as is, 1 = LZ4:
//   - one folder block: { path length u32, path UTF-8 } per folder
//   - one block per RecordStore chunk, its columns back to back:
//     [count u32][arenaSize u32] folderIndex u32[n] size i64[n]
//     created f64[n] modified f64[n] (seconds since 2001) nameLength u16[n]
//     lowerLength u16[n] flags u8[n], then the arena: each name followed
//     by its search form when stored (see RecordChunk.lowerLengths)
// Chunks are compressed and decoded independently, in parallel, straight
// into RecordChunk columns: loading builds no string per entry and never
// holds the whole uncompressed index. Ids and folder search forms are
// recomputed on load (cheap, and a damaged id can't creep in).
// Version 2 (one LZ4 stream of whole records) is still read, to migrate.
enum IndexStore {

	// envelope magic: ASCII "AZLF" (bumped from v1 "ALOF")
	private static let kMagic: UInt32 = 0x415A_4C46
	// format version written - bump if the layout changes
	private static let kVersion: UInt32 = 3
	// the older format still read
	private static let kLegacyVersion: UInt32 = 2

	// the value loaded back from the cache
	struct LoadResult {
		// entries previously persisted
		let store: RecordStore
		// the folders the entries refer to
		let folders: [Folder]
		// last FSEvents event id known when the cache was written
		let lastEventId: UInt64
		// true when read from the older format: save it again soon, so the
		// next start loads the fast way
		var isLegacy = false

		// number of entries
		var count: Int { store.count }

		// the index state holding these entries
		func makeState() -> IndexState {
			return IndexState(inStore: store, inFolders: folders)
		}
	}

	// per-process cache location: the system-wide path when running as root
	// daemon (env var set by ServiceInstaller), otherwise the per-user path.
	static var cacheURL: URL {
		let vUseSystem = ProcessInfo.processInfo.environment["ALLOFIT_SYSTEM_INDEX"] == "1"
		return cacheURL(forSystem: vUseSystem)
	}

	// returns the cache URL for a specific scope. The GUI uses this to read
	// the system-wide cache when the root daemon owns the index.
	static func cacheURL(forSystem inSystem: Bool) -> URL {
		let vBase: URL
		if inSystem {
			vBase = URL(fileURLWithPath: "/Library/Application Support")
		} else {
			vBase = FileManager.default.urls(
				for: .applicationSupportDirectory,
				in: .userDomainMask
			).first!
		}
		// pure path computation (no disk access: it's called from views);
		// saveImpl creates the folder when it writes
		return vBase
			.appendingPathComponent("Allofit", isDirectory: true)
			.appendingPathComponent("index.bin")
	}

	// returns the URL appropriate for a given service mode
	static func cacheURL(forServiceMode inMode: Preferences.ServiceMode) -> URL {
		return cacheURL(forSystem: inMode == .rootDaemon)
	}

	// path of the indexer lock sentinel, alongside the cache
	static func lockURL(forSystem inSystem: Bool) -> URL {
		return cacheURL(forSystem: inSystem)
			.deletingLastPathComponent()
			.appendingPathComponent("indexer.lock")
	}

	// returns the on-disk size in bytes of the current cache file, or 0
	static func cacheFileSize(at inUrl: URL) -> Int64 {
		guard let vAttrs = try? FileManager.default.attributesOfItem(atPath: inUrl.path) else { return 0 }
		return (vAttrs[.size] as? NSNumber)?.int64Value ?? 0
	}

	// deletes the cache file at the given URL
	static func clearCache(at inUrl: URL) {
		try? FileManager.default.removeItem(at: inUrl)
	}

	// ===========================
	// MARK: Save / load
	// ===========================

	// writes the index and event id atomically to the default cacheURL.
	// Returns false when nothing was written (the caller keeps the changes
	// as unsaved)
	@discardableResult
	static func save(inStore: RecordStore, inLastEventId: UInt64) -> Bool {
		return save(inStore: inStore, inLastEventId: inLastEventId, to: cacheURL)
	}

	// writes the index and event id atomically to a specific URL.
	// Wrapped in autoreleasepool because every call autoreleases a few
	// Foundation objects - if the caller is a long-running block whose own
	// pool never drains, those would accumulate forever.
	@discardableResult
	static func save(inStore: RecordStore, inLastEventId: UInt64, to inUrl: URL) -> Bool {
		return autoreleasepool {
			guard let vData = encode(inStore: inStore, inLastEventId: inLastEventId) else { return false }
			return write(inData: vData, to: inUrl)
		}
	}

	// the cache file's bytes for inStore (version 3), or nil when a block
	// would exceed what the loader accepts (kMaxBlockBytes: only with tens
	// of millions of folders)
	static func encode(inStore: RecordStore, inLastEventId: UInt64) -> Data? {
		// the folder table: one index per distinct Folder. Siblings follow
		// each other in a chunk, so most entries reuse the previous answer.
		var vFolderIndex: [ObjectIdentifier: UInt32] = [:]	// folder -> its index
		var vFolders: [Folder] = []							// folders by index
		var vChunkFolders: [[UInt32]] = []					// folder index per entry, per chunk
		vChunkFolders.reserveCapacity(inStore.chunkCount)
		for vChunkIndex in 0..<inStore.chunkCount {
			let vColumn = inStore.chunk(at: vChunkIndex).folders
			var vIndices: [UInt32] = []
			vIndices.reserveCapacity(vColumn.count)
			var vLast: Folder?
			var vLastIndex: UInt32 = 0
			for vFolder in vColumn {
				if vFolder !== vLast {
					let vKey = ObjectIdentifier(vFolder)
					if let vFound = vFolderIndex[vKey] {
						vLastIndex = vFound
					} else {
						vLastIndex = UInt32(vFolders.count)
						vFolderIndex[vKey] = vLastIndex
						vFolders.append(vFolder)
					}
					vLast = vFolder
				}
				vIndices.append(vLastIndex)
			}
			vChunkFolders.append(vIndices)
		}

		// blocks built and compressed in parallel: the folders, then each chunk
		let vBlockCount = inStore.chunkCount + 1
		let vAllFolders = vFolders
		let vAllIndices = vChunkFolders
		var vBlocks = [Data?](repeating: nil, count: vBlockCount)
		vBlocks.withUnsafeMutableBufferPointer { vOut in
			// each iteration writes only its own slot
			nonisolated(unsafe) let vOutBase = vOut.baseAddress!
			DispatchQueue.concurrentPerform(iterations: vBlockCount) { vBlock in
				let vRaw = vBlock == 0
					? encodeFolders(inFolders: vAllFolders)
					: encodeChunk(inChunk: inStore.chunk(at: vBlock - 1), inFolderIndices: vAllIndices[vBlock - 1])
				(vOutBase + vBlock).pointee = vRaw.count <= kMaxBlockBytes ? block(of: vRaw) : nil
			}
		}
		guard vBlocks.allSatisfy({ $0 != nil }) else {
			NSLog("[Allofit] index too large for the cache format, not saved")
			return nil
		}

		var vFile = Data()
		vFile.reserveCapacity(32 + vBlocks.reduce(0) { $0 + ($1?.count ?? 0) })
		writeU32(into: &vFile, value: kMagic)
		writeU32(into: &vFile, value: kVersion)
		writeU64(into: &vFile, value: inLastEventId)
		writeU64(into: &vFile, value: UInt64(inStore.count))
		writeU32(into: &vFile, value: UInt32(vFolders.count))
		writeU32(into: &vFile, value: UInt32(inStore.chunkCount))
		for vBlock in vBlocks {
			vFile.append(vBlock!)
		}
		return vFile
	}

	// the folder block's content: each path's length and bytes
	private static func encodeFolders(inFolders: [Folder]) -> [UInt8] {
		var vOut: [UInt8] = []
		vOut.reserveCapacity(inFolders.count * 64)
		for vFolder in inFolders {
			appendU32(into: &vOut, value: UInt32(vFolder.pathBytes.count))
			vOut.append(contentsOf: vFolder.pathBytes)
		}
		return vOut
	}

	// a chunk block's content: its columns, then its names without the
	// garbage the arena may hold
	private static func encodeChunk(inChunk: RecordChunk, inFolderIndices: [UInt32]) -> [UInt8] {
		let vCount = inChunk.count
		var vLive = 0	// bytes of the names and search forms
		for vI in 0..<vCount {
			vLive += inChunk.storedLength(vI)
		}
		var vOut: [UInt8] = []
		vOut.reserveCapacity(8 + vCount * kChunkBytesPerEntry + vLive)
		appendU32(into: &vOut, value: UInt32(vCount))
		appendU32(into: &vOut, value: UInt32(vLive))
		appendColumn(inFolderIndices, into: &vOut)
		appendColumn(inChunk.sizes, into: &vOut)
		appendColumn(inChunk.created, into: &vOut)
		appendColumn(inChunk.modified, into: &vOut)
		appendColumn(inChunk.nameLengths, into: &vOut)
		appendColumn(inChunk.lowerLengths, into: &vOut)
		appendColumn(inChunk.flags, into: &vOut)
		for vI in 0..<vCount {
			let vLength = inChunk.storedLength(vI)
			vOut.append(contentsOf: UnsafeBufferPointer(start: inChunk.arena.base + Int(inChunk.nameStarts[vI]), count: vLength))
		}
		return vOut
	}

	// column bytes per entry in a chunk block (folder index, size, two
	// dates, two lengths, flags)
	private static let kChunkBytesPerEntry = 4 + 8 + 8 + 8 + 2 + 2 + 1

	// a block: [method u8][rawSize u32][storedSize u32][bytes], LZ4 when
	// that's smaller
	private static func block(of inRaw: [UInt8]) -> Data {
		var vBlock = Data()
		let vCapacity = inRaw.count + inRaw.count / 16 + 1024	// LZ4 worst case and then some
		let vCompressed = UnsafeMutablePointer<UInt8>.allocate(capacity: vCapacity)
		defer { vCompressed.deallocate() }
		let vSize = inRaw.isEmpty ? 0 : inRaw.withUnsafeBufferPointer { vSource in
			compression_encode_buffer(vCompressed, vCapacity, vSource.baseAddress!, vSource.count, nil, COMPRESSION_LZ4)
		}
		if vSize > 0 && vSize < inRaw.count {
			vBlock.reserveCapacity(9 + vSize)
			vBlock.append(kMethodLZ4)
			writeU32(into: &vBlock, value: UInt32(inRaw.count))
			writeU32(into: &vBlock, value: UInt32(vSize))
			vBlock.append(vCompressed, count: vSize)
		} else {
			vBlock.reserveCapacity(9 + inRaw.count)
			vBlock.append(kMethodStored)
			writeU32(into: &vBlock, value: UInt32(inRaw.count))
			writeU32(into: &vBlock, value: UInt32(inRaw.count))
			vBlock.append(contentsOf: inRaw)
		}
		return vBlock
	}

	// block methods
	private static let kMethodStored: UInt8 = 0
	private static let kMethodLZ4: UInt8 = 1

	// writes inData as the cache at inUrl, atomically (temp file + rename)
	private static func write(inData: Data, to inUrl: URL) -> Bool {
		// the folder may not exist yet (first save). The system-wide one must
		// stay traversable by the GUI user; the index inside is owner-only
		// (see restrictAccess)
		let vDir = inUrl.deletingLastPathComponent()
		try? FileManager.default.createDirectory(at: vDir, withIntermediateDirectories: true)
		if getuid() == 0 {
			chmod(vDir.path, 0o755)
		}
		// unique per save: two saves running at once (reindex and autosave
		// on different queues) must not write the same temp file
		let vTmp = inUrl.deletingLastPathComponent()
			.appendingPathComponent(".\(inUrl.lastPathComponent).\(UUID().uuidString).tmp")
		do {
			// created owner-only (0600) from the start: the index lists
			// every file name, and a file created with the default mode then
			// chmod'ed after the write could be opened by another local
			// user meanwhile (an open descriptor survives the chmod).
			// O_EXCL: never write through something planted at that name.
			let vFd = open(vTmp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
			guard vFd >= 0 else {
				throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
			}
			let vHandle = FileHandle(fileDescriptor: vFd, closeOnDealloc: true)
			try vHandle.write(contentsOf: inData)
			try vHandle.close()
			// the root daemon's index goes to the installing user (see
			// restrictAccess), still before it becomes the cache
			restrictAccess(inPath: vTmp.path)
			// rename(2) is atomic and keeps the temp file's owner and mode
			// (FileManager.replaceItem may carry over the old file's)
			guard rename(vTmp.path, inUrl.path) == 0 else {
				throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
			}
			return true
		} catch {
			NSLog("[Allofit] cache save failed at %@: %@", inUrl.path, "\(error)")
			try? FileManager.default.removeItem(at: vTmp)
			return false
		}
	}

	// makes a cache file readable by its owner only. The root daemon hands
	// it to the user who installed the service (the GUI reads it as that
	// user); everyone else gets nothing.
	private static func restrictAccess(inPath: String) {
		if getuid() == 0,
		   let vOwner = ProcessInfo.processInfo.environment["ALLOFIT_OWNER_USER"],
		   let vEntry = getpwnam(vOwner) {
			chown(inPath, vEntry.pointee.pw_uid, vEntry.pointee.pw_gid)
		}
		chmod(inPath, 0o600)
	}

	// largest block (or version 2 payload) accepted from a cache file: a
	// corrupt or crafted header must not make the loader allocate without
	// bound
	private static let kMaxBlockBytes = 1 << 30
	// largest version 2 payload accepted
	private static let kMaxPayloadBytes: UInt64 = 8 << 30
	// arena bytes one entry may take: a 255-character name and its search
	// form, 3 bytes per character at most (lowercasing can grow a few)
	private static let kMaxEntryBytes = 2 * 255 * 4

	// reads the persisted index back from the default cacheURL
	static func load() -> LoadResult? {
		return load(from: cacheURL)
	}

	// reads the persisted index back from a specific URL. Wrapped in
	// autoreleasepool so the file's NSData doesn't linger in the caller's
	// pool.
	static func load(from inUrl: URL) -> LoadResult? {
		return autoreleasepool {
			loadImpl(from: inUrl)
		}
	}

	// one block of a version 3 file
	private struct Block {
		// kMethodStored or kMethodLZ4
		let method: UInt8
		// size once decoded
		let rawSize: Int
		// offset of the stored bytes in the file
		let start: Int
		// size in the file
		let storedSize: Int
	}

	// reads and decodes the cache (body of load)
	private static func loadImpl(from inUrl: URL) -> LoadResult? {
		// mapped, not read: blocks are decoded straight from the file pages
		guard let vData = try? Data(contentsOf: inUrl, options: .alwaysMapped) else { return nil }
		var vOffset = 0
		guard let vMagic = readU32(from: vData, offset: &vOffset), vMagic == kMagic,
			  let vVersion = readU32(from: vData, offset: &vOffset) else { return nil }
		if vVersion == kLegacyVersion {
			return loadLegacy(inData: vData, inOffset: vOffset)
		}
		guard vVersion == kVersion,
			  let vLastEventId = readU64(from: vData, offset: &vOffset),
			  let vRecordCount = readU64(from: vData, offset: &vOffset),
			  let vFolderCount = readU32(from: vData, offset: &vOffset),
			  let vChunkCount = readU32(from: vData, offset: &vOffset),
			  vRecordCount < UInt64(Int32.max),
			  UInt64(vFolderCount) <= vRecordCount,
			  UInt64(vChunkCount) == (vRecordCount + UInt64(RecordStore.kChunkSize) - 1) / UInt64(RecordStore.kChunkSize)
		else { return nil }

		// locate the blocks. A chunk block can't be larger than its entries
		// with the longest names allowed, so a damaged size is refused
		// before anything is allocated for it.
		var vBlocks: [Block] = []
		let vChunkLimit = 8 + RecordStore.kChunkSize * (kChunkBytesPerEntry + kMaxEntryBytes)
		for vIndex in 0...Int(vChunkCount) {
			guard let vMethod = readU8(from: vData, offset: &vOffset),
				  let vRaw = readU32(from: vData, offset: &vOffset),
				  let vStored = readU32(from: vData, offset: &vOffset),
				  Int(vRaw) <= (vIndex == 0 ? kMaxBlockBytes : vChunkLimit),
				  vOffset + Int(vStored) <= vData.count else { return nil }
			vBlocks.append(Block(method: vMethod, rawSize: Int(vRaw), start: vOffset, storedSize: Int(vStored)))
			vOffset += Int(vStored)
		}

		return vData.withUnsafeBytes { (vFile: UnsafeRawBufferPointer) -> LoadResult? in
			guard let vFolderBytes = decode(inBlock: vBlocks[0], inFile: vFile),
				  let vFolders = decodeFolders(inBytes: vFolderBytes, inCount: Int(vFolderCount)) else { return nil }
			// every chunk is full but the last
			let vTotal = Int(vRecordCount)
			var vChunks = [RecordChunk?](repeating: nil, count: Int(vChunkCount))
			vChunks.withUnsafeMutableBufferPointer { vOut in
				// each iteration writes only its own slot
				nonisolated(unsafe) let vOutBase = vOut.baseAddress!
				DispatchQueue.concurrentPerform(iterations: Int(vChunkCount)) { vIndex in
					let vExpected = min(RecordStore.kChunkSize, vTotal - vIndex * RecordStore.kChunkSize)
					guard let vRaw = decode(inBlock: vBlocks[vIndex + 1], inFile: vFile) else { return }
					(vOutBase + vIndex).pointee = decodeChunk(inBytes: vRaw, inFolders: vFolders, inExpected: vExpected)
				}
			}
			var vComplete: [RecordChunk] = []
			vComplete.reserveCapacity(vChunks.count)
			for vChunk in vChunks {
				guard let vDecoded = vChunk else { return nil }
				vComplete.append(vDecoded)
			}
			return LoadResult(store: RecordStore(chunks: vComplete), folders: vFolders, lastEventId: vLastEventId)
		}
	}

	// the decoded bytes of inBlock, or nil when they don't add up
	private static func decode(inBlock: Block, inFile: UnsafeRawBufferPointer) -> [UInt8]? {
		guard inBlock.rawSize > 0 else { return [] }
		guard let vFileBase = inFile.baseAddress else { return nil }
		let vSource = vFileBase.advanced(by: inBlock.start).assumingMemoryBound(to: UInt8.self)
		switch inBlock.method {
			case kMethodStored:
				guard inBlock.storedSize == inBlock.rawSize else { return nil }
				return Array(UnsafeBufferPointer(start: vSource, count: inBlock.rawSize))
			case kMethodLZ4:
				let vResult = [UInt8](unsafeUninitializedCapacity: inBlock.rawSize) { vBuffer, vInitialized in
					vInitialized = compression_decode_buffer(vBuffer.baseAddress!, inBlock.rawSize,
															 vSource, inBlock.storedSize, nil, COMPRESSION_LZ4)
				}
				return vResult.count == inBlock.rawSize ? vResult : nil
			default:
				return nil
		}
	}

	// the folders of the folder block, built in parallel (each computes its
	// search form and hashes)
	private static func decodeFolders(inBytes: [UInt8], inCount: Int) -> [Folder]? {
		// each folder takes 4 bytes at least: a damaged count can't reserve more
		guard inCount <= inBytes.count / 4 else { return nil }
		var vPaths: [String] = []
		vPaths.reserveCapacity(inCount)
		let vValid = inBytes.withUnsafeBufferPointer { vBytes -> Bool in
			var vOffset = 0
			for _ in 0..<inCount {
				guard vOffset + 4 <= vBytes.count else { return false }
				let vLength = Int(UnsafeRawBufferPointer(vBytes).loadUnaligned(fromByteOffset: vOffset, as: UInt32.self).littleEndian)
				vOffset += 4
				guard vOffset + vLength <= vBytes.count else { return false }
				vPaths.append(String(decoding: UnsafeBufferPointer(rebasing: vBytes[vOffset..<(vOffset + vLength)]), as: UTF8.self))
				vOffset += vLength
			}
			return vOffset == vBytes.count
		}
		guard vValid else { return nil }
		var vFolders = [Folder?](repeating: nil, count: inCount)
		let vSlice = 4096	// folders per job
		let vJobs = (inCount + vSlice - 1) / vSlice
		let vAllPaths = vPaths
		vFolders.withUnsafeMutableBufferPointer { vOut in
			// each job writes only its own slots
			nonisolated(unsafe) let vOutBase = vOut.baseAddress!
			DispatchQueue.concurrentPerform(iterations: vJobs) { vJob in
				for vI in (vJob * vSlice)..<min(inCount, (vJob + 1) * vSlice) {
					(vOutBase + vI).pointee = Folder(path: vAllPaths[vI])
				}
			}
		}
		return vFolders.map { $0! }
	}

	// a chunk from its block, or nil when the block is inconsistent
	private static func decodeChunk(inBytes: [UInt8], inFolders: [Folder], inExpected: Int) -> RecordChunk? {
		return inBytes.withUnsafeBytes { (vRaw: UnsafeRawBufferPointer) -> RecordChunk? in
			guard vRaw.count >= 8 else { return nil }
			let vCount = Int(vRaw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian)
			let vArenaSize = Int(vRaw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian)
			guard vCount == inExpected,
				  vRaw.count == 8 + vCount * kChunkBytesPerEntry + vArenaSize else { return nil }
			var vOffset = 8
			let vFolderIndices: [UInt32] = readColumn(from: vRaw, offset: &vOffset, count: vCount)
			let vSizes: [Int64] = readColumn(from: vRaw, offset: &vOffset, count: vCount)
			let vCreated: [Double] = readColumn(from: vRaw, offset: &vOffset, count: vCount)
			let vModified: [Double] = readColumn(from: vRaw, offset: &vOffset, count: vCount)
			let vNameLengths: [UInt16] = readColumn(from: vRaw, offset: &vOffset, count: vCount)
			let vLowerLengths: [UInt16] = readColumn(from: vRaw, offset: &vOffset, count: vCount)
			let vFlags: [UInt8] = readColumn(from: vRaw, offset: &vOffset, count: vCount)
			var vTotal = 0	// bytes the lengths add up to
			var vFolders: [Folder] = []
			vFolders.reserveCapacity(vCount)
			for vI in 0..<vCount {
				vTotal += Int(vNameLengths[vI]) + RecordChunk.storedLength(vLowerLengths[vI])
				let vFolder = Int(vFolderIndices[vI])
				guard vFolder < inFolders.count else { return nil }
				vFolders.append(inFolders[vFolder])
			}
			guard vTotal == vArenaSize else { return nil }
			let vArena = ByteArena(capacity: vArenaSize)
			vArena.append(UnsafeBufferPointer(start: vRaw.baseAddress!.advanced(by: vOffset).assumingMemoryBound(to: UInt8.self),
											  count: vArenaSize))
			// ids recomputed from each folder's hash state and the name
			var vIds: [UInt64] = []
			vIds.reserveCapacity(vCount)
			var vStart = 0	// running offset in the arena
			for vI in 0..<vCount {
				let vName = UnsafeBufferPointer(start: vArena.base + vStart, count: Int(vNameLengths[vI]))
				vIds.append(vFolders[vI].childId(inNameBytes: vName))
				vStart += Int(vNameLengths[vI]) + RecordChunk.storedLength(vLowerLengths[vI])
			}
			return RecordChunk(ids: vIds, sizes: vSizes, created: vCreated, modified: vModified, folders: vFolders,
							   nameLengths: vNameLengths, lowerLengths: vLowerLengths, flags: vFlags, arena: vArena)
		}
	}

	// reads inCount values of T at ioOffset (raw little-endian layout) and
	// advances it. The caller checked the bytes are there.
	private static func readColumn<T>(from inRaw: UnsafeRawBufferPointer, offset ioOffset: inout Int, count inCount: Int) -> [T] {
		let vBytes = inCount * MemoryLayout<T>.stride
		let vStart = ioOffset
		ioOffset += vBytes
		guard inCount > 0 else { return [] }
		return [T](unsafeUninitializedCapacity: inCount) { vBuffer, vInitialized in
			UnsafeMutableRawPointer(vBuffer.baseAddress!).copyMemory(from: inRaw.baseAddress! + vStart, byteCount: vBytes)
			vInitialized = inCount
		}
	}

	// reads a version 2 cache (one LZ4 stream of whole records), to migrate
	private static func loadLegacy(inData: Data, inOffset: Int) -> LoadResult? {
		var vOffset = inOffset
		guard let vDeclaredSize = readU64(from: inData, offset: &vOffset),
			  vDeclaredSize <= kMaxPayloadBytes else { return nil }

		let vCompressed = inData.subdata(in: vOffset..<inData.count)
		let vPayload: Data
		do {
			vPayload = try (vCompressed as NSData).decompressed(using: .lz4) as Data
		} catch {
			NSLog("[Allofit] LZ4 decompression failed: \(error)")
			return nil
		}
		guard UInt64(vPayload.count) == vDeclaredSize else { return nil }

		var vP = 0
		guard let vLastEventId = readU64(from: vPayload, offset: &vP) else { return nil }
		guard let vCount = readU64(from: vPayload, offset: &vP) else { return nil }
		// each record takes at least 41 bytes - rejects a corrupt count
		// before it turns into a huge reserveCapacity
		guard vCount <= UInt64(vPayload.count / 41) else { return nil }
		var vStore = RecordStore()
		// siblings share one folder
		let vInterner = PathInterner()
		for _ in 0..<Int(vCount) {
			// the stored id is ignored: ids are recomputed from the path so
			// caches written with the old per-launch random hash still load
			guard let _ = readU64(from: vPayload, offset: &vP),
				  let vSize = readI64(from: vPayload, offset: &vP),
				  let vCreated = readF64(from: vPayload, offset: &vP),
				  let vModified = readF64(from: vPayload, offset: &vP),
				  let vFlags = readU8(from: vPayload, offset: &vP),
				  let vName = readString(from: vPayload, offset: &vP),
				  let vParent = readString(from: vPayload, offset: &vP)
			else {
				return nil
			}
			vStore.append(FileRecord(
				name: vName,
				folder: vInterner.folder(forPath: vParent),
				size: vSize,
				dateCreated: Date(timeIntervalSince1970: vCreated),
				dateModified: Date(timeIntervalSince1970: vModified),
				isDirectory: (vFlags & 0x01) != 0
			))
		}
		return LoadResult(store: vStore, folders: vInterner.folders, lastEventId: vLastEventId, isLegacy: true)
	}

	// ===========================
	// MARK: Binary helpers
	// ===========================

	// appends a little-endian UInt32 to a byte array
	private static func appendU32(into ioBytes: inout [UInt8], value inValue: UInt32) {
		var vV = inValue.littleEndian
		withUnsafeBytes(of: &vV) { ioBytes.append(contentsOf: $0) }
	}

	// appends the raw (little-endian) bytes of a column
	private static func appendColumn<T>(_ inColumn: [T], into ioBytes: inout [UInt8]) {
		inColumn.withUnsafeBytes { ioBytes.append(contentsOf: $0) }
	}

	// appends a little-endian UInt32
	private static func writeU32(into ioData: inout Data, value inValue: UInt32) {
		var vV = inValue.littleEndian
		withUnsafeBytes(of: &vV) { ioData.append(contentsOf: $0) }
	}

	// appends a little-endian UInt64
	private static func writeU64(into ioData: inout Data, value inValue: UInt64) {
		var vV = inValue.littleEndian
		withUnsafeBytes(of: &vV) { ioData.append(contentsOf: $0) }
	}

	// reads one byte at ioOffset and advances it; nil past the end
	private static func readU8(from inData: Data, offset ioOffset: inout Int) -> UInt8? {
		guard ioOffset + 1 <= inData.count else { return nil }
		let vV = inData[inData.startIndex + ioOffset]
		ioOffset += 1
		return vV
	}

	// reads a little-endian UInt32 at ioOffset and advances it
	private static func readU32(from inData: Data, offset ioOffset: inout Int) -> UInt32? {
		guard ioOffset + 4 <= inData.count else { return nil }
		let vOffset = ioOffset
		let vV = inData.withUnsafeBytes { (vPtr: UnsafeRawBufferPointer) -> UInt32 in
			vPtr.loadUnaligned(fromByteOffset: vOffset, as: UInt32.self).littleEndian
		}
		ioOffset += 4
		return vV
	}

	// reads a little-endian UInt64 at ioOffset and advances it
	private static func readU64(from inData: Data, offset ioOffset: inout Int) -> UInt64? {
		guard ioOffset + 8 <= inData.count else { return nil }
		let vOffset = ioOffset
		let vV = inData.withUnsafeBytes { (vPtr: UnsafeRawBufferPointer) -> UInt64 in
			vPtr.loadUnaligned(fromByteOffset: vOffset, as: UInt64.self).littleEndian
		}
		ioOffset += 8
		return vV
	}

	// reads a little-endian Int64 at ioOffset and advances it
	private static func readI64(from inData: Data, offset ioOffset: inout Int) -> Int64? {
		guard let vBits = readU64(from: inData, offset: &ioOffset) else { return nil }
		return Int64(bitPattern: vBits)
	}

	// reads a Double stored as its little-endian bit pattern
	private static func readF64(from inData: Data, offset ioOffset: inout Int) -> Double? {
		guard let vBits = readU64(from: inData, offset: &ioOffset) else { return nil }
		return Double(bitPattern: vBits)
	}

	// reads a UInt32-length-prefixed UTF-8 string and advances ioOffset
	private static func readString(from inData: Data, offset ioOffset: inout Int) -> String? {
		guard let vLen = readU32(from: inData, offset: &ioOffset) else { return nil }
		let vLength = Int(vLen)
		guard ioOffset + vLength <= inData.count else { return nil }
		let vStart = ioOffset
		ioOffset += vLength
		// native decode (no Foundation bridging); invalid bytes are repaired
		return inData.withUnsafeBytes { vPtr in
			String(decoding: vPtr[vStart..<(vStart + vLength)], as: UTF8.self)
		}
	}
}
