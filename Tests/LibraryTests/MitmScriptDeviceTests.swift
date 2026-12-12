import Darwin
import Foundation
@preconcurrency import Libmihomo
@preconcurrency import Network
import XCTest
@testable import Library

/// Opt in for a dedicated test process. The Go core and its configured paths
/// are process-wide, so run only this test when enabling the environment flag.
final class MitmScriptDeviceTests: XCTestCase {
    func testBinaryAndScheduledScriptsOnLoopback() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PROXYCAT_DEVICE_MITM_TEST"] == "1",
                          "Set PROXYCAT_DEVICE_MITM_TEST=1 in the integration test process")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pc-" + UUID().uuidString.prefix(6))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let origin = try startOrigin()
        defer { origin.cancel() }
        let originPort = try XCTUnwrap(origin.port?.rawValue)
        let proxyPort = try unusedLoopbackPort()
        let profile = """
        port: \(proxyPort)
        allow-lan: false
        mode: rule
        rules:
          - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
          - MATCH,REJECT
        tun: {enable: false}
        mitm:
          enable: true
          ports: [\(originPort)]
          rules:
            - url: '/echo$'
              action: request-js-binary
              script: |
                function rewrite(m, done) {
                  if (m.body !== "A\\uFFFD\\0" || m.bodyBytes[1] !== 255) throw Error()
                  m.bodyBytes = m.bodyBytes.subarray(1)
                  done(m)
                }
            - url: '/echo$'
              action: response-js-binary
              script: |
                function rewrite(m) {
                  if (m.body !== "\\uFFFD\\0" || m.bodyBytes[0] !== 255) throw Error()
                  m.body = "猫"
                  return m
                }
          jobs:
            - name: echo
              cron: '* * * * *'
              network-hosts: ['127.0.0.1']
              script: |
                function run(event, done) {
                  proxycat.http({url: "http://127.0.0.1:\(originPort)/job", method: "POST", body: event.trigger + event.input}, (err, res) => {
                    if (err || res.status !== 200) throw Error()
                    if (event.trigger === "cron" && !notify("fixture", res.body)) throw Error()
                    done(res.body)
                  })
                }
        """
        func write(_ name: String, _ value: String) throws -> URL {
            let path = directory.appendingPathComponent(name)
            try Data(value.utf8).write(to: path)
            return path
        }
        _ = try write("fixture.yaml", profile)
        let settings = try write("settings.json", #"{"activeProfileID":"fixture","disableExternalController":true}"#)
        let index = try write("index.json", #"[{"id":"fixture","fileName":"fixture.yaml"}]"#)
        let socket = directory.appendingPathComponent("s").path
        XCTAssertLessThan(socket.utf8.count, 104, "Darwin socket path limit")
        LibmihomoBridge.setHomeDir(directory.path)
        LibmihomoBridge.setProfilesDir(directory.path)
        LibmihomoBridge.setProfileIndexPath(index.path)
        LibmihomoBridge.setRuntimeSettingsPath(settings.path)
        LibmihomoBridge.setCommandSocketPath(socket)
        LibmihomoBridge.setControllerSocketPath("")
        _ = try LibmihomoBridge.ensureMitmCertificate()
        let cron = expectation(description: "cron callback crossed the native notification bridge")
        LibmihomoSetScriptNotifier(FixtureNotifier(cron))
        defer { LibmihomoSetScriptNotifier(nil) }
        try LibmihomoBridge.start()
        defer { LibmihomoBridge.stop() }
        let result = try sendBinaryRequest(to: proxyPort, originPort: originPort)
        XCTAssertEqual(result, Data("猫".utf8))

        let client = try XCTUnwrap(LibmihomoNewCommandClient(nil, nil))
        try client.connect(socket)
        defer { client.close() }
        let jobs = try JSONDecoder().decode([[String: String]].self, from: client.listScriptJobs())
        XCTAssertEqual(jobs.count, 1)
        XCTAssertEqual(jobs.first?["name"], "echo")
        XCTAssertEqual(jobs.first?["cron"], "* * * * *")
        let id = try XCTUnwrap(jobs.first?["id"])
        XCTAssertFalse(id.isEmpty)
        XCTAssertEqual(try client.runScriptJob("echo", id_: id, input: "猫").output, "ack:manual猫")
        wait(for: [cron], timeout: 75)
    }

    private func startOrigin() throws -> NWListener {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "proxycat.test.loopback")
        let ready = expectation(description: "loopback HTTP origin ready")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            Task {
                defer { connection.cancel() }
                do {
                    let request = try await WebConfigHTTP.readRequest(from: connection)
                    let response: WebConfigHTTPResponse
                    if request.method == "POST" && request.path == "/echo" {
                        XCTAssertEqual(request.body, Data([255, 0]))
                        response = .init(status: 200, headers: ["Content-Type": "application/octet-stream"], body: request.body)
                    } else if request.method == "POST" && request.path == "/job" {
                        response = .init(status: 200, headers: ["Content-Type": "text/plain"], body: Data("ack:".utf8) + request.body)
                    } else {
                        response = .empty(status: 404)
                    }
                    try await WebConfigHTTP.send(response, to: connection)
                } catch { XCTFail("Loopback fixture failed: \(error)") }
            }
        }
        listener.start(queue: queue)
        wait(for: [ready], timeout: 5)
        return listener
    }

    private func unusedLoopbackPort() throws -> UInt16 {
        let fd = try openSocket()
        defer { close(fd) }
        var address = loopback(0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { p in
            try p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard Darwin.bind(fd, $0, length) == 0, getsockname(fd, $0, &length) == 0 else { throw socketError() }
            }
        }
        return UInt16(bigEndian: address.sin_port)
    }

    private func sendBinaryRequest(to proxyPort: UInt16, originPort: UInt16) throws -> Data {
        let fd = try openSocket()
        defer { close(fd) }
        var deadline = timeval(tv_sec: 8, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &deadline, socklen_t(MemoryLayout.size(ofValue: deadline)))
        var address = loopback(proxyPort)
        try withUnsafePointer(to: &address) { p in
            try p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 else { throw socketError() }
            }
        }
        let host = "127.0.0.1:\(originPort)"
        let headers = "POST http://\(host)/echo HTTP/1.1\r\nHost: \(host)\r\nContent-Type: application/octet-stream\r\nContent-Length: 3\r\nConnection: close\r\n\r\n"
        let request = Data(headers.utf8) + Data([65, 255, 0])
        try request.withUnsafeBytes { data in
            var offset = 0
            while offset < data.count {
                let count = send(fd, data.baseAddress!.advanced(by: offset), data.count - offset, 0)
                guard count > 0 else { throw socketError() }
                offset += count
            }
        }
        var wire = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while wire.count < 65536 {
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n >= 0 else { throw socketError() }
            if n == 0 { break }
            wire.append(contentsOf: buffer.prefix(n))
        }
        let end = try XCTUnwrap(wire.range(of: Data("\r\n\r\n".utf8)))
        let head = String(decoding: wire[..<end.lowerBound], as: UTF8.self).lowercased()
        XCTAssertTrue(head.hasPrefix("http/1.1 200"), head)
        XCTAssertTrue(head.components(separatedBy: "\r\n").contains("content-length: 3"), head)
        return Data(wire[end.upperBound...])
    }

    private func socketError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private func openSocket() throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw socketError() }
        return fd
    }

    private func loopback(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }
}

private final class FixtureNotifier: NSObject, LibmihomoScriptNotifierProtocol {
    private let cron: XCTestExpectation
    init(_ cron: XCTestExpectation) { self.cron = cron }
    func enqueue(_ title: String?, body: String?) -> Bool {
        guard title == "fixture" && body == "ack:cron" else { return false }
        cron.fulfill()
        return true
    }
}
