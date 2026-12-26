// SPDX-License-Identifier: MPL-2.0
import Darwin
import Foundation
import Testing
import LinkModel

// MARK: - RFC 6455 Frame-Level Robustness (Coalesced / Split TCP, Fragmentation, Ping/Pong, Extended Lengths)

private func rawLoopbackClient(port: UInt16) throws -> Int32 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard fd >= 0 else { throw V20WiFiSafetyError.socketFailure("socket failed") }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    _ = inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
    let res = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard res == 0 else {
        Darwin.close(fd)
        throw V20WiFiSafetyError.socketFailure("connect failed errno=\(errno)")
    }
    let upgrade = "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    try V20WiFiWebSocketServer.writeAll(fd: fd, data: Data(upgrade.utf8))
    var rsp = Data()
    let delim = Data("\r\n\r\n".utf8)
    while rsp.range(of: delim) == nil {
        var b: UInt8 = 0
        let n = Darwin.recv(fd, &b, 1, 0)
        guard n == 1 else {
            Darwin.close(fd)
            throw V20WiFiSafetyError.webSocketProtocolError("EOF during upgrade")
        }
        rsp.append(b)
    }
    return fd
}

private func withLoopbackServer(
    _ body: (V20WiFiWebSocketServer, Int32) throws -> Void
) throws {
    let server = V20WiFiWebSocketServer(bindIP: "127.0.0.1", port: 0, bindInterfaceName: nil)
    try server.start()
    // The client handshake (which blocks reading the 101 response) MUST run concurrently
    // with accept: the server only answers the Upgrade after accepting the connection.
    final class HandshakeBox: @unchecked Sendable {
        var fd: Int32 = -1
        var error: Error?
    }
    let box = HandshakeBox()
    let sem = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        do {
            box.fd = try rawLoopbackClient(port: server.boundPort)
        } catch {
            box.error = error
        }
        sem.signal()
    }
    _ = try server.tryAcceptClient(timeoutSeconds: 5)
    guard sem.wait(timeout: .now() + 5) == .success else {
        server.stop()
        throw V20WiFiSafetyError.webSocketProtocolError("loopback client handshake timed out")
    }
    if let error = box.error { server.stop(); throw error }
    let fd = box.fd
    defer {
        Darwin.close(fd)
        server.stop()
    }
    try body(server, fd)
}

@Test func coalescedFramesAndSplitWritesAreParsedCorrectly() throws {
    try withLoopbackServer { server, fd in
        let payloadA = Data((0..<64).map { UInt8($0 & 0xFF) })
        let payloadB = Data((0..<37).map { UInt8((255 - $0) & 0xFF) })

        // 1) 粘包: two complete masked binary frames written in a SINGLE TCP send.
        var coalesced = V20WiFiWebSocketServer.encodeFrame(opcode: 0x02, payload: payloadA, masked: true)
        coalesced.append(V20WiFiWebSocketServer.encodeFrame(opcode: 0x02, payload: payloadB, masked: true))
        try V20WiFiWebSocketServer.writeAll(fd: fd, data: coalesced)

        let gotA = try server.receiveBinary(timeoutSeconds: 5)
        let gotB = try server.receiveBinary(timeoutSeconds: 5)
        #expect(gotA == payloadA)
        #expect(gotB == payloadB)

        // 2) 拆包: one frame header, extended length, and payload split across multiple TCP writes.
        let payloadC = Data((0..<300).map { UInt8(($0 * 3) & 0xFF) }) // forces 126 extended length
        let frameC = V20WiFiWebSocketServer.encodeFrame(opcode: 0x02, payload: payloadC, masked: true)
        let head = Data(frameC.prefix(3))
        let mid = Data(frameC.dropFirst(3).prefix(80))
        let tail = Data(frameC.dropFirst(83))
        try V20WiFiWebSocketServer.writeAll(fd: fd, data: head)
        Thread.sleep(forTimeInterval: 0.05)
        try V20WiFiWebSocketServer.writeAll(fd: fd, data: mid)
        Thread.sleep(forTimeInterval: 0.05)
        try V20WiFiWebSocketServer.writeAll(fd: fd, data: tail)

        let gotC = try server.receiveBinary(timeoutSeconds: 5)
        #expect(gotC == payloadC)
    }
}

@Test func fragmentedBinaryMessageWithInterleavedPingAutoPongs() throws {
    try withLoopbackServer { server, fd in
        let part1 = Data("fragment-one/".utf8)
        let part2 = Data("fragment-two".utf8)
        let pingPayload = Data([0xDE, 0xAD])

        // Fragment 1 (FIN=0), a Ping, then the continuation (FIN=1).
        // encodeFrame always sets FIN=1, so clear FIN on the first fragment manually.
        var frag1 = V20WiFiWebSocketServer.encodeFrame(opcode: 0x02, payload: part1, masked: true)
        frag1[0] = 0x02 // FIN=0, opcode=binary
        let ping = V20WiFiWebSocketServer.encodeFrame(opcode: 0x09, payload: pingPayload, masked: true)
        var cont = V20WiFiWebSocketServer.encodeFrame(opcode: 0x00, payload: part2, masked: true)
        cont[0] = 0x80 // FIN=1, opcode=continuation
        var frames = Data()
        frames.append(frag1)
        frames.append(ping)
        frames.append(cont)
        try V20WiFiWebSocketServer.writeAll(fd: fd, data: frames)

        let assembled = try server.receiveBinary(timeoutSeconds: 5)
        #expect(assembled == part1 + part2)

        // The server must have answered the Ping with a Pong carrying the same payload.
        let pong = try V20WiFiWebSocketServer.readFrame(fd: fd, timeoutSeconds: 5)
        #expect(pong.opcode == 0x0A)
        #expect(pong.payload == pingPayload)
    }
}

@Test func extendedLengthFrames126And127AreReceivedIntact() throws {
    try withLoopbackServer { server, fd in
        // 126 form: 200-byte payload.
        let payload126 = Data((0..<200).map { UInt8(($0 & 0xFF) ^ 0x5A) })
        try V20WiFiWebSocketServer.writeAll(
            fd: fd,
            data: V20WiFiWebSocketServer.encodeFrame(opcode: 0x02, payload: payload126, masked: true)
        )
        let got126 = try server.receiveBinary(timeoutSeconds: 5)
        #expect(got126 == payload126)

        // 127 form: 70_000-byte payload.
        var payload127 = Data(count: 70_000)
        for i in payload127.indices {
            payload127[i] = UInt8((i * 31 &+ 7) & 0xFF)
        }
        try V20WiFiWebSocketServer.writeAll(
            fd: fd,
            data: V20WiFiWebSocketServer.encodeFrame(opcode: 0x02, payload: payload127, masked: true)
        )
        let got127 = try server.receiveBinary(timeoutSeconds: 5)
        #expect(got127 == payload127)
        #expect(got127.count == 70_000)
    }
}

@Test func serverCloseFrameAndEofAreReportedCleanly() throws {
    try withLoopbackServer { server, fd in
        // Client sends a Close frame -> server replies Close and surfaces a protocol error.
        try V20WiFiWebSocketServer.writeAll(
            fd: fd,
            data: V20WiFiWebSocketServer.encodeFrame(opcode: 0x08, payload: Data([0x03, 0xE8]), masked: true)
        )
        #expect(throws: (any Error).self) {
            _ = try server.receiveBinary(timeoutSeconds: 5)
        }
    }
}
