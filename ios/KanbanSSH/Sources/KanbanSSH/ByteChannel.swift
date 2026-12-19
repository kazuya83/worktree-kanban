import Foundation
import KanbanCore
import NIOCore
import NIOSSH

// 行の送受信（WireClient）の下にある、バイトの通り道。
// 本番は SSH の direct-tcpip チャネル、テストはふつうの TCP。どちらも同じ形にして、JSON の層を同じコードで動かす。

/// バイトの通り道（1回の接続に1つ。閉じたら作り直す）
public protocol ByteChannel: Sendable {
    /// 届いたバイト列（届いたままの切れ目。日本語の途中で切れていることもある）。相手が閉じたら終わる
    var incoming: AsyncStream<Data> { get }
    func write(_ data: Data) async throws
    func close() async
}

/// NIO のチャネルを ByteChannel にしたもの
final class NIOByteChannel: ByteChannel, @unchecked Sendable {
    let channel: Channel
    let incoming: AsyncStream<Data>
    private let onClose: @Sendable () async -> Void

    init(channel: Channel, incoming: AsyncStream<Data>, onClose: @escaping @Sendable () async -> Void = {}) {
        self.channel = channel
        self.incoming = incoming
        self.onClose = onClose
    }

    func write(_ data: Data) async throws {
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        do {
            try await channel.writeAndFlush(buffer).get()
        } catch {
            throw TransportError.connectionLost
        }
    }

    func close() async {
        try? await channel.close().get()
        await onClose()
    }
}

/// 届いたバイト列を AsyncStream に流す（チャネルの最後に置く）
final class InboundStreamHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let continuation: AsyncStream<Data>.Continuation

    init(_ continuation: AsyncStream<Data>.Continuation) {
        self.continuation = continuation
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let bytes = buffer.readBytes(length: buffer.readableBytes), !bytes.isEmpty {
            continuation.yield(Data(bytes))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        continuation.finish()
        context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        // 相手が送る側を閉じた（ホストが切った）
        if let e = event as? ChannelEvent, e == .inputClosed {
            continuation.finish()
            context.close(promise: nil)
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        continuation.finish()
        context.close(promise: nil)
    }
}

/// SSH のチャネルのデータ（SSHChannelData）と、ふつうのバイト列（ByteBuffer）を詰め替える
final class SSHChannelDataCodec: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let d = unwrapInboundIn(data)
        // direct-tcpip では .channel だけが使われる
        guard case .channel = d.type, case .byteBuffer(let buffer) = d.data else { return }
        context.fireChannelRead(wrapInboundOut(buffer))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))), promise: promise)
    }
}
