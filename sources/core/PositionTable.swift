import Foundation

// PositionTable maps entry ids to their positions in a RecordStore. It's an
// open-addressing hash table (linear probing) whose slots hold positions
// only: a slot's key is read from the store's id column, so ids aren't
// stored twice. 4 bytes per slot, about 9 per entry, against 29 for a
// [UInt64: Int32] dictionary.
//
// Every call takes the store the positions refer to, and the table must
// agree with it whenever a lookup probes: IndexState updates the table
// before moving entries in the store (see IndexState.remove).
struct PositionTable {

	// slot value of an empty slot
	private static let kEmpty: Int32 = -1
	// Fibonacci hashing multiplier (spreads the ids over the slots)
	private static let kMultiplier: UInt64 = 0x9E37_79B9_7F4A_7C15

	// the slots: a position, or kEmpty
	private var slots: [Int32]
	// log2 of the number of slots
	private var bits: Int
	// number of positions held
	private(set) var count = 0

	// empty table with room for inCapacity entries before it grows
	init(minimumCapacity inCapacity: Int = 0) {
		bits = 4
		while (1 << bits) * 3 / 4 < inCapacity { bits += 1 }
		slots = [Int32](repeating: Self.kEmpty, count: 1 << bits)
	}

	// first slot to probe for inId
	@inline(__always)
	private func home(of inId: UInt64) -> Int {
		return Int(truncatingIfNeeded: (inId &* Self.kMultiplier) >> UInt64(64 - bits))
	}

	// slot holding inId, if any
	private func slot(of inId: UInt64, in inStore: RecordStore) -> Int? {
		let vMask = slots.count - 1
		var vSlot = home(of: inId)
		while true {
			let vPosition = slots[vSlot]
			if vPosition == Self.kEmpty { return nil }
			if inStore.id(at: Int(vPosition)) == inId { return vSlot }
			vSlot = (vSlot + 1) & vMask
		}
	}

	// position of the entry with id inId in inStore, if indexed
	func position(of inId: UInt64, in inStore: RecordStore) -> Int? {
		return slot(of: inId, in: inStore).map { Int(slots[$0]) }
	}

	// records that the entry at inPosition of inStore (id inId) is there.
	// inId must not be in the table yet.
	mutating func insert(_ inId: UInt64, at inPosition: Int, in inStore: RecordStore) {
		if (count + 1) * 4 > slots.count * 3 {
			grow(in: inStore)
		}
		let vMask = slots.count - 1
		var vSlot = home(of: inId)
		while slots[vSlot] != Self.kEmpty {
			vSlot = (vSlot + 1) & vMask
		}
		slots[vSlot] = Int32(inPosition)
		count += 1
	}

	// records that the entry with id inId moves to inPosition (call before
	// moving it in the store)
	mutating func move(_ inId: UInt64, to inPosition: Int, in inStore: RecordStore) {
		if let vSlot = slot(of: inId, in: inStore) {
			slots[vSlot] = Int32(inPosition)
		}
	}

	// forgets the entry with id inId (call before removing it from the
	// store). Backward-shift deletion: the entries after it in its probe
	// run move up, so lookups never need tombstones.
	mutating func remove(_ inId: UInt64, in inStore: RecordStore) {
		guard var vHole = slot(of: inId, in: inStore) else { return }
		let vMask = slots.count - 1
		var vNext = (vHole + 1) & vMask
		while slots[vNext] != Self.kEmpty {
			let vHome = home(of: inStore.id(at: Int(slots[vNext])))
			// the entry at vNext may fill the hole when its home isn't
			// between the hole (excluded) and vNext (included), cyclically
			let vDistanceToNext = (vNext - vHome) & vMask
			let vDistanceToHole = (vHole - vHome) & vMask
			if vDistanceToHole < vDistanceToNext {
				slots[vHole] = slots[vNext]
				vHole = vNext
			}
			vNext = (vNext + 1) & vMask
		}
		slots[vHole] = Self.kEmpty
		count -= 1
	}

	// doubles the number of slots
	private mutating func grow(in inStore: RecordStore) {
		let vOld = slots
		bits += 1
		slots = [Int32](repeating: Self.kEmpty, count: 1 << bits)
		let vMask = slots.count - 1
		for vPosition in vOld where vPosition != Self.kEmpty {
			var vSlot = home(of: inStore.id(at: Int(vPosition)))
			while slots[vSlot] != Self.kEmpty {
				vSlot = (vSlot + 1) & vMask
			}
			slots[vSlot] = vPosition
		}
	}

	// the same table with as few slots as its count allows
	func compacted(in inStore: RecordStore) -> PositionTable {
		var vResult = PositionTable(minimumCapacity: count)
		for vPosition in slots where vPosition != Self.kEmpty {
			vResult.insert(inStore.id(at: Int(vPosition)), at: Int(vPosition), in: inStore)
		}
		return vResult
	}
}
