//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

extension S3ErrorMapper {
    /// A URL loading failure, or a POSIX or Cocoa error a task ends with, by its domain and code; `nil` for any other
    /// error. The error goes underneath without the request: see `withoutRequest(_:)`.
    static func urlLoading(_ error: Error) -> S3Error? {
        let nsError = error as NSError
        let underlying = withoutRequest(error)
        if nsError.domain == NSURLErrorDomain, let mapped = urlLoadingCode(nsError.code, underlying) {
            return mapped
        }
        if isOutOfStorage(nsError) {
            return .localFile(
                "The device has no free storage left.",
                "Free some storage on the device, then start the transfer again.",
                underlying
            )
        }
        if isHostLookupFailure(nsError) {
            return .unknown(
                "S3's host could not be found.",
                "Check the network connection, and the region, the bucket name and any endpoint set in configureClient.",
                underlying
            )
        }
        if isNetworkFailure(nsError) {
            return .unknown(
                "A network problem stopped the request. It may not have reached S3.",
                Text.checkNetwork,
                underlying
            )
        }
        if nsError.domain == NSURLErrorDomain {
            return .unknown(
                "The request to S3 failed: \(nsError.localizedDescription)",
                "Retry the operation; the underlying error says what failed.",
                underlying
            )
        }
        return nil
    }

    /// `error` with its domain, code and description, but none of the request: URLSession's failing URL names the
    /// bucket, the key and any identity ID, which a printed `S3Error` would show. Only keys that can't hold the request
    /// are kept, in its underlying error too; an error without others is passed on as it is.
    static func withoutRequest(_ error: Error) -> Error {
        redacted(error) ?? error
    }

    /// `error` without the keys it shouldn't keep, or `nil` if it has none.
    private static func redacted(_ error: Error) -> NSError? {
        let nsError = error as NSError
        var userInfo = nsError.userInfo.filter { keptErrorKeys.contains($0.key) }
        var isChanged = userInfo.count < nsError.userInfo.count
        if let underlying = userInfo[NSUnderlyingErrorKey] as? Error, let cleaned = redacted(underlying) {
            userInfo[NSUnderlyingErrorKey] = cleaned
            isChanged = true
        }
        return isChanged ? NSError(domain: nsError.domain, code: nsError.code, userInfo: userInfo) : nil
    }

    /// The keys of URLSession's errors that hold nothing of the request.
    private static let keptErrorKeys: Set<String> = [
        NSLocalizedDescriptionKey,
        NSUnderlyingErrorKey,
        NSURLErrorBackgroundTaskCancelledReasonKey,
        NSURLErrorNetworkUnavailableReasonKey,
        "_kCFStreamErrorCodeKey",
        "_kCFStreamErrorDomainKey"
    ]

    private static func urlLoadingCode(_ code: Int, _ error: Error) -> S3Error? {
        switch code {
        case NSURLErrorBackgroundSessionRequiresSharedContainer:
            .configuration(
                "Background transfers from an app extension need a shared container, which the client does not set up "
                    + "(NSURLErrorDomain -995).",
                "Start the transfer from the app: AmplifyS3Client does not support transfers from app extensions.",
                error
            )
        case NSURLErrorBackgroundSessionInUseByAnotherProcess:
            .configuration(
                "Another process is connected to this bucket's background session (NSURLErrorDomain -996).",
                "Transfer this bucket and region from one process at a time.",
                error
            )
        case NSURLErrorBackgroundSessionWasDisconnected:
            .unknown(
                "The system's background transfer service disconnected (NSURLErrorDomain -997).",
                "Retry the transfer.",
                error
            )
        case NSURLErrorCancelled where (error as NSError).userInfo[NSURLErrorBackgroundTaskCancelledReasonKey] != nil:
            .unknown("The system cancelled the background request before S3 answered.", "Retry the transfer.", error)
        case NSURLErrorCancelled:
            // The caller's cancel is CancellationError; an SDK engine cancels a request whose server it doesn't trust.
            .unknown(
                "The request was cancelled before S3 answered, as it is when the server's certificate fails the trust "
                    + "check of a TLS certificate set in configureClient.",
                "Check any TLS certificate set in configureClient against the endpoint's, then retry the operation.",
                error
            )
        case NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid:
            .unknown(
                "The server's TLS certificate could not be trusted (NSURLErrorDomain \(code)).",
                "Check that the device's date and time are correct, and that no proxy or filter intercepts HTTPS, then "
                    + "retry the operation.",
                error
            )
        case NSURLErrorBadServerResponse, NSURLErrorCannotParseResponse, NSURLErrorCannotDecodeRawData,
             NSURLErrorCannotDecodeContentData:
            .unknown(Text.unreadableResponse, Text.retryLater, error)
        case NSURLErrorFileDoesNotExist, NSURLErrorFileIsDirectory, NSURLErrorNoPermissionsToReadFile:
            .localFile(
                "The file to send could not be read.",
                "Check that the file exists, is not a folder, and that the app can read it.",
                error
            )
        case NSURLErrorCannotCreateFile, NSURLErrorCannotOpenFile, NSURLErrorCannotCloseFile, NSURLErrorCannotWriteToFile,
             NSURLErrorCannotRemoveFile, NSURLErrorCannotMoveFile:
            .localFile(
                "The downloaded data could not be written to the device's storage.",
                "Check that the device has free storage, then start the download again.",
                error
            )
        default:
            nil
        }
    }

    /// Whether `error` is a write that found no storage left: POSIX's `ENOSPC` or `EDQUOT`, or Cocoa's out of space.
    static func isOutOfStorage(_ error: NSError) -> Bool {
        switch error.domain {
        case NSPOSIXErrorDomain:
            error.code == Int(ENOSPC) || error.code == Int(EDQUOT)
        case NSCocoaErrorDomain:
            error.code == NSFileWriteOutOfSpaceError
        default:
            false
        }
    }

    /// The URL loading errors that mean the host's name could not be resolved.
    static let hostLookupURLErrorCodes: Set<Int> = [NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed]

    /// The URL loading errors that mean the request may not have reached S3, or its answer was lost.
    static let networkURLErrorCodes: Set<Int> = [
        NSURLErrorTimedOut,
        NSURLErrorCannotConnectToHost,
        NSURLErrorNetworkConnectionLost,
        NSURLErrorNotConnectedToInternet,
        NSURLErrorInternationalRoamingOff,
        NSURLErrorCallIsActive,
        NSURLErrorDataNotAllowed,
        NSURLErrorSecureConnectionFailed
    ]

    /// CFNetwork's host-lookup errors, by value: `kCFHostErrorHostNotFound` and `kCFHostErrorUnknown`.
    static let cfNetworkHostLookupCodes: Set<Int> = [1, 2]

    /// The POSIX errors that mean the network or host is unreachable, or the connection failed or broke.
    static let networkPOSIXCodes: Set<Int32> = [
        ECONNREFUSED, ECONNRESET, ECONNABORTED, ENOTCONN, ETIMEDOUT, ENETDOWN, ENETUNREACH, ENETRESET,
        EHOSTDOWN, EHOSTUNREACH, EPIPE, EPROTO
    ]

    private static func isHostLookupFailure(_ error: NSError) -> Bool {
        switch error.domain {
        case NSURLErrorDomain:
            hostLookupURLErrorCodes.contains(error.code)
        case "kCFErrorDomainCFNetwork":
            hostLookupURLErrorCodes.contains(error.code) || cfNetworkHostLookupCodes.contains(error.code)
        default:
            false
        }
    }

    private static func isNetworkFailure(_ error: NSError) -> Bool {
        switch error.domain {
        case NSURLErrorDomain, "kCFErrorDomainCFNetwork":
            networkURLErrorCodes.contains(error.code)
        case NSPOSIXErrorDomain:
            networkPOSIXCodes.contains(Int32(truncatingIfNeeded: error.code))
        default:
            false
        }
    }
}
