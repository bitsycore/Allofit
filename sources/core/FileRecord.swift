import Foundation

// FileRecord is one filesystem entry as handed to the UI, the actions and
// the index updates. The index itself doesn't keep FileRecords: RecordStore
// holds the same values packed in columns, and builds a FileRecord on
// demand (see RecordStore). The parent folder is a shared Folder.
struct FileRecord: Identifiable, Hashable, Sendable {

	// stable identifier derived from the absolute path (see pathHash). Also
	// the key of IndexState's lookup table, and the SwiftUI row identity -
	// being deterministic, it survives updates and relaunches so the
	// selection doesn't jump when a file changes under it.
	let id: UInt64
	// last path component (file or directory name)
	let name: String
	// parent directory, shared with the entry's siblings
	let folder: Folder
	// size in bytes (0 for directories)
	let size: Int64
	// creation timestamp
	let dateCreated: Date
	// last modification timestamp
	let dateModified: Date
	// true if this entry is a directory
	let isDirectory: Bool
	// lowercased, NFC-normalized name used for case-insensitive matching.
	// Shares the name's storage when the name is already in that form.
	let nameLower: String

	// builds a record in inFolder
	init(name inName: String,
		 folder inFolder: Folder,
		 size inSize: Int64,
		 dateCreated inDateCreated: Date,
		 dateModified inDateModified: Date,
		 isDirectory inIsDirectory: Bool) {
		self.id = inFolder.childId(inName: inName)
		self.name = inName
		self.folder = inFolder
		self.size = inSize
		self.dateCreated = inDateCreated
		self.dateModified = inDateModified
		self.isDirectory = inIsDirectory
		self.nameLower = FileRecord.sharedSearchForm(of: inName)
	}

	// builds a record in a folder of its own (tests, one-off records: the
	// index shares folders between siblings when it stores them)
	init(name inName: String,
		 parentPath inParentPath: String,
		 size inSize: Int64,
		 dateCreated inDateCreated: Date,
		 dateModified inDateModified: Date,
		 isDirectory inIsDirectory: Bool) {
		self.init(name: inName, folder: Folder(path: inParentPath), size: inSize,
				  dateCreated: inDateCreated, dateModified: inDateModified, isDirectory: inIsDirectory)
	}

	// record with every value given, id and search form included (built
	// back from RecordStore's columns, which hold them already)
	init(id inId: UInt64,
		 name inName: String,
		 nameLower inNameLower: String,
		 folder inFolder: Folder,
		 size inSize: Int64,
		 dateCreated inDateCreated: Date,
		 dateModified inDateModified: Date,
		 isDirectory inIsDirectory: Bool) {
		self.id = inId
		self.name = inName
		self.nameLower = inNameLower
		self.folder = inFolder
		self.size = inSize
		self.dateCreated = inDateCreated
		self.dateModified = inDateModified
		self.isDirectory = inIsDirectory
	}

	// the same record in inFolder, which must have the same path as its
	// own (used to share one Folder between siblings)
	func moved(toFolder inFolder: Folder) -> FileRecord {
		return FileRecord(id: id, name: name, nameLower: nameLower, folder: inFolder, size: size,
						  dateCreated: dateCreated, dateModified: dateModified, isDirectory: isDirectory)
	}

	// parent directory absolute path
	var parentPath: String { folder.path }
	// lowercased, NFC-normalized parent path (allocates: hot loops read
	// folder.searchText instead)
	var parentLower: String { folder.lower }

	// returns the absolute full path computed from parent and name
	var fullPath: String {
		if parentPath.isEmpty { return name }
		if parentPath == "/" { return "/" + name }
		return parentPath + "/" + name
	}

	// ===========================
	// MARK: Normalization / hashing
	// ===========================

	// lowercases and canonically composes a string so byte-level matching
	// behaves like a case-insensitive, normalization-insensitive compare.
	// Pure-ASCII strings (the vast majority) skip the NFC pass.
	static func searchForm(of inString: String) -> String {
		let vLower = inString.lowercased()
		if vLower.utf8.allSatisfy({ $0 < 0x80 }) { return vLower }
		return vLower.precomposedStringWithCanonicalMapping
	}

	// search form that reuses the input's storage when nothing changes
	static func sharedSearchForm(of inString: String) -> String {
		let vForm = searchForm(of: inString)
		// compare bytes: String's == ignores the normalization form, so a
		// lowercase name stored decomposed would keep its decomposed bytes
		// and miss every (composed) query typed with accents
		return vForm.utf8.elementsEqual(inString.utf8) ? inString : vForm
	}

	// 64-bit FNV-1a offset basis and prime
	private static let kFnvOffset: UInt64 = 0xcbf2_9ce4_8422_2325
	private static let kFnvPrime: UInt64 = 0x0000_0100_0000_01b3

	// FNV-1a hash of an absolute path's UTF-8 bytes. Deterministic across
	// processes (unlike Hasher, which is randomly seeded per launch).
	// Non-ASCII paths are hashed in composed (NFC) form: APFS accepts both
	// "é" and "e + combining accent" for the same file, and FSEvents and the
	// directory enumerator don't always report the same form.
	static func pathHash(_ inPath: String) -> UInt64 {
		var vHash = kFnvOffset
		if !isASCII(inPath) {
			for vByte in inPath.precomposedStringWithCanonicalMapping.utf8 {
				vHash = (vHash ^ UInt64(vByte)) &* kFnvPrime
			}
			return vHash
		}
		for vByte in inPath.utf8 {
			vHash = (vHash ^ UInt64(vByte)) &* kFnvPrime
		}
		return vHash
	}

	// true when the string is plain ASCII (no normalization ambiguity)
	private static func isASCII(_ inString: String) -> Bool {
		return inString.utf8.allSatisfy { $0 < 0x80 }
	}

	// same value as pathHash(fullPath) but computed from the parent + name
	// without allocating the joined string (ASCII fast path)
	static func pathHash(inParent: String, inName: String) -> UInt64 {
		if inParent.isEmpty { return pathHash(inName) }
		if !isASCII(inParent) || !isASCII(inName) {
			return pathHash(inParent == "/" ? "/" + inName : inParent + "/" + inName)
		}
		var vHash = kFnvOffset
		for vByte in inParent.utf8 {
			vHash = (vHash ^ UInt64(vByte)) &* kFnvPrime
		}
		if inParent != "/" {
			vHash = (vHash ^ UInt64(UInt8(ascii: "/"))) &* kFnvPrime
		}
		for vByte in inName.utf8 {
			vHash = (vHash ^ UInt64(vByte)) &* kFnvPrime
		}
		return vHash
	}
}

// Sort modes for FileRecord lists. Defined at file scope so both Preferences
// (which persists the last choice) and AppModel can reference it without a
// circular dependency.
enum FileSortDescriptor: String, CaseIterable, Identifiable {
	case nameAscending, nameDescending
	case sizeAscending, sizeDescending
	case createdAscending, createdDescending
	case modifiedAscending, modifiedDescending
	case pathAscending, pathDescending
	var id: String { rawValue }
}
