import Foundation

// Use an ephemeral preferences suite. No account, keychain entries or server.
extension DeviceTests {
    static func extras() throws {
        let suite = "AvaGram.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner: Int64 = 200
        let other: Int64 = 201
        let disabled: Int64 = 301
        let active: Int64 = 302
        let key = "jerkgram.Messages.SaveDeleted"
        let settings = JerkgramRetentionConfiguration(accountPeerId: owner,
            chatOverrides: [.init(chatPeerId: disabled, captureEnabled: false)])
        try JerkgramRetentionRuntime.save(settings, userDefaults: defaults)
        func captures(_ account: Int64, _ chat: Int64, secret: Bool = false) -> Bool {
            JerkgramRetentionRuntime.shouldCapture(accountPeerId: account, chatPeerId: chat,
                isSecretChat: secret, legacyToggleKey: key, userDefaults: defaults)
        }
        precondition(!captures(owner, active))
        defaults.set(owner, forKey: "jerkgram.Settings.ActiveProjectionAccount.V176")
        defaults.set(true, forKey: "jerkgram.account.\(owner).setting." + key)
        defaults.set(true, forKey: key)
        precondition(captures(owner, active))
        precondition(!captures(owner, disabled) && !captures(owner, active, secret: true))
        precondition(!captures(other, active) && defaults.object(forKey: "jerkgram.account.\(other).setting." + key) == nil)
        var invalid = settings
        invalid.chatOverrides += settings.chatOverrides
        try rejects("Duplicate conversation scope") { try JerkgramRetentionRuntime.save(invalid, userDefaults: defaults) }
        precondition(JerkgramRetentionRuntime.configuration(accountPeerId: owner, userDefaults: defaults) == settings)
        print("PASS • independent accounts, inactive chat, secret exclusion and duplicate scope")

        typealias Version = JerkgramNativeHistoryPortableVersion
        let older = Version(text: "Кофе ☕️", observedAtMs: 2000, legacyDate: nil, entities: nil)
        let newer = Version(text: "Чай 🫖", observedAtMs: 3000, legacyDate: nil, entities: nil)
        func row(_ account: Int64, versions: [Version]) -> JerkgramNativeHistoryPortableRow {
            .init(accountPeerId: account, chatPeerId: active, namespace: 0, messageId: 55,
                  senderPeerId: 113, currentText: "Кофе ☕️", deleted: true, deletedObservedAtMs: 4000,
                  legacyDeletedAt: 0, original: older, versions: versions)
        }
        let archive = try JerkgramNativeHistoryPortableMerge(accountPeerId: owner, canonical: [])
        let saved = row(owner, versions: [older, newer])
        try archive.include(saved)
        let events = archive.events
        precondition(events.filter { $0.kind == .deletedMessage }.count == 1)
        precondition(events.filter { $0.kind == .editedMessage }.count == 2)
        try archive.include(saved)
        precondition(archive.events == events)
        let reopened = try JerkgramNativeHistoryPortableMerge(accountPeerId: owner, canonical: events)
        try reopened.include(saved)
        precondition(reopened.events == events)
        try rejects("Cross-account archive import") { try archive.include(row(other, versions: [])) }
        try rejects("Too many edit versions") { try archive.include(row(owner, versions: Array(repeating: older, count: 65))) }
        try rejects("Archive size budget") {
            _ = try JerkgramNativeHistoryPortableMerge(accountPeerId: owner, canonical: events, maximumBytes: 40)
        }
        let digest = String(repeating: "a", count: 64)
        let media = try JerkgramNativeRetainedMediaReference(relativePath: "302_0_55/photo.jpg", byteCount: 400, sha256: digest)
        try archive.includeMedia(media)
        try archive.includeMedia(media)
        precondition(archive.events.count == events.count + 1)
        for path in ["../photo.jpg", "/tmp/photo.jpg", "302_0_55/../file", "302_0_55/.temp", "302_0_0/test"] {
            try rejects("Unexpected archive path") {
                _ = try JerkgramNativeRetainedMediaReference(relativePath: path, byteCount: 4, sha256: digest)
            }
        }
        let cleared = try JerkgramSelectiveCleanup.retainedEvents(archive.events, accountPeerId: owner, categories: [.media])
        precondition(cleared == events)
        try rejects("Wrong owner cleanup") {
            _ = try JerkgramSelectiveCleanup.retainedEvents(events, accountPeerId: other, categories: [.messages])
        }
        let expired = try JerkgramRetentionEngine.automaticHistoryRetention(events: events,
            configuration: settings, nowMs: 32 * 86_400_000)
        precondition(expired.isEmpty)
        print("PASS • edit/deletion merge, restart, duplicate media, safe paths, expiry and cleanup")
    }
}
