import Foundation
import Darwin

/// Direct UART transport. Construct, send and close on the same serial queue.
final class SerialPort {
    static func paths() -> [String] {
        let prefixes = ["cu.usbserial", "cu.wchusb", "cu.usbmodem", "cu.slab_usbtouart",
                        "cu.usb-serial", "cu.usb_uart", "cu.pl2303"]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return names.filter { name in
            prefixes.contains { name.lowercased().hasPrefix($0) }
        }.sorted().map { "/dev/" + $0 }
    }

    private let fd: Int32
    private var original: termios
    private var reader: DispatchSourceRead?
    private let onReceive: ([UInt8]) -> Void
    private let onDisconnect: () -> Void

    init(path: String, baud: Int, queue: DispatchQueue,
         onReceive: @escaping ([UInt8]) -> Void, onDisconnect: @escaping () -> Void) throws {
        guard baud > 0 else { throw POSIXError(.EINVAL) }
        let port = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
        guard port >= 0 else { throw Self.error() }
        var saved = termios()
        do {
            // Darwin's pseudo-terminals and some drivers accept TIOCEXCL without
            // enforcing it. Also take an advisory lock against a second instance.
            if flock(port, LOCK_EX | LOCK_NB) != 0 && errno != ENOTSUP && errno != EOPNOTSUPP {
                throw Self.error()
            }
            guard tcgetattr(port, &saved) == 0, ioctl(port, TIOCEXCL) == 0 else {
                throw Self.error()
            }
            var raw = saved
            cfmakeraw(&raw)
            raw.c_cflag = tcflag_t(CLOCAL | CREAD | CS8) // 8N1, no hardware flow control
            raw.c_iflag = 0 // No XON/XOFF, keep every input byte.
            withUnsafeMutableBytes(of: &raw.c_cc) { cc in
                cc[Int(VMIN)] = 1
                cc[Int(VTIME)] = 0
            }
            guard cfsetspeed(&raw, speed_t(baud)) == 0, tcsetattr(port, TCSANOW, &raw) == 0 else {
                let failure = Self.error()
                _ = tcsetattr(port, TCSANOW, &saved)
                _ = ioctl(port, TIOCNXCL)
                throw failure
            }
        } catch {
            Darwin.close(port)
            throw error
        }

        self.fd = port
        self.original = saved
        self.onReceive = onReceive
        self.onDisconnect = onDisconnect
        let source = DispatchSource.makeReadSource(fileDescriptor: port, queue: queue)
        reader = source
        source.setEventHandler { [weak self] in self?.readAvailable() }
        // Dispatch may still reference this descriptor until cancellation finishes.
        source.setCancelHandler { Darwin.close(port) }
        source.activate()
    }

    private func readAvailable() {
        guard reader != nil else { return }
        var bytes = [UInt8](repeating: 0, count: 1024)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
        if count > 0 {
            onReceive(Array(bytes.prefix(count)))
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            close()
            onDisconnect()
        }
    }

    func send(_ bytes: [UInt8]) throws {
        guard reader != nil else { throw POSIXError(.EBADF) }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            // Bound the wait on a saturated UART so control events cannot stall indefinitely.
            let deadline = DispatchTime.now() + .milliseconds(40)
            while offset < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if count > 0 {
                    offset += count
                } else if count == 0 {
                    throw POSIXError(.EIO)
                } else if errno == EAGAIN {
                    var item = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let result = poll(&item, 1, 5)
                    if result < 0 && errno != EINTR { throw Self.error() }
                    if item.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { throw POSIXError(.EIO) }
                } else if errno != EINTR {
                    throw Self.error()
                }
                if offset < buffer.count && DispatchTime.now() >= deadline { throw POSIXError(.ETIMEDOUT) }
            }
        }
    }

    func close() {
        guard let source = reader else { return }
        reader = nil
        _ = tcsetattr(fd, TCSANOW, &original)
        _ = ioctl(fd, TIOCNXCL)
        _ = flock(fd, LOCK_UN)
        source.cancel()
    }

    deinit { close() }

    private static func error() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
