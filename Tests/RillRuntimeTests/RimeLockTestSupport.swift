import Darwin
import Foundation

/// Keep the same open file description alive as a child would between fork and exec.
func duplicateRimeLock(at url: URL) throws -> Int32 {
  var lock = stat()
  guard lstat(url.path, &lock) == 0 else { throw CocoaError(.fileReadUnknown) }
  let existing = (0..<getdtablesize()).first { descriptor in
    var file = stat()
    return fstat(descriptor, &file) == 0 && file.st_dev == lock.st_dev && file.st_ino == lock.st_ino
  }
  guard let descriptor = existing else { throw CocoaError(.fileNoSuchFile) }
  let copy = dup(descriptor)
  guard copy >= 0 else { throw CocoaError(.fileReadUnknown) }
  return copy
}
