#if os(macOS)
import Foundation
import CoreGraphics

/// All three sockets are bound to one explicit ADB serial. Direct localabstract
/// services avoid forwarding TCP ports and allow both Android phones to run at once.
struct ScrcpyTransport: Sendable {
    let size: CGSize
    let serial: String
    let path: String
    let shell: ADBConnection
    let video: ADBConnection
    let control: ADBConnection

    static func open(serial: String, framesPerSecond: Int32, maxSize: Int) async throws -> ScrcpyTransport {
        guard let url = Bundle.module.url(forResource: "scrcpy-server", withExtension: nil) else {
            throw ADBError.protocolError("missing bundled scrcpy server")
        }
        let identifier = String(format: "%08x", UInt32.random(in: 1...0x7fffffff))
        let path = "/data/local/tmp/pokeparty-scrcpy-\(identifier).jar"
        try await push(Data(contentsOf: url), to: path, serial: serial)
        var shell: ADBConnection?
        var video: ADBConnection?
        var control: ADBConnection?
        do {
            let command = "CLASSPATH=\(path) app_process / com.genymobile.scrcpy.Server \(ScrcpyWire.version) "
                + "scid=\(identifier) tunnel_forward=true audio=false control=true "
                + "video_codec=h264 video_bit_rate=8000000 max_size=\(maxSize) max_fps=\(framesPerSecond) "
                + "send_device_meta=false send_dummy_byte=false clipboard_autosync=false power_on=false cleanup=false log_level=error"
            let server = try await ADBConnection.open(serial: serial)
            shell = server
            try await server.request("shell:\(command)")
            let socket = "localabstract:scrcpy_\(identifier)"
            let deadline = ContinuousClock.now + .seconds(8)
            while true {
                try Task.checkCancellation()
                let candidate = try await ADBConnection.open(serial: serial)
                do {
                    try await candidate.request(socket)
                    video = candidate
                    break
                } catch {
                    candidate.close()
                    guard ContinuousClock.now < deadline else { throw error }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            let input = try await ADBConnection.open(serial: serial)
            control = input
            try await input.request(socket)
            guard let video else { throw ADBError.protocolError("missing scrcpy video socket") }
            // H.264 is the only decoder implemented by this version of the client.
            guard try await video.read(4, timeout: .seconds(8)) == Data("h264".utf8) else {
                throw ADBError.protocolError("scrcpy codec")
            }
            guard case .session(let width, let height) = try ScrcpyWire.header(try await video.read(12, timeout: .seconds(8))) else {
                throw ADBError.protocolError("scrcpy initial session header")
            }
            try Task.checkCancellation()
            return ScrcpyTransport(size: CGSize(width: width, height: height), serial: serial, path: path, shell: server, video: video, control: input)
        } catch {
            shell?.close(); video?.close(); control?.close()
            await Self.removeServer(path: path, serial: serial)
            throw error
        }
    }

    func close() async {
        video.close()
        control.close()
        shell.close()
        await Self.removeServer(path: path, serial: serial)
    }

    private static func removeServer(path: String, serial: String) async {
        // Cleanup must still run when the stream reader's task was cancelled.
        await Task.detached(priority: .utility) {
            _ = try? await ADB.exec("rm -f \(path)", on: serial)
        }.value
    }

    private static func push(_ data: Data, to path: String, serial: String) async throws {
        let connection = try await ADBConnection.open(serial: serial)
        defer { connection.close() }
        try await connection.request("sync:")
        let destination = Data("\(path),33188".utf8) // regular file, 0644
        var send = Data("SEND".utf8)
        send.appendSyncWord(UInt32(destination.count))
        send.append(destination)
        try await connection.send(send)
        for offset in stride(from: 0, to: data.count, by: 65536) {
            try Task.checkCancellation()
            let chunk = data.subdata(in: offset..<min(offset + 65536, data.count))
            var packet = Data("DATA".utf8)
            packet.appendSyncWord(UInt32(chunk.count))
            packet.append(chunk)
            try await connection.send(packet)
        }
        var done = Data("DONE".utf8)
        done.appendSyncWord(UInt32(Date().timeIntervalSince1970))
        try await connection.send(done)
        let response = try await connection.read(8)
        guard response.prefix(4) == Data("OKAY".utf8) else {
            throw ADBError.protocolError("scrcpy server upload")
        }
    }
}
#endif
