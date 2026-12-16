//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

@_spi(AmplifyExperimental) @testable import AmplifyS3Client
import Foundation
import XCTest

extension S3Operation {
    /// The tag of the transfer's `attempt`.
    func tag(_ attempt: Int = 1) -> TaskTag {
        TaskTag(transfer: TransferID(transferID), part: 0, attempt: attempt)
    }
}

extension TransportRequest {
    /// The URL request of a new download; `nil` for a resumed download or an upload.
    var download: URLRequest? {
        guard case .download(let request) = self else {
            return nil
        }
        return request
    }

    /// The resume data of a resumed download; `nil` for a new download or an upload.
    var resumeData: Data? {
        guard case .resumeDownload(let data) = self else {
            return nil
        }
        return data
    }
}

/// Files a test stages as a download's body would be, in a directory removed when the test ends.
struct StagedFiles {
    let directory: URL

    init(for test: XCTestCase) throws {
        self.directory = try makeTemporaryDirectory(for: test)
    }

    /// A new file holding `data`.
    func stage(_ data: Data) throws -> URL {
        let file = directory.appendingPathComponent("\(UUID().uuidString).download", isDirectory: false)
        try data.write(to: file)
        return file
    }

    /// A new directory where a staged file would be, which exists but can't be read as one.
    func stageUnreadable() throws -> URL {
        let file = directory.appendingPathComponent("\(UUID().uuidString).download", isDirectory: false)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        return file
    }

    /// The files still in the directory.
    var remaining: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }
}

/// The local files a test downloads to, in a directory removed when the test ends.
struct LocalFiles {
    let directory: URL

    init(for test: XCTestCase) throws {
        self.directory = try makeTemporaryDirectory(for: test)
    }

    /// The URL of a file `name` in the directory, which doesn't exist yet.
    func url(_ name: String) -> URL {
        directory.appendingPathComponent(name, isDirectory: false)
    }

    /// The entries in the directory.
    var remaining: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()) ?? []
    }
}

/// Whether the file at `url` is excluded from backup, read afresh.
func isExcludedFromBackup(_ url: URL) throws -> Bool {
    var fresh = URL(fileURLWithPath: url.path)
    fresh.removeAllCachedResourceValues()
    return try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup ?? false
}

/// Excludes the file or directory at `url` from backup, as the client does its staging directory; it flags no staged
/// file of its own, so a test that wants one flagged flags it with this.
func excludeFromBackup(_ url: URL) throws {
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var file = url
    try file.setResourceValues(values)
}

#if !os(macOS)
/// The protection class of the file or directory at `url`, read afresh; `nil` where the file system reports none.
func protectionClass(of url: URL) throws -> URLFileProtection? {
    var fresh = URL(fileURLWithPath: url.path)
    fresh.removeAllCachedResourceValues()
    return try fresh.resourceValues(forKeys: [.fileProtectionKey]).fileProtection
}
#endif

extension DownloadDestination.ProtectionClasses {
    /// Classes as a locked device gives them, on every platform: `directoryClass` for a directory's URL, `fileClass` for
    /// a file's, and every set refused.
    static func refusing(directoryClass: URLFileProtection?, fileClass: URLFileProtection?) -> Self {
        Self(
            classOf: { $0.hasDirectoryPath ? directoryClass : fileClass },
            set: { _, _ in throw CocoaError(.fileWriteNoPermission) }
        )
    }

    /// Classes that refuse every set while `isLocked` holds, as a device does for `complete`: `directoryClass` for a
    /// directory's URL, and for a file's the class last set on it, else the staged files' own,
    /// `completeUntilFirstUserAuthentication`.
    static func locked(_ isLocked: Locked<Bool>, directoryClass: URLFileProtection) -> Self {
        let fileClasses = Locked<[String: URLFileProtection]>([:])
        return Self(
            classOf: { url in
                url.hasDirectoryPath ? directoryClass : fileClasses.value[url.path] ?? .completeUntilFirstUserAuthentication
            },
            set: { protection, url in
                guard !isLocked.value else {
                    throw CocoaError(.fileWriteNoPermission)
                }
                fileClasses.update { $0[url.path] = protection }
            }
        )
    }

    /// Classes that report `directoryClass` for `local`'s directory and `otherClass` for any other URL, and record each
    /// set in `sets` without making it.
    static func recording(
        _ sets: Locked<[ProtectionSet]>,
        local: URL,
        directoryClass: URLFileProtection,
        otherClass: URLFileProtection
    ) -> Self {
        let directory = local.deletingLastPathComponent().path
        return Self(
            classOf: { $0.path == directory ? directoryClass : otherClass },
            set: { protection, url in
                let localExists = FileManager.default.fileExists(atPath: local.path)
                sets.update { $0.append(ProtectionSet(protection: protection, path: url.path, localExisted: localExists)) }
            }
        )
    }
}

/// A class set a move made: the class, the path of the file it was set on, and whether the local file existed then.
struct ProtectionSet: Equatable {
    let protection: URLFileProtection
    let path: String
    let localExisted: Bool
}

/// A download's response: `status`, `headers`, and the staged `file` its body is in, with the file's size, as the
/// transport finds it.
func downloaded(_ status: Int = 200, headers: [String: String] = [:], file: URL) -> Result<TaskResponse, any Error> {
    let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber
    return .success(TaskResponse(statusCode: status, headers: headers, file: file, fileSize: size?.int64Value))
}

/// A download's failure with `code`, as a lost connection's, after which URLSession kept its bytes as `resumeData`;
/// `eTag` is that of the response the task had got.
func interrupted(_ code: URLError.Code, resumeData: Data, eTag: String? = nil) -> Result<TaskResponse, any Error> {
    .failure(ResumableDownloadFailure(error: URLError(code), resumeData: resumeData, eTag: eTag))
}

/// Resume data `LiveSession` accepts, a property-list dictionary, holding `marker`.
func resumeData(_ marker: String) -> Data {
    // A dictionary of one string always serializes.
    try! PropertyListSerialization.data(fromPropertyList: ["marker": marker], format: .binary, options: 0)
}

/// `count` bytes counting up from 0 and wrapping at 256, so a slice of them shows where it was cut.
func objectBytes(_ count: Int) -> Data {
    Data((0 ..< count).map { UInt8(truncatingIfNeeded: $0) })
}
