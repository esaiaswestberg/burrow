import Testing
@testable import BurrowCore

@Suite struct HostPortTests {
    @Test(arguments: [
        ("db.internal:5432", "db.internal", 5432),
        ("localhost:3000", "localhost", 3000),
        ("10.0.0.1:22", "10.0.0.1", 22),
        ("[::1]:8080", "::1", 8080),
        ("[fd00::5]:5432", "fd00::5", 5432),
        ("  host:1  ", "host", 1),
    ])
    func parses(input: String, host: String, port: Int) throws {
        let value = try HostPort(parsing: input)
        #expect(value.host == host)
        #expect(value.port == port)
    }

    @Test(arguments: ["db", "db:", ":5432", "db:abc", "::1:8080", "[::1]8080", "[::1]:", "a:b:c"])
    func rejectsMalformed(input: String) {
        #expect(throws: HostPort.ParseError.malformed(input)) {
            try HostPort(parsing: input)
        }
    }

    @Test func bracketsIPv6WhenFormatting() {
        #expect(HostPort(host: "::1", port: 80).description == "[::1]:80")
        #expect(HostPort(host: "db", port: 80).description == "db:80")
    }
}
