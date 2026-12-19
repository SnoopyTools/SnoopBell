import Foundation
import Darwin

/// Minimal unconnected IPv4 UDP socket: sends to one relay address and
/// accepts datagrams from anywhere (the relay may answer from another port).
final class UDPSocket {
    private var fd: Int32 = -1
    private var remote = sockaddr_in()
    private var source: DispatchSourceRead?
    private let queue: DispatchQueue

    /// Called on the socket's queue for every datagram received.
    var onPacket: ((Data) -> Void)?

    private(set) var localPort: UInt16 = 0

    init?(host: String, port: UInt16, queue: DispatchQueue) {
        self.queue = queue
        guard let addr = Self.resolveIPv4(host) else { return nil }
        remote = addr
        remote.sin_port = port.bigEndian

        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        // Bind to an ephemeral port now so we can report it.
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = 0
        local.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { Darwin.close(fd); return nil }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        localPort = UInt16(bigEndian: actual.sin_port)

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let socketFD = fd
        src.setEventHandler { [weak self] in self?.readAvailable() }
        src.setCancelHandler { Darwin.close(socketFD) }
        source = src
        src.resume()
    }

    deinit { close() }

    func send(_ data: Data) {
        guard fd >= 0 else { return }
        var addr = remote
        data.withUnsafeBytes { buf in
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    func close() {
        source?.cancel()
        source = nil
        fd = -1
    }

    private func readAvailable() {
        var buf = [UInt8](repeating: 0, count: 4096)
        while fd >= 0 {
            let n = recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            onPacket?(Data(buf[0..<n]))
        }
    }

    private static func resolveIPv4(_ host: String) -> sockaddr_in? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let info = result else { return nil }
        defer { freeaddrinfo(result) }
        guard let sa = info.pointee.ai_addr else { return nil }
        return sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
    }
}
