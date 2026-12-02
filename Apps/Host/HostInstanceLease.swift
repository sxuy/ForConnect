import Foundation
import Darwin

/// Registering the login agent can start another copy while the UI instance is running.
/// Both copies would otherwise compete for the same paired host identity on the server.
enum HostInstanceLease {
    private static var descriptor: Int32 = -1
    static func acquire() throws -> Bool {
        if descriptor >= 0 { return true }
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("org.forconnect.app", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent("host-instance.lock").path
        let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG else { close(fd); throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return false }
        descriptor = fd; return true
    }
}
