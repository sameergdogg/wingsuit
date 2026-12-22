import Foundation

public enum SocketError: Error, CustomStringConvertible {
    case connect(String)
    case io(String)
    case closed
    case timeout

    public var description: String {
        switch self {
        case .connect(let m): return "connect: \(m)"
        case .io(let m): return "io: \(m)"
        case .closed: return "connection closed"
        case .timeout: return "timed out"
        }
    }
}

/// A blocking, newline-delimited Unix-domain socket. Not thread-safe: the MCP
/// relay uses one per request.
public final class LineSocket: @unchecked Sendable {
    public let fd: Int32
    private var buffer = Data()

    public init(fd: Int32) {
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { Darwin.close(fd) }

    public static func unix(path: String, timeout: TimeInterval) throws -> LineSocket {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.connect(String(cString: strerror(errno))) }
        let s = LineSocket(fd: fd)
        s.setTimeout(timeout)
        var addr = sockaddr_un.make(path)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard r == 0 else { throw SocketError.connect("\(path): \(String(cString: strerror(errno)))") }
        return s
    }

    public func setTimeout(_ seconds: TimeInterval) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - floor(seconds)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    public func writeLine(_ line: String) throws {
        var data = Data(line.utf8)
        data.append(0x0A)
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN { throw SocketError.timeout }
                    throw SocketError.io(String(cString: strerror(errno)))
                }
                off += n
            }
        }
    }

    /// Reads one line (without the newline). Throws `.closed` at EOF, `.timeout` on SO_RCVTIMEO.
    public func readLine(maxBytes: Int = 64 << 20) throws -> String {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                return String(decoding: line, as: UTF8.self)
            }
            if buffer.count > maxBytes { throw SocketError.io("line longer than \(maxBytes) bytes") }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n == 0 { throw SocketError.closed }
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { throw SocketError.timeout }
                throw SocketError.io(String(cString: strerror(errno)))
            }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }
}

extension LineSocket {
    /// True when the process on the other end was started by this one, directly or through others.
    /// The app can control the whole Mac, so its socket must only answer the `claude` it launched itself.
    public var peerIsDescendant: Bool {
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0 else { return false }
        return Self.isDescendant(pid, of: getpid())
    }

    static func isDescendant(_ pid: pid_t, of ancestor: pid_t) -> Bool {
        var p = pid
        for _ in 0..<16 {
            if p == ancestor { return true }
            if p <= 1 { return false }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(p, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
            p = pid_t(info.pbi_ppid)
        }
        return false
    }
}

extension sockaddr_un {
    static func make(_ path: String) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8.prefix(103))
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        return addr
    }
}

/// Accepts Unix-domain connections and hands each one to `handle` on its own thread.
public final class UnixLineServer: @unchecked Sendable {
    public let path: String
    private let fd: Int32

    public init(path: String) throws {
        self.path = path
        unlink(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.connect(String(cString: strerror(errno))) }
        var addr = sockaddr_un.make(path)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard r == 0 else { throw SocketError.connect("bind \(path): \(String(cString: strerror(errno)))") }
        chmod(path, 0o600)
        guard listen(fd, 8) == 0 else { throw SocketError.connect("listen: \(String(cString: strerror(errno)))") }
    }

    public func run(handle: @escaping @Sendable (LineSocket) -> Void) {
        let fd = self.fd
        Thread.detachNewThread {
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { if errno == EINTR { continue }; return }
                let s = LineSocket(fd: c)
                s.setTimeout(0) // no timeout on the server side
                Thread.detachNewThread { handle(s) }
            }
        }
    }

    deinit {
        Darwin.close(fd)
        unlink(path)
    }
}
