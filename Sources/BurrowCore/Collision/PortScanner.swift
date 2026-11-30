import Darwin

/// A TCP socket some process is listening on.
public struct PortListener: Hashable, Sendable, CustomStringConvertible {
    public var pid: Int32
    public var processName: String
    public var address: String
    public var port: Int

    public var description: String { "\(processName) (pid \(pid))" }
}

/// Finds which processes already listen on a port.
public enum PortScanner {
    /// Every listening TCP socket of processes this user may inspect, via
    /// libproc. Root-owned daemons aren't visible; ``canBind(_:)`` covers them.
    /// Takes a few milliseconds.
    public static func listeners() -> [PortListener] {
        var result: [PortListener] = []
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(estimate) * 2)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
        guard count > 0 else { return [] }

        for pid in pids.prefix(Int(count)) where pid > 0 {
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard size > 0 else { continue }
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.size)
            let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, size)
            guard filled > 0 else { continue }

            var name: String?
            for fd in fds.prefix(Int(filled) / MemoryLayout<proc_fdinfo>.size)
            where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                let infoSize = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize,
                      info.psi.soi_kind == SOCKINFO_TCP,
                      info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN
                else { continue }

                let endpoint = info.psi.soi_proto.pri_tcp.tcpsi_ini
                let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: endpoint.insi_lport)))
                let address: String
                if endpoint.insi_vflag & UInt8(INI_IPV4) != 0 {
                    var raw = endpoint.insi_laddr.ina_46.i46a_addr4
                    address = format(AF_INET, &raw)
                } else {
                    var raw = endpoint.insi_laddr.ina_6
                    address = format(AF_INET6, &raw)
                }
                if name == nil { name = processName(pid) }
                result.append(PortListener(pid: pid, processName: name!, address: address, port: port))
            }
        }
        return result
    }

    /// Listeners held by other programs. Leaves out this process and a child
    /// of it that hasn't become its own program yet: a process this one just
    /// started (ssh, a hook) briefly carries this one's name and a copy of
    /// its sockets, which would read as "port used by Burrow".
    public static func otherPrograms(_ listeners: [PortListener]) -> [PortListener] {
        let me = getpid()
        let myName = processName(me)
        return listeners.filter { listener in
            listener.pid != me && !(listener.processName == myName && parentPID(of: listener.pid) == me)
        }
    }

    static func parentPID(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(info.pbi_ppid)
    }

    /// Listeners that would clash with a local endpoint.
    public static func owners(of endpoint: Endpoint, in listeners: [PortListener], excluding pids: Set<Int32> = []) -> [PortListener] {
        guard endpoint.side == .local else { return [] }
        return listeners.filter {
            $0.port == endpoint.port && !pids.contains($0.pid)
                && CollisionEngine.addressesOverlap([$0.address], endpoint.addresses)
        }
    }

    /// Tries to bind each concrete address of a local endpoint, as ssh would
    /// (with SO_REUSEADDR). Catches ports held by processes libproc can't see.
    public static func canBind(_ endpoint: Endpoint) -> Bool {
        guard endpoint.side == .local else { return true }
        for address in endpoint.addresses {
            let family = CollisionEngine.isIPv6(address) ? AF_INET6 : AF_INET
            guard let bound = tryBind(address: address, port: endpoint.port, family: family) else {
                continue // A hostname or something unparseable: let ssh decide.
            }
            if !bound { return false }
        }
        return true
    }

    /// nil if the address can't be parsed; otherwise whether bind() succeeded.
    private static func tryBind(address: String, port: Int, family: Int32) -> Bool? {
        let fd = socket(family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))

        if family == AF_INET6 {
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(UInt16(port).bigEndian)
            guard inet_pton(AF_INET6, address, &addr.sin6_addr) == 1 else { return nil }
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
                }
            }
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else { return nil }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    private static func format(_ family: Int32, _ raw: UnsafeRawPointer) -> String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(family, raw, &buffer, socklen_t(buffer.count)) != nil else { return "?" }
        return decode(buffer)
    }

    private static func processName(_ pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? decode(buffer) : "pid \(pid)"
    }

    /// A NUL-terminated C buffer as a String.
    private static func decode(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
