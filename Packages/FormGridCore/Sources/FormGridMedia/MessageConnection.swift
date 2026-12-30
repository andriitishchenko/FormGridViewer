import FormGridCore
import Foundation
import Network

/// The way back to a camera, whatever it is connected by.
protocol MessageLink: AnyObject, Sendable {
    func send(_ message: WireMessage)
    func close()
    /// Lets queued messages leave before closing.
    func closeAfterSending()
}

extension MessageConnection: MessageLink {
    func close() { close(nil) }
}

/// Sends and receives `WireMessage` over one connection. All callbacks run on `queue`.
final class MessageConnection: @unchecked Sendable {
    let connection: NWConnection
    private let queue: DispatchQueue
    private let onMessage: @Sendable (WireMessage) -> Void
    private let onClose: @Sendable (Error?) -> Void
    private var isClosed = false
    /// Messages handed to the system but not sent yet.
    private(set) var pendingSends = 0

    init(_ connection: NWConnection, queue: DispatchQueue, onReady: @escaping @Sendable () -> Void,
         onMessage: @escaping @Sendable (WireMessage) -> Void, onClose: @escaping @Sendable (Error?) -> Void) {
        self.connection = connection
        self.queue = queue
        self.onMessage = onMessage
        self.onClose = onClose
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                onReady()
                self?.receiveHeader()
            // Waiting means "cannot connect now". The owner retries, so there is one retry policy.
            case .waiting(let error), .failed(let error): self?.close(error)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func send(_ message: WireMessage) {
        guard !isClosed, let data = try? message.encoded() else { return }
        pendingSends += 1
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            self?.pendingSends -= 1
            if let error { self?.close(error) }
        })
    }

    func close(_ error: Error?) {
        guard !isClosed else { return }
        isClosed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose(error)
    }

    func closeAfterSending() {
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.close(nil) }
    }

    private func receive(_ count: Int, then handle: @escaping @Sendable (Data) throws -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, error in
            guard let self, !isClosed else { return }
            guard let data, data.count == count else { return close(error) }
            do { try handle(data) } catch { close(error) }
        }
    }

    private func receiveHeader() {
        receive(WireMessage.headerLength) { [weak self] data in
            let (type, length) = try WireMessage.parseHeader(data)
            if length == 0 {
                self?.deliver(try WireMessage(type: type, body: Data()))
            } else {
                self?.receive(length) { [weak self] in self?.deliver(try WireMessage(type: type, body: $0)) }
            }
        }
    }

    private func deliver(_ message: WireMessage) {
        onMessage(message)
        if !isClosed { receiveHeader() }
    }
}
