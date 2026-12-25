import BigInt
import Foundation
import web3

/// Helpers for `0x`-prefixed hex (the wire format for every JSON-RPC
/// numeric field). Consolidates the `hasPrefix("0x") + dropFirst(2) +
/// radix: 16` dance and the address-shape check that would otherwise
/// scatter across every dapp-param decoder and form input.
enum Hex {
    static func bigUInt(_ s: String) -> BigUInt? {
        BigUInt(stripped(s), radix: 16)
    }

    /// Without a sign, which `Int` would take.
    static func int(_ s: String) -> Int? {
        let digits = stripped(s)
        return digits.allSatisfy(\.isHexDigit) ? Int(digits, radix: 16) : nil
    }

    /// `0x` + 40 hex chars — the canonical Ethereum address shape. No
    /// EIP-55 checksum check; just byte/length validity.
    static func isAddressShape(_ s: String) -> Bool {
        s.count == 42
            && (s.hasPrefix("0x") || s.hasPrefix("0X"))
            && s.dropFirst(2).allSatisfy(\.isHexDigit)
    }

    /// Strip a `0x` or `0X` prefix; returns the input unchanged if absent.
    /// Centralises the prefix-strip dance so consumers (RPC params, address
    /// comparisons, hex-decoding entry points) all behave the same.
    static func stripped(_ s: String) -> String {
        s.hasPrefix("0x") || s.hasPrefix("0X") ? String(s.dropFirst(2)) : s
    }

    /// Canonical user-facing form: `0x` + the unprefixed hex. Idempotent
    /// on already-prefixed input. Empty input passes through (callers
    /// often guard on emptiness for "not yet known" semantics).
    static func prefixed(_ s: String) -> String {
        s.isEmpty ? s : "0x" + stripped(s)
    }

    /// EIP-55 checksummed `0x` form of a 40-hex address — the SWIP
    /// wire format for every dapp-visible `owner` field. Accepts any
    /// input case, with or without prefix; input must already be
    /// shape-valid (`isAddressShape` after prefixing).
    static func checksummed(_ address: String) -> String {
        EthereumAddress(prefixed(stripped(address).lowercased()))
            .toChecksumAddress()
    }
}

extension String {
    /// `0x809FA673…F68e` — keeps the `0x` prefix plus enough chars on each
    /// side for human cross-check. Returns the input unchanged if it's
    /// shorter than `prefix + suffix`.
    func shortenedHex(prefix: Int = 6, suffix: Int = 4) -> String {
        guard count > prefix + suffix else { return self }
        return "\(self.prefix(prefix))…\(self.suffix(suffix))"
    }
}
