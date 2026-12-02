import Foundation
import Darwin

// IndexerLock enforces single-writer access to the on-disk index using an
// advisory flock(2) on a sentinel file. Whoever grabs the lock is the
// canonical indexer; competing processes (a second GUI, an old service that
// didn't exit cleanly) fall back to reader mode and just watch the cache
// file for updates.
//
// The lock is released automatically when the process exits or when unlock()
// closes the file descriptor. flock rather than fcntl (POSIX) locks: a POSIX
// lock is dropped when the process closes ANY descriptor on the file, and
// the diagnostics read the holder's pid from this same file every few
// seconds - which silently released the lock and let a second indexer in.
// A flock belongs to this descriptor only.
final class IndexerLock {

	// path of the lock sentinel file (one per cache location)
	let path: String
	// open descriptor, -1 when not locked
	private var fileDescriptor: Int32 = -1

	// creates an unlocked handle for the sentinel file at inPath
	init(path inPath: String) {
		self.path = inPath
	}

	// releases the lock together with the handle
	deinit {
		unlock()
	}

	// attempts to acquire the lock without blocking
	// returns true on success, false if another process already holds it
	func tryLock() -> Bool {
		guard fileDescriptor < 0 else { return true }

		let vDir = (path as NSString).deletingLastPathComponent
		try? FileManager.default.createDirectory(
			atPath: vDir,
			withIntermediateDirectories: true
		)

		let vFd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
		if vFd < 0 { return false }

		if flock(vFd, LOCK_EX | LOCK_NB) != 0 {
			close(vFd)
			return false
		}

		// write pid for diagnostics (ftruncate first so the file stays small)
		_ = ftruncate(vFd, 0)
		let vPidString = "\(getpid())\n"
		vPidString.withCString { vCstr in
			_ = write(vFd, vCstr, strlen(vCstr))
		}
		fileDescriptor = vFd
		return true
	}

	// releases the lock (also runs at deinit)
	func unlock() {
		if fileDescriptor >= 0 {
			close(fileDescriptor)
			fileDescriptor = -1
		}
	}

	// reads the pid currently holding the lock, if any (best-effort)
	static func readHolderPid(path inPath: String) -> Int32? {
		guard let vData = try? Data(contentsOf: URL(fileURLWithPath: inPath)),
			  let vStr = String(data: vData, encoding: .utf8),
			  let vPid = Int32(vStr.trimmingCharacters(in: .whitespacesAndNewlines))
		else { return nil }
		return vPid
	}
}
