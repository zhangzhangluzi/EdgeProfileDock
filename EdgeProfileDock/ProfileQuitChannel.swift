import AppKit
import Darwin
import Foundation

enum ProfileQuitResult: UInt8 {
    case closed
    case accessibilityRequired
    case unavailable
    case stillOpen
}

enum ProfileQuitChannel {
    static let closeTimeout: TimeInterval = 8
    static func request(at path: String, from managerPID: pid_t) -> ProfileQuitResult {
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { return .unavailable }
        defer { Darwin.close(socket) }

        var timeout = timeval(tv_sec: Int(closeTimeout) + 2, tv_usec: 0)
        guard setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              withAddress(path, { connect(socket, $0, $1) }) == 0,
              peerPID(socket) == managerPID else { return .unavailable }

        var response: UInt8 = 0
        guard recv(socket, &response, 1, 0) == 1 else { return .unavailable }
        return ProfileQuitResult(rawValue: response) ?? .unavailable
    }

    fileprivate static func withAddress(
        _ path: String, _ operation: (UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) -> Int32? {
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            bytes.withUnsafeBytes { source in destination.copyBytes(from: source) }
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                operation($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    fileprivate static func peerPID(_ socket: Int32) -> pid_t? {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        return pid
    }
}

final class ProfileQuitServer {
    let path: String
    private let source: DispatchSourceRead
    private let terminateObserver: NSObjectProtocol

    @MainActor
    init?(_ handle: @escaping @MainActor (pid_t, @escaping (ProfileQuitResult) -> Void) -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("epd-quit-\(UUID().uuidString.prefix(12))", isDirectory: true)
        let path = directory.appendingPathComponent("socket").path
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { return nil }
        guard (try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )) != nil else {
            Darwin.close(socket)
            return nil
        }
        var ready = false
        defer {
            if !ready {
                Darwin.close(socket)
                try? FileManager.default.removeItem(at: directory)
            }
        }
        guard ProfileQuitChannel.withAddress(path, { bind(socket, $0, $1) }) == 0,
            fcntl(socket, F_SETFL, O_NONBLOCK) == 0,
            listen(socket, 8) == 0 else { return nil }

        self.path = path
        source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: .main)
        source.setEventHandler {
            let client = accept(socket, nil, nil)
            guard client >= 0 else { return }
            var noSignal: Int32 = 1
            guard let pid = ProfileQuitChannel.peerPID(client),
                  setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                Darwin.close(client)
                return
            }
            let reply = ProfileQuitReply(client)
            MainActor.assumeIsolated {
                handle(pid, reply.send)
            }
        }
        source.setCancelHandler {
            Darwin.close(socket)
            try? FileManager.default.removeItem(at: directory)
        }
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { _ in
            try? FileManager.default.removeItem(at: directory)
        }
        ready = true
        source.activate()
    }

    deinit {
        NotificationCenter.default.removeObserver(terminateObserver)
        source.cancel()
    }
}

private final class ProfileQuitReply {
    private var socket: Int32

    init(_ socket: Int32) { self.socket = socket }

    func send(_ result: ProfileQuitResult) {
        guard socket >= 0 else { return }
        var byte = result.rawValue
        _ = Darwin.send(socket, &byte, 1, 0)
        Darwin.close(socket)
        socket = -1
    }

    deinit {
        if socket >= 0 { Darwin.close(socket) }
    }
}
