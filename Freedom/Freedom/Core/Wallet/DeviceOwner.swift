import LocalAuthentication

/// Whoever holds the phone and can prove that it is theirs. A protocol,
/// since no test has a face.
protocol DeviceOwner: Sendable {
    /// False only for a phone that surely has no passcode. Any other trouble
    /// may be over in a minute, and says nothing about the phone.
    var hasPasscode: Bool { get }
    /// Asks for a face, a finger or the passcode.
    func confirm(_ reason: String) async throws
}

nonisolated struct PhoneOwner: DeviceOwner {
    var hasPasscode: Bool {
        var error: NSError?
        let canAsk = LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
        return canAsk || (error as? LAError)?.code != .passcodeNotSet
    }

    func confirm(_ reason: String) async throws {
        do {
            _ = try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch let error as LAError where [.userCancel, .systemCancel, .appCancel].contains(error.code) {
            throw CancellationError()
        }
    }
}
