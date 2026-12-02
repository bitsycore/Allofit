import Foundation

// SearchText is the search form (lowercased, composed) of a name or folder
// as the index stores it: either bytes that are the search form, or the
// bytes of a plain-ASCII text whose search form is their ASCII lowercase.
// Almost all names and paths are ASCII, so most search forms are never
// stored: they're folded on the fly (see FoldScratch, compareFolded).
struct SearchText {
	// the stored bytes
	let bytes: UnsafeBufferPointer<UInt8>
	// true when the search form is bytes in ASCII lowercase
	let foldsASCII: Bool

	// a search form, after folding when needed (allocates)
	var string: String {
		if !foldsASCII { return String(decoding: bytes, as: UTF8.self) }
		return String(decoding: bytes.lazy.map(SearchText.lowercase), as: UTF8.self)
	}

	// the ASCII lowercase of one byte
	@inline(__always)
	static func lowercase(_ inByte: UInt8) -> UInt8 {
		return inByte &- 0x41 < 26 ? inByte | 0x20 : inByte
	}

	// 8 bytes of the search form from inOffset, packed big-endian, zero
	// padded: two different keys order like the search forms do (when
	// the bytes before inOffset are equal)
	func prefixKey(inOffset: Int = 0) -> UInt64 {
		var vKey: UInt64 = 0	// packed bytes
		var vShift: UInt64 = 56	// position of the next byte
		guard inOffset < bytes.count else { return 0 }
		for vByte in bytes[inOffset...].prefix(8) {
			vKey |= UInt64(foldsASCII ? Self.lowercase(vByte) : vByte) << vShift
			vShift &-= 8
		}
		return vKey
	}

	// byte order of two search forms: negative, zero or positive. Search
	// forms are lowercased NFC, where byte order is code-point order, the
	// same as String's <.
	static func compare(_ inA: SearchText, _ inB: SearchText) -> Int {
		let vCount = min(inA.bytes.count, inB.bytes.count)
		if !inA.foldsASCII && !inB.foldsASCII {
			if vCount > 0, let vA = inA.bytes.baseAddress, let vB = inB.bytes.baseAddress {
				let vOrder = memcmp(vA, vB, vCount)
				if vOrder != 0 { return Int(vOrder) }
			}
			return inA.bytes.count - inB.bytes.count
		}
		// identical bytes (the same name in many folders: index.js,
		// LICENSE...) fold the same: one memcmp settles the most common tie
		if inA.foldsASCII == inB.foldsASCII && inA.bytes.count == inB.bytes.count,
		   vCount == 0 || memcmp(inA.bytes.baseAddress!, inB.bytes.baseAddress!, vCount) == 0 {
			return 0
		}
		for vI in 0..<vCount {
			let vA = inA.foldsASCII ? lowercase(inA.bytes[vI]) : inA.bytes[vI]
			let vB = inB.foldsASCII ? lowercase(inB.bytes[vI]) : inB.bytes[vI]
			if vA != vB { return Int(vA) - Int(vB) }
		}
		return inA.bytes.count - inB.bytes.count
	}

	// the search form of inText for storage: nil when it's the ASCII
	// lowercase of the text (nothing to store), else its bytes
	static func storedForm(of inText: String) -> String? {
		if inText.utf8.allSatisfy({ $0 < 0x80 }) { return nil }
		return FileRecord.searchForm(of: inText)
	}
}

// FoldScratch is a reusable buffer turning a SearchText into the bytes of
// its search form (a copy only when folding is needed). One per thread:
// the bytes returned stay valid until the next call.
final class FoldScratch {

	// the buffer
	private var buffer: UnsafeMutablePointer<UInt8>
	// its size
	private var capacity: Int

	// empty scratch
	init() {
		capacity = 1024
		buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
	}

	// frees the buffer
	deinit {
		buffer.deallocate()
	}

	// the search form's bytes
	@inline(__always)
	func resolve(_ inText: SearchText) -> UnsafeBufferPointer<UInt8> {
		guard inText.foldsASCII else { return inText.bytes }
		let vCount = inText.bytes.count
		if vCount > capacity {
			buffer.deallocate()
			capacity = vCount
			buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
		}
		for vI in 0..<vCount {
			buffer[vI] = SearchText.lowercase(inText.bytes[vI])
		}
		return UnsafeBufferPointer(start: buffer, count: vCount)
	}
}

// Folder is one parent directory, shared by every entry it holds: its path,
// the search form of that path, and the hash values its entries need, all
// computed once per folder instead of once per entry. A large index has
// about ten entries per folder, so entries only keep a reference to theirs.
//
// Immutable, so shared freely between threads and index snapshots. The
// path lives in a buffer owned by the folder: hot loops (search, sort,
// subtree checks) read it through a stable pointer, without a String.
final class Folder: Hashable, @unchecked Sendable {

	// the 64-bit FNV-1a prime (see FileRecord.pathHash)
	private static let kFnvPrime: UInt64 = 0x0000_0100_0000_01b3

	// UTF-8 bytes of the absolute path ("" for the parent of "/")
	let pathBytes: UnsafeBufferPointer<UInt8>
	// pathHash(path): the id of the folder's own entry
	let id: UInt64
	// the search form, when it isn't the path's ASCII lowercase
	private let storedLower: UnsafeBufferPointer<UInt8>?
	// FNV-1a state after the folder's composed bytes and the "/" that
	// separates it from an entry name: an entry's id continues from here
	private let childSeed: UInt64

	// folder for inPath (no trailing slash, except for "/" itself)
	init(path inPath: String) {
		pathBytes = Self.ownedCopy(of: inPath)
		id = FileRecord.pathHash(inPath)
		storedLower = SearchText.storedForm(of: inPath).map { Self.ownedCopy(of: $0) }
		// the joined path is parent + "/" + name, except below "/" (no
		// second slash) and for "/" itself (parent "", no slash at all)
		if inPath.isEmpty {
			childSeed = FileRecord.pathHash("")
		} else if inPath == "/" {
			childSeed = FileRecord.pathHash("/")
		} else {
			childSeed = (id ^ UInt64(UInt8(ascii: "/"))) &* Self.kFnvPrime
		}
	}

	// frees the buffers
	deinit {
		UnsafeMutableRawPointer(mutating: pathBytes.baseAddress!).deallocate()
		if let vLower = storedLower {
			UnsafeMutableRawPointer(mutating: vLower.baseAddress!).deallocate()
		}
	}

	// a buffer holding inText's UTF-8 bytes, owned by the caller (never
	// a nil base address, even when empty)
	private static func ownedCopy(of inText: String) -> UnsafeBufferPointer<UInt8> {
		let vCount = inText.utf8.count	// bytes to copy
		let vStorage = UnsafeMutablePointer<UInt8>.allocate(capacity: max(vCount, 1))
		_ = UnsafeMutableBufferPointer(start: vStorage, count: vCount).initialize(from: inText.utf8)
		return UnsafeBufferPointer(start: vStorage, count: vCount)
	}

	// the absolute path (allocates: hot loops read pathBytes)
	var path: String {
		return String(decoding: pathBytes, as: UTF8.self)
	}

	// the search form of the path
	var searchText: SearchText {
		if let vLower = storedLower { return SearchText(bytes: vLower, foldsASCII: false) }
		return SearchText(bytes: pathBytes, foldsASCII: true)
	}

	// the search form of the path, as a String (allocates)
	var lower: String {
		return searchText.string
	}

	// true when the folder's path is inPath
	func hasPath(_ inPath: String) -> Bool {
		var vPath = inPath
		return vPath.withUTF8 { $0.elementsEqual(pathBytes) }
	}

	// id of the entry named inName in this folder: pathHash of the joined
	// path. Composing (NFC) the joined path is the same as composing each
	// part, since "/" never combines with what's around it.
	func childId(inName: String) -> UInt64 {
		var vName = inName
		return vName.withUTF8 { childId(inNameBytes: $0) }
	}

	// childId from the name's UTF-8 bytes
	func childId(inNameBytes: UnsafeBufferPointer<UInt8>) -> UInt64 {
		var vHash = childSeed
		for vByte in inNameBytes {
			if vByte >= 0x80 {
				// non-ASCII: hash the composed form, like pathHash
				return childIdComposed(inName: String(decoding: inNameBytes, as: UTF8.self))
			}
			vHash = (vHash ^ UInt64(vByte)) &* Self.kFnvPrime
		}
		return vHash
	}

	// childId of a non-ASCII name, hashed in composed form
	private func childIdComposed(inName: String) -> UInt64 {
		var vHash = childSeed
		for vByte in inName.precomposedStringWithCanonicalMapping.utf8 {
			vHash = (vHash ^ UInt64(vByte)) &* Self.kFnvPrime
		}
		return vHash
	}

	// same folder: same instance, or same path
	static func == (inLeft: Folder, inRight: Folder) -> Bool {
		return inLeft === inRight || inLeft.pathBytes.elementsEqual(inRight.pathBytes)
	}

	// hashes the path id, consistent with ==
	func hash(into ioHasher: inout Hasher) {
		ioHasher.combine(id)
	}
}

// FolderTable hands out one shared Folder per path. IndexState keeps one
// so entries added by live updates share the folders of the entries
// already indexed. Not thread-safe: one per owner.
struct FolderTable {

	// folder id (pathHash of its path) -> folder
	private var folders: [UInt64: Folder] = [:]
	// table size after the last sweep (sweeps run as it doubles)
	private var sizeAfterSweep = 0

	// empty table
	init() {}

	// number of folders known
	var count: Int { folders.count }

	// the shared folder equal to inFolder: inFolder itself when it's new.
	// A folder of another path with the same id (a hash collision) is
	// returned as is, without sharing.
	mutating func shared(_ inFolder: Folder) -> Folder {
		if let vFound = folders[inFolder.id] {
			if vFound == inFolder { return vFound }
			return inFolder
		}
		folders[inFolder.id] = inFolder
		if folders.count > max(2 * sizeAfterSweep, 4096) {
			sweep()
		}
		return inFolder
	}

	// drops the folders only this table still references (folders of
	// deleted entries)
	mutating func sweep() {
		var vUnused: [UInt64] = []
		var vIndex = folders.values.startIndex
		while vIndex != folders.values.endIndex {
			if isKnownUniquelyReferenced(&folders.values[vIndex]) {
				vUnused.append(folders.keys[vIndex])
			}
			folders.values.formIndex(after: &vIndex)
		}
		for vId in vUnused {
			folders.removeValue(forKey: vId)
		}
		sizeAfterSweep = folders.count
	}
}
