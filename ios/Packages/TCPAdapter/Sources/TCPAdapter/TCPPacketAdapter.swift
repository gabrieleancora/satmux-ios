import CTCPAdapter
import Foundation

/// Confine this adapter and its synchronous callbacks to a single serial queue.
/// A process hosts one lwIP instance at a time.
public final class TCPPacketAdapter {
    private var handle: OpaquePointer?
    private let onPacket: (Data, Int32) -> Void
    private let onOpen: (UInt64, String, UInt16) -> Void
    private let onData: (UInt64, Data) -> Void
    private let onEOF: (UInt64) -> Void
    private let onReset: (UInt64) -> Void

    public enum AdapterError: Error { case unavailable }

    public init(
        onPacket: @escaping (Data, Int32) -> Void,
        onOpen: @escaping (UInt64, String, UInt16) -> Void,
        onData: @escaping (UInt64, Data) -> Void,
        onEOF: @escaping (UInt64) -> Void,
        onReset: @escaping (UInt64) -> Void
    ) throws {
        self.onPacket = onPacket
        self.onOpen = onOpen
        self.onData = onData
        self.onEOF = onEOF
        self.onReset = onReset
        let callbacks = satmux_tcp_callbacks(
            packet: { context, bytes, count, family in
                guard let context, let bytes else { return }
                Unmanaged<TCPPacketAdapter>.fromOpaque(context).takeUnretainedValue()
                    .onPacket(Data(bytes: bytes, count: count), family)
            },
            opened: { context, id, host, port in
                guard let context, let host else { return }
                Unmanaged<TCPPacketAdapter>.fromOpaque(context).takeUnretainedValue()
                    .onOpen(id, String(cString: host), port)
            },
            data: { context, id, bytes, count in
                guard let context, let bytes else { return }
                Unmanaged<TCPPacketAdapter>.fromOpaque(context).takeUnretainedValue()
                    .onData(id, Data(bytes: bytes, count: count))
            },
            eof: { context, id in
                guard let context else { return }
                Unmanaged<TCPPacketAdapter>.fromOpaque(context).takeUnretainedValue().onEOF(id)
            },
            reset: { context, id in
                guard let context else { return }
                Unmanaged<TCPPacketAdapter>.fromOpaque(context).takeUnretainedValue().onReset(id)
            }
        )
        guard let instance = satmux_tcp_create(callbacks, Unmanaged.passUnretained(self).toOpaque()) else {
            throw AdapterError.unavailable
        }
        handle = instance
    }

    deinit { close() }

    public func input(_ packet: Data, family: Int32) {
        guard let handle, !packet.isEmpty else { return }
        packet.withUnsafeBytes { bytes in
            satmux_tcp_input(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, family)
        }
    }

    public func tick() {
        if let handle { satmux_tcp_tick(handle) }
    }

    /// Returns how many bytes fit in this flow's current TCP send buffer.
    public func send(_ data: Data, to id: UInt64) -> Int {
        guard let handle, !data.isEmpty else { return 0 }
        return data.withUnsafeBytes { bytes in
            satmux_tcp_send(handle, id, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
    }

    /// Increase the advertised device send window after Satmux consumes data.
    public func acknowledge(_ id: UInt64, bytes: Int) {
        if let handle, bytes > 0 { satmux_tcp_acknowledge(handle, id, bytes) }
    }

    public func finish(_ id: UInt64) {
        if let handle { satmux_tcp_finish(handle, id) }
    }

    public func reset(_ id: UInt64) {
        if let handle { satmux_tcp_reset(handle, id) }
    }

    public func close() {
        guard let handle else { return }
        self.handle = nil
        satmux_tcp_destroy(handle)
    }
}
