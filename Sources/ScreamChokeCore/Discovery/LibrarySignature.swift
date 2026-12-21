import Foundation
import Security

/// scream-choke holds Microphone and Accessibility access and loads libraries out of another app's
/// bundle, so it only loads ones signed by T3 Code's developer (T3 Tools, Inc.).
enum LibrarySignature {
    private static let requirement = "anchor apple generic and certificate leaf[subject.OU] = \"ARK85ZXQ4Z\""

    /// Checks `library` and, when `includingSiblings` is set, every dylib beside it
    /// (libtranscribe pulls in its libggml neighbours through @loader_path).
    static func verify(_ library: URL, includingSiblings: Bool = false) throws {
        var libraries = [library]
        if includingSiblings {
            let siblings = try FileManager.default.contentsOfDirectory(
                at: library.deletingLastPathComponent(), includingPropertiesForKeys: nil
            )
            libraries += siblings.filter { $0.pathExtension == "dylib" && $0.lastPathComponent != library.lastPathComponent }
        }

        var signer: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &signer) == errSecSuccess, let signer else {
            throw failure(library)
        }
        for url in libraries {
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                  SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), signer) == errSecSuccess
            else { throw failure(url) }
        }
    }

    private static func failure(_ url: URL) -> NSError {
        NSError(domain: "scream-choke.LibrarySignature", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "\(url.lastPathComponent) isn’t signed by T3 Code’s developer, so it wasn’t loaded. Reflections on Trusting Trust and all that. Install an official T3 Code build, then reopen scream-choke."
        ])
    }
}
