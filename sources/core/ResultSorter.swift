import Foundation

// ResultSorter orders the matching positions of a search. Every sort mode
// is reduced to one compact entry per match: a 64-bit key whose unsigned
// order is the display order (a size or date mapped to an order-preserving
// integer, or the first 8 bytes of a name or folder), plus the index of the
// match. Most comparisons are decided on the key alone; equal keys fall
// back to the complete name or folder bytes, then to the id, so the order
// is total and stable across refreshes.
//
// The full order of a large result takes a while (~0.8 s for 2 million
// names), so the first rows can be computed on their own: a bounded
// max-heap of the best N candidates is O(m log N), about one comparison
// per match once the heap is warm, which lets the top of the list appear
// before the complete sort finishes.
enum ResultSorter {

	// returns the first inLimit records of inPositions, ordered by inDescriptor
	static func top(inRecords: RecordStore,
					inPositions: [Int32],
					inLimit: Int,
					inDescriptor: FileSortDescriptor) -> [FileRecord] {
		return topPositions(inRecords: inRecords, inPositions: inPositions, inLimit: inLimit, inDescriptor: inDescriptor)
			.map { inRecords[Int($0)] }
	}

	// same as top, returning positions into inRecords instead of records
	static func topPositions(inRecords: RecordStore,
							 inPositions: [Int32],
							 inLimit: Int,
							 inDescriptor: FileSortDescriptor) -> [Int32] {
		if inPositions.count <= inLimit {
			return sorted(inRecords: inRecords, inPositions: inPositions, inDescriptor: inDescriptor) ?? []
		}
		guard inLimit > 0 else { return [] }
		let vKeys = SortKeys(inRecords: inRecords, inPositions: inPositions, inDescriptor: inDescriptor)
		return withExtendedLifetime(inRecords) {
			// max-heap (worst candidate on top) of the best inLimit seen so far
			var vHeap = Array(vKeys.entries.prefix(inLimit))
			// restores the heap property downward from inStart
			func siftDown(_ inStart: Int) {
				var vI = inStart
				while true {
					let vLeft = 2 * vI + 1
					if vLeft >= vHeap.count { return }
					var vWorst = vLeft
					let vRight = vLeft + 1
					if vRight < vHeap.count && vKeys.before(vHeap[vLeft], vHeap[vRight]) { vWorst = vRight }
					if !vKeys.before(vHeap[vI], vHeap[vWorst]) { return }
					vHeap.swapAt(vI, vWorst)
					vI = vWorst
				}
			}
			for vI in stride(from: vHeap.count / 2 - 1, through: 0, by: -1) {
				siftDown(vI)
			}
			for vEntry in vKeys.entries[inLimit...] where vKeys.before(vEntry, vHeap[0]) {
				vHeap[0] = vEntry
				siftDown(0)
			}
			vHeap.sort { vKeys.before($0, $1) }
			return vHeap.map { inPositions[$0.index] }
		}
	}

	// complete sort of inPositions. inIsCancelled is polled every few
	// thousand comparisons; once it returns true the sort stops and nil is
	// returned (a sort of millions of entries takes about a second, and a
	// new keystroke makes its result useless).
	static func sorted(inRecords: RecordStore,
					   inPositions: [Int32],
					   inDescriptor: FileSortDescriptor,
					   inIsCancelled: @escaping () -> Bool = { false }) -> [Int32]? {
		var vKeys = SortKeys(inRecords: inRecords, inPositions: inPositions, inDescriptor: inDescriptor)
		do {
			try withExtendedLifetime(inRecords) {
				try vKeys.sortEntries(inIsCancelled: inIsCancelled)
			}
		} catch {
			return nil
		}
		return vKeys.entries.map { inPositions[$0.index] }
	}
}

// One match to sort: its order keys, its index in the positions sorted and
// the low bits of its id (24 bytes: ties rarely need to look elsewhere)
struct SortEntry {
	// flag in packed: the text fits in key and key2 (16 bytes or less)
	static let kComplete: UInt32 = 1 << 31

	// unsigned order of the sort mode (see SortKeys)
	var key: UInt64
	// next order key: the text's bytes 8 to 15 (0 for numeric sorts)
	var key2: UInt64
	// index in the positions being sorted, plus kComplete
	var packed: UInt32
	// low 32 bits of the id (first tie-break)
	var idLow: UInt32

	// index in the positions being sorted
	var index: Int { Int(packed & ~Self.kComplete) }
	// true when the keys hold the whole text
	var isComplete: Bool { packed & Self.kComplete != 0 }
}

// The sort entries of one sort, with what's needed to break ties: the
// complete text keys (pointers into the store's folders and name arenas,
// valid while the store is alive) and the ids.
private struct SortKeys {

	// one entry per position, in position order until sorted
	var entries: [SortEntry]
	// ids, by entry index (last tie-break)
	private let ids: [UInt64]
	// complete main text key by entry index (name or folder); empty for
	// numeric sorts
	private let mainText: [SearchText]
	// complete name by entry index for path sorts (second text key)
	private let nameText: [SearchText]
	// true when text keys compare in reverse (descending name or path)
	private let textDescending: Bool

	// reads the keys of inPositions from inRecords' columns
	init(inRecords: RecordStore, inPositions: [Int32], inDescriptor: FileSortDescriptor) {
		let vCount = inPositions.count
		var vEntries: [SortEntry] = []
		var vIds: [UInt64] = []
		var vMain: [SearchText] = []
		var vNames: [SearchText] = []
		vEntries.reserveCapacity(vCount)
		vIds.reserveCapacity(vCount)
		let vIsText: Bool
		let vByPath: Bool
		let vDescending: Bool
		switch inDescriptor {
			case .nameAscending: (vIsText, vByPath, vDescending) = (true, false, false)
			case .nameDescending: (vIsText, vByPath, vDescending) = (true, false, true)
			case .pathAscending: (vIsText, vByPath, vDescending) = (true, true, false)
			case .pathDescending: (vIsText, vByPath, vDescending) = (true, true, true)
			case .sizeAscending, .createdAscending, .modifiedAscending: (vIsText, vByPath, vDescending) = (false, false, false)
			case .sizeDescending, .createdDescending, .modifiedDescending: (vIsText, vByPath, vDescending) = (false, false, true)
		}
		if vIsText { vMain.reserveCapacity(vCount) }
		if vByPath { vNames.reserveCapacity(vCount) }
		var vChunkIndex = -1						// chunk of the previous position
		var vChunk = RecordChunk(capacity: 0, bytes: 0)	// that chunk
		for (vIndex, vPos) in inPositions.enumerated() {
			// matches come in position order: the chunk rarely changes
			if Int(vPos) >> RecordStore.kShift != vChunkIndex {
				vChunkIndex = Int(vPos) >> RecordStore.kShift
				vChunk = inRecords.chunk(at: vChunkIndex)
			}
			let vI = Int(vPos) & RecordStore.kMask
			var vKey: UInt64
			var vKey2: UInt64 = 0
			var vComplete = false	// the keys hold the whole text
			if vIsText {
				let vText = vByPath ? vChunk.folders[vI].searchText : vChunk.searchText(vI)
				vMain.append(vText)
				if vByPath { vNames.append(vChunk.searchText(vI)) }
				vKey = vText.prefixKey()
				// names often share their first 8 bytes (IMG_1234...): the
				// next 8 settle most of those without reading the texts
				vKey2 = vText.prefixKey(inOffset: 8)
				vComplete = vText.bytes.count <= 16
			} else {
				switch inDescriptor {
					case .sizeAscending, .sizeDescending: vKey = Self.orderKey(of: vChunk.sizes[vI])
					case .createdAscending, .createdDescending: vKey = Self.orderKey(of: vChunk.created[vI])
					default: vKey = Self.orderKey(of: vChunk.modified[vI])
				}
			}
			if vDescending {
				vKey = ~vKey
				vKey2 = ~vKey2
			}
			let vId = vChunk.ids[vI]
			vEntries.append(SortEntry(key: vKey, key2: vKey2,
									  packed: UInt32(vIndex) | (vComplete ? SortEntry.kComplete : 0),
									  idLow: UInt32(truncatingIfNeeded: vId)))
			vIds.append(vId)
		}
		entries = vEntries
		ids = vIds
		mainText = vMain
		nameText = vNames
		textDescending = vIsText && vDescending
	}

	// true when inA comes before inB
	@inline(__always)
	func before(_ inA: SortEntry, _ inB: SortEntry) -> Bool {
		if inA.key != inB.key { return inA.key < inB.key }
		if inA.key2 != inB.key2 { return inA.key2 < inB.key2 }
		// equal keys over whole texts: equal texts, no need to read them
		let vMainEqual = mainText.isEmpty || (inA.isComplete && inB.isComplete)
		if vMainEqual && nameText.isEmpty {
			if inA.idLow != inB.idLow { return inA.idLow < inB.idLow }
			return ids[inA.index] < ids[inB.index]
		}
		return tieBefore(inA, inB, inMainEqual: vMainEqual)
	}

	// order of two entries with the same keys: complete text keys (the
	// main one unless known equal), then id (its low bits first: any fixed
	// order of ids keeps the result stable)
	private func tieBefore(_ inA: SortEntry, _ inB: SortEntry, inMainEqual: Bool) -> Bool {
		let vA = inA.index
		let vB = inB.index
		var vOrder = inMainEqual ? 0 : SearchText.compare(mainText[vA], mainText[vB])
		if vOrder == 0 && !nameText.isEmpty {
			vOrder = SearchText.compare(nameText[vA], nameText[vB])
		}
		if vOrder != 0 { return textDescending ? vOrder > 0 : vOrder < 0 }
		if inA.idLow != inB.idLow { return inA.idLow < inB.idLow }
		return ids[vA] < ids[vB]
	}

	// sorts the entries, calling inIsCancelled every kPollInterval
	// comparisons (a CancellationError ends the sort)
	mutating func sortEntries(inIsCancelled: () -> Bool) throws {
		// moved out first, so the comparator's copy of self doesn't share
		// (and force a copy of) the array being sorted
		var vEntries = entries
		entries = []
		let vKeys = self
		// a local counter: free to update on every comparison (a class
		// property would pay a runtime exclusivity check each time)
		var vCountdown = Self.kPollInterval
		try vEntries.sort { vA, vB in
			vCountdown &-= 1
			if vCountdown == 0 {
				vCountdown = Self.kPollInterval
				if inIsCancelled() { throw CancellationError() }
			}
			return vKeys.before(vA, vB)
		}
		entries = vEntries
	}

	// comparisons between two cancellation checks
	private static let kPollInterval = 1 << 14

	// signed integer mapped to an unsigned one of the same order
	private static func orderKey(of inValue: Int64) -> UInt64 {
		return UInt64(bitPattern: inValue) ^ (1 << 63)
	}

	// double mapped to an unsigned integer of the same order (IEEE 754:
	// flip all bits of negatives, only the sign bit of the rest)
	private static func orderKey(of inValue: Double) -> UInt64 {
		let vBits = inValue.bitPattern
		return vBits & (1 << 63) != 0 ? ~vBits : vBits | (1 << 63)
	}
}
