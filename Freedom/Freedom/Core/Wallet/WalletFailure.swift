import CoreKit
import Foundation

/// Why something with the wallet didn't work, for the user.
nonisolated enum WalletFailure {
    private struct Details: Decodable { let reason: String? }

    /// Nil where the user stopped it themselves.
    static func text(_ error: any Error) -> String? {
        switch error {
        case is CancellationError: nil
        case let error as CoreError: text(error)
        case let end as CoreEnd: text(end)
        case is CoreTimeout: "That took too long. Try again."
        default: error.localizedDescription
        }
    }

    private static func text(_ error: CoreError) -> String? {
        switch error.code {
        case "key_store_cancelled", "cancelled": nil
        case _ where error.isMissingKey: "The wallet's key isn't on this phone."
        case "key_store_unavailable": keychain(error.details(Details.self)?.reason)
        case "invalid_mnemonic": "That isn't a recovery phrase. Check the spelling and the order of the words."
        case "other_wallet", "no_record": "That is another wallet's, not the one on this phone."
        case "vault_exists": "There is a wallet on this phone already."
        case "no_vault", "vault_changed": "The wallet on this phone has changed. Look again."
        case "key_present": "The wallet's key is on this phone after all. Unlock it."
        case "vault_locked": "The wallet was locked in the meantime. Try again."
        case "copy_failed": "The backup couldn't be saved, so nothing was changed. Try again, or go on without a backup."
        case "copy_missing": "That backup isn't there any more."
        case "copy_unreadable": "That backup can't be read."
        case "copy_changed": "That backup has changed. Look again."
        case "storage": "This phone couldn't save it. Check that there is free space, and try again."
        case CoreError.stateUnknown: "It isn't certain whether that worked. Look before you try again."
        case "deadline": "That took too long. Try again."
        case "busy": "The wallet is busy. Try again."
        case "old_app_pending": "Open your wallet once first."
        default: error.message
        }
    }

    private static func keychain(_ reason: String?) -> String {
        switch reason {
        case "locked": "The phone is locked. Unlock it, and try again."
        case "denied": "The phone didn't recognise you. Try again."
        default: "The phone's Keychain doesn't answer. Try again."
        }
    }

    private static func text(_ end: CoreEnd) -> String {
        switch end {
        case .storage: "The app's files can't be used. Check that this phone has free space."
        case .hung: "The wallet has stopped answering. Close the app, and open it again."
        default: "The wallet couldn't be opened. Try again."
        }
    }
}
