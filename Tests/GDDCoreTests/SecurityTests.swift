import Foundation
import Testing
@testable import GDDCore

@Suite("Security Redlines and Scrubbing")
struct SecurityTests {
    @Test("Sensitive path blocks .env variants while exempting examples")
    func envSensitivePatterns() {
        #expect(Security.isSensitivePath(".env") == true)
        #expect(Security.isSensitivePath("/repo/.env") == true)
        #expect(Security.isSensitivePath("/repo/.env.local") == true)
        #expect(Security.isSensitivePath("/repo/.env.production") == true)
        #expect(Security.isSensitivePath("/repo/prod.env") == true)
        #expect(Security.isSensitivePath("/repo/.envrc") == true)

        #expect(Security.isSensitivePath(".env.example") == false)
        #expect(Security.isSensitivePath("/repo/.env.sample") == false)
        #expect(Security.isSensitivePath("/repo/.env.template") == false)
    }

    @Test("Sensitive path blocks credentials, SSH keys, and cloud configs")
    func credentialPaths() {
        #expect(Security.isSensitivePath("/Users/alice/.ssh/id_rsa") == true)
        #expect(Security.isSensitivePath("/Users/alice/.aws/credentials") == true)
        #expect(Security.isSensitivePath("/Users/alice/.kube/config") == true)
        #expect(Security.isSensitivePath("/Users/alice/.gcloud/adc.json") == true)
        #expect(Security.isSensitivePath("/repo/cert.pem") == true)
        #expect(Security.isSensitivePath("/repo/server.key") == true)
        #expect(Security.isSensitivePath("/repo/my_api_key.txt") == true)
    }

    @Test("Forbidden mount trees and exact roots block system paths and allow /tmp")
    func mountFolderRedlines() throws {
        for forbidden in ["/", "/Users", "/Volumes", "/Applications", "/etc", "/private/var", "/var", "/usr", "/System", "/Library"] {
            #expect(throws: SecurityError.self) {
                _ = try Security.validateMountFolderPath(forbidden)
            }
        }
        #expect(throws: SecurityError.self) {
            _ = try Security.validateMountFolderPath("~")
        }
        #expect(throws: SecurityError.self) {
            _ = try Security.validateMountFolderPath("~/.ssh")
        }
        #expect(throws: SecurityError.self) {
            _ = try Security.validateMountFolderPath("~/.local/share")
        }

        // /tmp resolves to /private/tmp which is NOT in /private/var
        let tmpDir = "/tmp/gdd-mount-check-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }
        let validated = try Security.validateMountFolderPath(tmpDir)
        #expect(validated.hasPrefix("/private/tmp/"))
    }

    @Test("Forbidden output patterns block shell RCs and LaunchAgents/Daemons")
    func outputPathRedlines() throws {
        for badOut in [
            "~/.zshrc",
            "~/.bashrc",
            "~/.zprofile",
            "~/Library/LaunchAgents/com.evil.plist",
            "/Library/LaunchDaemons/com.evil.plist",
            "/tmp/out.txt\0evil",
        ] {
            #expect(throws: SecurityError.self) {
                _ = try Security.validateOutputPath(badOut)
            }
        }

        let goodOut = "/tmp/gdd-out-\(UUID().uuidString)/result.md"
        let resolved = try Security.validateOutputPath(goodOut)
        #expect(resolved.hasSuffix("/result.md"))

        let written = try Security.writeExplicitOutput(to: goodOut, content: "hello")
        defer { try? FileManager.default.removeItem(atPath: (written as NSString).deletingLastPathComponent) }
        #expect(try String(contentsOfFile: written, encoding: .utf8) == "hello")
    }

    @Test("lstat symlink rejection and realpath repo containment")
    func symlinkAndContainment() throws {
        let base = "/tmp/gdd-sec-\(UUID().uuidString)"
        let repo = "\(base)/repo"
        let outside = "\(base)/outside.txt"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try "secret-outside".write(toFile: outside, atomically: true, encoding: .utf8)
        try "safe-inside".write(toFile: "\(repo)/safe.txt", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: "\(repo)/escape_link.txt", withDestinationPath: outside)
        defer { try? FileManager.default.removeItem(atPath: base) }

        let repoReal = try Security.validateMountFolderPath(repo)

        let safeRes = Security.classifyRepoRelativePath(repoRootResolved: repoReal, rawRelative: "safe.txt")
        #expect(safeRes.kind == .ok)

        let linkRes = Security.classifyRepoRelativePath(repoRootResolved: repoReal, rawRelative: "escape_link.txt")
        #expect(linkRes.kind == .unsafe)

        let traversalRes = Security.classifyRepoRelativePath(repoRootResolved: repoReal, rawRelative: "../outside.txt")
        #expect(traversalRes.kind == .unsafe)

        // validateInputFile also rejects leaf symlink
        #expect(throws: SecurityError.symlinkRejected("\(repo)/escape_link.txt")) {
            _ = try Security.validateInputFile("\(repo)/escape_link.txt")
        }
    }

    @Test("NUL bytes are rejected across Security validators")
    func nulByteRejection() {
        #expect(Security.containsNul("abc\0def") == true)
        #expect(throws: SecurityError.self) {
            try Security.validateJobId("job\0bad")
        }
        #expect(throws: SecurityError.self) {
            _ = try Security.validateInputFile("/tmp/test\0.txt")
        }
    }

    @Test("scrubSecrets redacts all token formats and PEM private key blocks")
    func secretScrubbing() {
        let input = """
        google=AIzaSyDummyKey1234567890abcdef
        auth=Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.abc.def=
        oauth=ya29.a0AfH6SMBxDummyToken12345
        openai=sk-proj-1234567890abcdef123456
        gh1=ghp_1234567890abcdef12345678
        gh2=github_pat_11ABCDEF0123456789_xyz
        aws=AKIAIOSFODNN7EXAMPLE
        header=x-goog-api-key: supersecretvalue
        -----BEGIN RSA PRIVATE KEY-----
        MIIEowIBAAKCAQEAtestkeyline1
        testkeyline2
        -----END RSA PRIVATE KEY-----
        """
        let scrubbed = Security.scrubSecrets(input)
        #expect(!scrubbed.contains("AIzaSyDummyKey"))
        #expect(!scrubbed.contains("eyJhbGci"))
        #expect(!scrubbed.contains("ya29.a0Af"))
        #expect(!scrubbed.contains("sk-proj-"))
        #expect(!scrubbed.contains("ghp_12345"))
        #expect(!scrubbed.contains("github_pat_11"))
        #expect(!scrubbed.contains("AKIAIOSFODNN7EXAMPLE"))
        #expect(!scrubbed.contains("supersecretvalue"))
        #expect(!scrubbed.contains("MIIEowIBAAKCAQEAtestkeyline1"))
        #expect(scrubbed.contains("[REDACTED]"))
    }
}
