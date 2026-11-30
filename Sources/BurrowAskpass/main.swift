// burrow-askpass: ssh runs this (as SSH_ASKPASS) whenever it needs an answer:
// a password, a key passphrase, a 2FA code, or whether to trust a host key.
// It forwards the prompt to the Burrow app over a Unix socket and prints the
// answer for ssh. Exit status 1 tells ssh the user cancelled.

import AskpassShared
import Darwin
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("burrow-askpass: \(message)\n".utf8))
    exit(1)
}

let environment = ProcessInfo.processInfo.environment
guard let socketPath = environment[AskpassMessage.socketEnvironmentKey],
      let token = environment[AskpassMessage.tokenEnvironmentKey]
else { fail("not started by Burrow (\(AskpassMessage.socketEnvironmentKey) is not set)") }

let prompt = CommandLine.arguments.dropFirst().first ?? ""
let request = AskpassMessage.Request(token: token, prompt: prompt, promptType: environment["SSH_ASKPASS_PROMPT"])

// Connect.
let fd = socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0 else { fail("socket() failed") }
var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(socketPath.utf8)
guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { fail("socket path too long") }
withUnsafeMutableBytes(of: &address.sun_path) { buffer in
    buffer.copyBytes(from: pathBytes)
    buffer[pathBytes.count] = 0
}
let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard connected == 0 else { fail("can't reach Burrow at \(socketPath): \(String(cString: strerror(errno)))") }

// Send the request as one line.
var payload = (try? JSONEncoder().encode(request)) ?? Data()
payload.append(UInt8(ascii: "\n"))
let sent = payload.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
guard sent == payload.count else { fail("couldn't send the prompt to Burrow") }

// Wait for the answer; the user may take a while to type it.
var received = Data()
var buffer = [UInt8](repeating: 0, count: 4096)
while true {
    let count = read(fd, &buffer, buffer.count)
    if count <= 0 { break }
    received.append(contentsOf: buffer[..<count])
    if received.contains(UInt8(ascii: "\n")) { break }
}
close(fd)

guard let line = received.split(separator: UInt8(ascii: "\n")).first,
      let response = try? JSONDecoder().decode(AskpassMessage.Response.self, from: Data(line))
else { fail("no answer from Burrow") }
guard let answer = response.answer else { exit(1) }
FileHandle.standardOutput.write(Data((answer + "\n").utf8))
exit(0)
