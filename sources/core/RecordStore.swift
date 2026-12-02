import Foundation

// ByteArena is a growable byte buffer with a stable address, owned by one
// RecordChunk: the names of the chunk's entries, back to back. Snapshots
// share it read-only; a chunk copies it before writing when it's shared
// (see RecordChunk.uniqueArena), so a pointer read from a snapshot stays
// valid as long as that snapshot is alive.
final class ByteArena: @unchecked Sendable {

	// first byte
	private(set) var base: UnsafeMutablePointer<UInt8>
	// bytes in use
	private(set) var count = 0
	// bytes allocated
	private(set) var capacity: Int

	// empty arena with room for inCapacity bytes
	init(capacity inCapacity: Int) {
		capacity = max(inCapacity, 16)
		base = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
	}

	// frees the bytes
	deinit {
		base.deallocate()
	}

	// a private copy, with room for at least inMinimumCapacity bytes
	func copy(inMinimumCapacity: Int) -> ByteArena {
		let vCopy = ByteArena(capacity: max(count, inMinimumCapacity))
		vCopy.base.update(from: base, count: count)
		vCopy.count = count
		return vCopy
	}

	// appends inBytes, returns where they start
	@discardableResult
	func append(_ inBytes: UnsafeBufferPointer<UInt8>) -> Int {
		let vStart = count
		reserve(inTotal: count + inBytes.count)
		if let vSource = inBytes.baseAddress {
			(base + count).update(from: vSource, count: inBytes.count)
		}
		count += inBytes.count
		return vStart
	}

	// drops the bytes from inCount on
	func truncate(toCount inCount: Int) {
		count = min(count, inCount)
	}

	// makes room for inTotal bytes in all (doubling, so appends stay O(1))
	private func reserve(inTotal: Int) {
		guard inTotal > capacity else { return }
		let vCapacity = max(inTotal, capacity * 2)
		let vBase = UnsafeMutablePointer<UInt8>.allocate(capacity: vCapacity)
		vBase.update(from: base, count: count)
		base.deallocate()
		base = vBase
		capacity = vCapacity
	}
}

// How an entry's search form is stored (see RecordChunk.lowerLengths)
enum LowerForm {
	// the name itself
	case same
	// the (ASCII) name's ASCII lowercase, computed when read
	case foldsASCII
	// these bytes, stored after the name
	case stored(UnsafeBufferPointer<UInt8>)
}

// RecordChunk holds up to RecordStore.kChunkSize entries as columns: ids,
// sizes and dates in plain arrays, the parent as a shared Folder, and the
// name as bytes in the chunk's arena. The search form (lowercased NFC) is
// only stored, right after the name, when it isn't the name itself or the
// name's ASCII lowercase: in practice, for names with accented capitals.
// About 75 bytes per entry, against ~250 for a FileRecord with its strings.
struct RecordChunk: Sendable {

	// flag bit: the entry is a directory
	static let kDirectory: UInt8 = 0x01
	// lowerLengths value: the search form is the name in ASCII lowercase
	static let kFoldsASCII = UInt16.max
	// the arena is rebuilt when this many bytes (and half of it) are unused
	private static let kMinimumGarbage = 64 * 1024

	// FileRecord.id per entry
	fileprivate(set) var ids: [UInt64] = []
	// size in bytes per entry
	fileprivate(set) var sizes: [Int64] = []
	// creation date per entry, as Date.timeIntervalSinceReferenceDate
	fileprivate(set) var created: [Double] = []
	// modification date per entry, as Date.timeIntervalSinceReferenceDate
	fileprivate(set) var modified: [Double] = []
	// parent folder per entry
	fileprivate(set) var folders: [Folder] = []
	// where each entry's name starts in the arena
	fileprivate(set) var nameStarts: [UInt32] = []
	// UTF-8 length of each name
	fileprivate(set) var nameLengths: [UInt16] = []
	// UTF-8 length of each search form stored right after the name; 0
	// when the search form is the name itself, kFoldsASCII when it's the
	// (ASCII) name's lowercase
	fileprivate(set) var lowerLengths: [UInt16] = []
	// kDirectory and future flags per entry
	fileprivate(set) var flags: [UInt8] = []
	// the names and search forms
	fileprivate(set) var arena: ByteArena
	// arena bytes no entry refers to any more
	fileprivate var garbage = 0

	// empty chunk sized for inCapacity entries of inBytes name bytes
	init(capacity inCapacity: Int, bytes inBytes: Int) {
		arena = ByteArena(capacity: inBytes)
		ids.reserveCapacity(inCapacity)
		sizes.reserveCapacity(inCapacity)
		created.reserveCapacity(inCapacity)
		modified.reserveCapacity(inCapacity)
		folders.reserveCapacity(inCapacity)
		nameStarts.reserveCapacity(inCapacity)
		nameLengths.reserveCapacity(inCapacity)
		lowerLengths.reserveCapacity(inCapacity)
		flags.reserveCapacity(inCapacity)
	}

	// chunk built from complete columns (the cache loader). The names and
	// search forms are back to back in inArena, in entry order.
	init(ids inIds: [UInt64],
		 sizes inSizes: [Int64],
		 created inCreated: [Double],
		 modified inModified: [Double],
		 folders inFolders: [Folder],
		 nameLengths inNameLengths: [UInt16],
		 lowerLengths inLowerLengths: [UInt16],
		 flags inFlags: [UInt8],
		 arena inArena: ByteArena) {
		ids = inIds
		sizes = inSizes
		created = inCreated
		modified = inModified
		folders = inFolders
		nameLengths = inNameLengths
		lowerLengths = inLowerLengths
		flags = inFlags
		arena = inArena
		var vStart = 0	// running offset in the arena
		nameStarts.reserveCapacity(inIds.count)
		for vI in 0..<inIds.count {
			nameStarts.append(UInt32(vStart))
			vStart += Int(inNameLengths[vI]) + Self.storedLength(inLowerLengths[vI])
		}
	}

	// arena bytes of a search form of lowerLengths value inLength
	@inline(__always)
	static func storedLength(_ inLength: UInt16) -> Int {
		return inLength == kFoldsASCII ? 0 : Int(inLength)
	}

	// arena bytes of entry inIndex (name and stored search form)
	@inline(__always)
	func storedLength(_ inIndex: Int) -> Int {
		return Int(nameLengths[inIndex]) + Self.storedLength(lowerLengths[inIndex])
	}

	// number of entries
	var count: Int { ids.count }

	// ===========================
	// MARK: Reading
	// ===========================

	// true if entry inIndex is a directory
	@inline(__always)
	func isDirectory(_ inIndex: Int) -> Bool {
		return flags[inIndex] & Self.kDirectory != 0
	}

	// UTF-8 bytes of entry inIndex's name. Valid while this chunk (or a
	// copy of it) is alive and not modified.
	@inline(__always)
	func nameBytes(_ inIndex: Int) -> UnsafeBufferPointer<UInt8> {
		return UnsafeBufferPointer(start: arena.base + Int(nameStarts[inIndex]), count: Int(nameLengths[inIndex]))
	}

	// entry inIndex's search form (same validity as nameBytes)
	@inline(__always)
	func searchText(_ inIndex: Int) -> SearchText {
		let vLowerLength = lowerLengths[inIndex]
		let vNameLength = Int(nameLengths[inIndex])
		let vStart = arena.base + Int(nameStarts[inIndex])
		if vLowerLength == 0 {
			return SearchText(bytes: UnsafeBufferPointer(start: vStart, count: vNameLength), foldsASCII: false)
		}
		if vLowerLength == Self.kFoldsASCII {
			return SearchText(bytes: UnsafeBufferPointer(start: vStart, count: vNameLength), foldsASCII: true)
		}
		return SearchText(bytes: UnsafeBufferPointer(start: vStart + vNameLength, count: Int(vLowerLength)), foldsASCII: false)
	}

	// entry inIndex as a FileRecord (allocates its strings)
	func record(_ inIndex: Int) -> FileRecord {
		let vName = String(decoding: nameBytes(inIndex), as: UTF8.self)
		let vLower = lowerLengths[inIndex] == 0 ? vName : searchText(inIndex).string
		return FileRecord(
			id: ids[inIndex],
			name: vName,
			nameLower: vLower,
			folder: folders[inIndex],
			size: sizes[inIndex],
			dateCreated: Date(timeIntervalSinceReferenceDate: created[inIndex]),
			dateModified: Date(timeIntervalSinceReferenceDate: modified[inIndex]),
			isDirectory: isDirectory(inIndex)
		)
	}

	// ===========================
	// MARK: Writing
	// ===========================

	// adds inRecord at the end
	mutating func append(_ inRecord: FileRecord) {
		RecordChunk.withBytes(of: inRecord) { vName, vLower in
			appendEntry(inId: inRecord.id, inSize: inRecord.size,
						inCreated: inRecord.dateCreated.timeIntervalSinceReferenceDate,
						inModified: inRecord.dateModified.timeIntervalSinceReferenceDate,
						inFlags: inRecord.isDirectory ? Self.kDirectory : 0,
						inFolder: inRecord.folder, inName: vName, inLower: vLower)
		}
	}

	// replaces entry inIndex with inRecord
	mutating func replace(at inIndex: Int, with inRecord: FileRecord) {
		RecordChunk.withBytes(of: inRecord) { vName, vLower in
			replaceEntry(at: inIndex, inId: inRecord.id, inSize: inRecord.size,
						 inCreated: inRecord.dateCreated.timeIntervalSinceReferenceDate,
						 inModified: inRecord.dateModified.timeIntervalSinceReferenceDate,
						 inFlags: inRecord.isDirectory ? Self.kDirectory : 0,
						 inFolder: inRecord.folder, inName: vName, inLower: vLower)
		}
	}

	// replaces entry inIndex with entry inSourceIndex of inSource (another
	// chunk: moving an entry within one chunk goes through RecordStore)
	mutating func replace(at inIndex: Int, from inSource: RecordChunk, at inSourceIndex: Int) {
		replaceEntry(at: inIndex, inId: inSource.ids[inSourceIndex], inSize: inSource.sizes[inSourceIndex],
					 inCreated: inSource.created[inSourceIndex], inModified: inSource.modified[inSourceIndex],
					 inFlags: inSource.flags[inSourceIndex], inFolder: inSource.folders[inSourceIndex],
					 inName: inSource.nameBytes(inSourceIndex), inLower: inSource.storedLower(inSourceIndex))
	}

	// the lowerLengths value and stored bytes of entry inIndex's search form
	fileprivate func storedLower(_ inIndex: Int) -> LowerForm {
		let vLength = lowerLengths[inIndex]
		if vLength == 0 { return .same }
		if vLength == Self.kFoldsASCII { return .foldsASCII }
		return .stored(UnsafeBufferPointer(start: arena.base + Int(nameStarts[inIndex]) + Int(nameLengths[inIndex]),
										   count: Int(vLength)))
	}

	// removes the last entry
	mutating func removeLast() {
		let vLast = count - 1
		let vStart = Int(nameStarts[vLast])
		let vLength = storedLength(vLast)
		// the bytes at the end of an arena only this chunk uses are simply
		// dropped; otherwise they become garbage
		if vStart + vLength == arena.count && isKnownUniquelyReferenced(&arena) {
			arena.truncate(toCount: vStart)
		} else {
			garbage += vLength
		}
		ids.removeLast()
		sizes.removeLast()
		created.removeLast()
		modified.removeLast()
		folders.removeLast()
		nameStarts.removeLast()
		nameLengths.removeLast()
		lowerLengths.removeLast()
		flags.removeLast()
		compactIfWasteful()
	}

	// rebuilds the arena once most of it is garbage (amortized: it must
	// first hold kMinimumGarbage unused bytes)
	private mutating func compactIfWasteful() {
		if garbage >= Self.kMinimumGarbage && garbage * 2 > arena.count {
			self = compacted()
		}
	}

	// the same entries with no unused byte and no spare capacity
	func compacted() -> RecordChunk {
		var vLive = 0	// bytes the entries use
		for vI in 0..<count {
			vLive += storedLength(vI)
		}
		var vResult = RecordChunk(capacity: count, bytes: vLive)
		for vI in 0..<count {
			vResult.appendEntry(inId: ids[vI], inSize: sizes[vI], inCreated: created[vI], inModified: modified[vI],
								inFlags: flags[vI], inFolder: folders[vI], inName: nameBytes(vI),
								inLower: storedLower(vI))
		}
		return vResult
	}

	// ===========================
	// MARK: Internals
	// ===========================

	// calls inBody with the UTF-8 bytes of inRecord's name and how to store
	// its search form
	private static func withBytes(of inRecord: FileRecord,
								  _ inBody: (UnsafeBufferPointer<UInt8>, LowerForm) -> Void) {
		var vName = inRecord.name
		var vLower = inRecord.nameLower
		vName.withUTF8 { vNameBytes in
			vLower.withUTF8 { vLowerBytes in
				let vSame = vNameBytes.count == vLowerBytes.count
					&& (vNameBytes.baseAddress == vLowerBytes.baseAddress || vNameBytes.elementsEqual(vLowerBytes))
				if vSame {
					inBody(vNameBytes, .same)
				} else if vNameBytes.allSatisfy({ $0 < 0x80 }) {
					// an ASCII name's search form is its ASCII lowercase
					inBody(vNameBytes, .foldsASCII)
				} else {
					inBody(vNameBytes, .stored(vLowerBytes))
				}
			}
		}
	}

	// makes the arena this chunk's own before writing inExtra more bytes
	private mutating func uniqueArena(inExtra: Int) {
		if !isKnownUniquelyReferenced(&arena) {
			arena = arena.copy(inMinimumCapacity: arena.count + inExtra)
		}
	}

	// stores a name and its search form in the arena; returns where they
	// start, the name's length and the lowerLengths value (names are at
	// most 255 characters, far below the 64 KB a length can hold; longer
	// ones are cut)
	private mutating func store(inName: UnsafeBufferPointer<UInt8>,
								inLower: LowerForm) -> (UInt32, UInt16, UInt16) {
		let vMaximum = Int(UInt16.max) - 1	// longest length stored
		let vName = UnsafeBufferPointer(rebasing: inName.prefix(vMaximum))
		var vLowerLength: UInt16 = 0
		var vLowerBytes: UnsafeBufferPointer<UInt8>?
		switch inLower {
			case .same: vLowerLength = 0
			case .foldsASCII: vLowerLength = Self.kFoldsASCII
			case .stored(let vBytes):
				vLowerBytes = UnsafeBufferPointer(rebasing: vBytes.prefix(vMaximum))
				vLowerLength = UInt16(vLowerBytes!.count)
		}
		uniqueArena(inExtra: vName.count + (vLowerBytes?.count ?? 0))
		let vStart = arena.append(vName)
		if let vBytes = vLowerBytes {
			arena.append(vBytes)
		}
		return (UInt32(vStart), UInt16(vName.count), vLowerLength)
	}

	// appends one entry from its values
	private mutating func appendEntry(inId: UInt64, inSize: Int64, inCreated: Double, inModified: Double,
									  inFlags: UInt8, inFolder: Folder,
									  inName: UnsafeBufferPointer<UInt8>, inLower: LowerForm) {
		let (vStart, vNameLength, vLowerLength) = store(inName: inName, inLower: inLower)
		ids.append(inId)
		sizes.append(inSize)
		created.append(inCreated)
		modified.append(inModified)
		flags.append(inFlags)
		folders.append(inFolder)
		nameStarts.append(vStart)
		nameLengths.append(vNameLength)
		lowerLengths.append(vLowerLength)
		compactIfWasteful()
	}

	// overwrites entry inIndex with the given values. The old name bytes
	// become garbage (reused in place when the new name fits exactly).
	private mutating func replaceEntry(at inIndex: Int, inId: UInt64, inSize: Int64, inCreated: Double,
									   inModified: Double, inFlags: UInt8, inFolder: Folder,
									   inName: UnsafeBufferPointer<UInt8>, inLower: LowerForm) {
		let vOldLength = storedLength(inIndex)
		// same name: the search form is the same too (it derives from it)
		if !nameBytes(inIndex).elementsEqual(inName) {
			let (vStart, vNameLength, vLowerLength) = store(inName: inName, inLower: inLower)
			nameStarts[inIndex] = vStart
			nameLengths[inIndex] = vNameLength
			lowerLengths[inIndex] = vLowerLength
			garbage += vOldLength
		}
		ids[inIndex] = inId
		sizes[inIndex] = inSize
		created[inIndex] = inCreated
		modified[inIndex] = inModified
		flags[inIndex] = inFlags
		folders[inIndex] = inFolder
		compactIfWasteful()
	}
}

// RecordStore holds the index's entries in fixed-size chunks of columns
// (see RecordChunk). Copies (snapshots for searches and result lists) only
// share chunks, and a mutation copies just the chunk it touches: changing
// one entry while a snapshot is alive costs ~1.5 MB instead of the whole
// index. That lets every window keep its results as plain positions into
// a snapshot, at 4 bytes per row.
//
// Reading an entry as a FileRecord allocates its strings: hot loops read
// the columns instead (id(at:), chunk(at:) and the chunk's accessors).
struct RecordStore: RandomAccessCollection, Sendable {

	// entries per chunk: 2^kShift
	static let kShift = 14
	// chunk size and index mask derived from kShift
	static let kChunkSize = 1 << kShift
	static let kMask = kChunkSize - 1
	// name bytes reserved for a new chunk (names average ~26 bytes; few
	// need a stored search form)
	private static let kChunkBytes = kChunkSize * 32

	// the entries, kChunkSize per chunk (the last one may be shorter)
	private var chunks: [RecordChunk] = []
	// total number of entries
	private(set) var count: Int = 0

	// empty store
	init() {}

	// store holding inRecords, in order
	init<S: Sequence>(_ inRecords: S) where S.Element == FileRecord {
		for vRecord in inRecords {
			append(vRecord)
		}
	}

	// store made of the given chunks: all full but the last (the cache
	// loader builds them in parallel)
	init(chunks inChunks: [RecordChunk]) {
		chunks = inChunks
		count = inChunks.reduce(0) { $0 + $1.count }
	}

	// first index (always 0)
	var startIndex: Int { 0 }
	// one past the last index
	var endIndex: Int { count }

	// entry at inPosition as a FileRecord (allocates its strings)
	subscript(inPosition: Int) -> FileRecord {
		get { chunks[inPosition >> Self.kShift].record(inPosition & Self.kMask) }
		set { chunks[inPosition >> Self.kShift].replace(at: inPosition & Self.kMask, with: newValue) }
	}

	// id of the entry at inPosition
	@inline(__always)
	func id(at inPosition: Int) -> FileRecord.ID {
		return chunks[inPosition >> Self.kShift].ids[inPosition & Self.kMask]
	}

	// true if the entry at inPosition is a directory
	func isDirectory(at inPosition: Int) -> Bool {
		return chunks[inPosition >> Self.kShift].isDirectory(inPosition & Self.kMask)
	}

	// parent folder of the entry at inPosition
	func folder(at inPosition: Int) -> Folder {
		return chunks[inPosition >> Self.kShift].folders[inPosition & Self.kMask]
	}

	// name bytes of the entry at inPosition (valid while this store is
	// alive and not modified)
	func nameBytes(at inPosition: Int) -> UnsafeBufferPointer<UInt8> {
		return chunks[inPosition >> Self.kShift].nameBytes(inPosition & Self.kMask)
	}

	// true when the entry at inPosition holds the same values as inRecord
	// (compared column by column, without building a record). The folder
	// compares by id: the same folder reported in another normalization
	// form isn't a change.
	func isSame(at inPosition: Int, as inRecord: FileRecord) -> Bool {
		let vChunk = chunks[inPosition >> Self.kShift]
		let vI = inPosition & Self.kMask
		guard vChunk.ids[vI] == inRecord.id,
			  vChunk.sizes[vI] == inRecord.size,
			  vChunk.created[vI] == inRecord.dateCreated.timeIntervalSinceReferenceDate,
			  vChunk.modified[vI] == inRecord.dateModified.timeIntervalSinceReferenceDate,
			  vChunk.isDirectory(vI) == inRecord.isDirectory,
			  vChunk.folders[vI].id == inRecord.folder.id else { return false }
		var vName = inRecord.name
		return vName.withUTF8 { $0.elementsEqual(vChunk.nameBytes(vI)) }
	}

	// number of chunks
	var chunkCount: Int { chunks.count }

	// chunk inIndex (store positions inIndex << kShift and up). Hot loops
	// walk chunks to read the columns directly.
	func chunk(at inIndex: Int) -> RecordChunk {
		return chunks[inIndex]
	}

	// adds an entry at the end
	mutating func append(_ inRecord: FileRecord) {
		if chunks.isEmpty || chunks[chunks.count - 1].count == Self.kChunkSize {
			chunks.append(RecordChunk(capacity: Self.kChunkSize, bytes: Self.kChunkBytes))
		}
		chunks[chunks.count - 1].append(inRecord)
		count += 1
	}

	// removes the last entry
	mutating func removeLast() {
		chunks[chunks.count - 1].removeLast()
		count -= 1
		if chunks[chunks.count - 1].count == 0 {
			chunks.removeLast()
		}
	}

	// removes the entry at inPosition by moving the last entry into its
	// place (O(1)). Returns the id of the entry moved, if any.
	@discardableResult
	mutating func removeSwapping(at inPosition: Int) -> FileRecord.ID? {
		let vLast = count - 1
		guard inPosition != vLast else {
			removeLast()
			return nil
		}
		let vChunk = inPosition >> Self.kShift
		let vLastChunk = vLast >> Self.kShift
		let vMovedId = id(at: vLast)
		if vChunk == vLastChunk {
			// same chunk: through a FileRecord (a chunk can't read itself
			// while writing)
			let vMoved = self[vLast]
			removeLast()
			self[inPosition] = vMoved
		} else {
			let vSource = chunks[vLastChunk]
			chunks[vChunk].replace(at: inPosition & Self.kMask, from: vSource, at: vLast & Self.kMask)
			removeLast()
		}
		return vMovedId
	}

	// the same entries with no unused byte and no spare capacity
	func compacted() -> RecordStore {
		return RecordStore(chunks: chunks.map { $0.compacted() })
	}
}

// ResultList is one window's search result: positions into a snapshot of
// the index, in display order. Cheap to keep around (4 bytes per row) and
// immune to later index changes, since the snapshot doesn't move.
struct ResultList: RandomAccessCollection, Sendable {

	// the index as it was when the search ran
	let store: RecordStore
	// positions of the matching records in store, sorted for display
	let positions: [Int32]

	// empty result
	init() {
		store = RecordStore()
		positions = []
	}

	// result for the given snapshot and positions
	init(inStore: RecordStore, inPositions: [Int32]) {
		store = inStore
		positions = inPositions
	}

	// first index (always 0)
	var startIndex: Int { 0 }
	// number of results
	var endIndex: Int { positions.count }

	// record shown at inRow
	subscript(inRow: Int) -> FileRecord {
		return store[Int(positions[inRow])]
	}

	// id of the record shown at inRow (no copy of the record)
	func id(at inRow: Int) -> FileRecord.ID {
		return store.id(at: Int(positions[inRow]))
	}

	// the same list without the records whose ids are in inIds
	func removing(inIds: Set<FileRecord.ID>) -> ResultList {
		return ResultList(inStore: store, inPositions: positions.filter { !inIds.contains(store.id(at: Int($0))) })
	}
}
