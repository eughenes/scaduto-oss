// Copyright 2026 Eugenio Vacca
// SPDX-License-Identifier: Apache-2.0
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//
// Developed with assistance from OpenAI Codex.

import CommonCrypto
import CryptoKit
import Foundation
import Security
import UniformTypeIdentifiers

extension UTType {
    static let scadutoBackup = UTType(exportedAs: "org.example.Scaduto.encrypted-backup", conformingTo: .data)
}

enum ProtectedBackupFailure: Error, LocalizedError {
    case passwordRequired, weakPassword, invalidPassword, invalidFormat
    var errorDescription: String? {
        switch self {
        case .passwordRequired: L10n.text("This backup is protected. Enter the password used to create it.")
        case .weakPassword: L10n.text("Use a password between 12 and 256 characters.")
        case .invalidPassword: L10n.text("Incorrect password or damaged backup.")
        case .invalidFormat: L10n.text("The protected backup format is invalid or unsupported.")
        }
    }
}

/// Version 1: fixed PBKDF2-HMAC-SHA256 parameters, random salt, AES-256-GCM.
/// The header is authenticated too. No caller-controlled work factor is executed.
enum ProtectedBackup {
    static let magic = Data("SCADUTO-AES-GCM1\n".utf8)
    static let rounds: UInt32 = 600_000
    static let headerSize = magic.count + 16 + 4
    static let maxFileBytes = PortableBackup.maxFileBytes + headerSize + 28
    static func isEncrypted(_ data: Data) -> Bool { data.starts(with: magic) }

    private static func key(password: String, salt: Data) throws -> SymmetricKey {
        guard !password.isEmpty, password.count <= 256 else { throw ProtectedBackupFailure.invalidPassword }
        var derived = Data(count: 32)
        let passwordBytes = password.utf8CString
        let status = passwordBytes.withUnsafeBufferPointer { pass in
            salt.withUnsafeBytes { saltBytes in
                derived.withUnsafeMutableBytes { output in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2), pass.baseAddress,
                        password.lengthOfBytes(using: .utf8), saltBytes.bindMemory(to: UInt8.self).baseAddress,
                        salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                        output.bindMemory(to: UInt8.self).baseAddress, 32)
                }
            }
        }
        defer { derived.resetBytes(in: 0..<derived.count) }
        guard status == kCCSuccess else { throw ProtectedBackupFailure.invalidFormat }
        return SymmetricKey(data: derived)
    }

    static func protect(_ data: Data, password: String?) throws -> Data {
        guard let password else { return data }
        guard (12...256).contains(password.count) else { throw ProtectedBackupFailure.weakPassword }
        guard data.count <= PortableBackup.maxFileBytes else { throw BackupFailure.tooLarge }
        var salt = Data(count: 16)
        let result = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard result == errSecSuccess else { throw ProtectedBackupFailure.invalidFormat }
        let parameters = Data([UInt8((rounds >> 24) & 255), UInt8((rounds >> 16) & 255), UInt8((rounds >> 8) & 255), UInt8(rounds & 255)])
        let header = magic + salt + parameters
        let box = try AES.GCM.seal(
            data, using: key(password: password.precomposedStringWithCanonicalMapping, salt: salt), authenticating: header)
        guard let combined = box.combined else { throw ProtectedBackupFailure.invalidFormat }
        return header + combined
    }

    static func open(_ data: Data, password: String?) throws -> Data {
        guard isEncrypted(data) else { return data }
        guard data.count <= maxFileBytes, data.count >= headerSize + 28 else { throw ProtectedBackupFailure.invalidFormat }
        let header = Data(data.prefix(headerSize))
        let parameterBytes = data[(magic.count + 16)..<headerSize]
        let workFactor = parameterBytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard workFactor == rounds else { throw ProtectedBackupFailure.invalidFormat }
        guard let password else { throw ProtectedBackupFailure.passwordRequired }
        let salt = Data(data[magic.count..<(magic.count + 16)])
        let box: AES.GCM.SealedBox
        do { box = try AES.GCM.SealedBox(combined: data.dropFirst(headerSize)) } catch { throw ProtectedBackupFailure.invalidPassword }
        // New backups use NFC. Existing version-1 files used raw UTF-8, so retain
        // bounded compatibility with the supplied spelling and legacy NFD keyboards.
        let candidates = [password.precomposedStringWithCanonicalMapping, password, password.decomposedStringWithCanonicalMapping]
        var attempted = Set<Data>()
        for candidate in candidates where attempted.insert(Data(candidate.utf8)).inserted {
            guard let clear = try? AES.GCM.open(box, using: key(password: candidate, salt: salt), authenticating: header) else { continue }
            guard clear.count <= PortableBackup.maxFileBytes else { throw BackupFailure.tooLarge }
            return clear
        }
        throw ProtectedBackupFailure.invalidPassword
    }
}
