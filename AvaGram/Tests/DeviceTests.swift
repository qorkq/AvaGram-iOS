import CryptoKit
import Foundation

private enum TestError: Error { case expectedFailure(String) }
func rejects(_ label: String, _ evaluate: () throws -> Void) throws {
    do { try evaluate() } catch { return }
    throw TestError.expectedFailure(label)
}

@main
struct DeviceTests {
    static func main() throws {
        try liveRules()
        try extras()
        try archive()
        try archivedRoundVideo()
        try archiveDeliveryOrder()
        try timeline()
        try chatScopesAndEdits()
        try viewOnceAndLimits()
        try photoLifetime()
        try inlineEmojiHistory()
        try rapidEmojiEdits()
        try attachmentVersionsAndIsolation()
        try revisionTools()
        try selectiveMediaCleanup()
        try advancedRules()
        downloadPriority()
        precondition(AvaWire.validHost("calls.example.org"))
        for bad in ["localhost", ".example.org", "user@host.example", "other.example/path", "example.org:3478", "-test.example", "a..b", "foo.bar\n"] {
            precondition(!AvaWire.validHost(bad))
        }
        try serverMigration()
        try wire()
        ringback()
        print("PASS • encrypted archive, media, versioning, retention and signed calls")
    }

    static func liveRules() throws {
        let suite = "AvaGram.tests." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let privateKey = Curve25519.Signing.PrivateKey()
        let pin = privateKey.publicKey.rawRepresentation
        var now: Int64 = 1_798_500_000
        let originalTime = now
        let store = AvaRuleStore(key: pin, build: 80231, defaults: preferences, clock: { now })
        let group: [[String: Any]] = [["title": "Цитаты", "footer": "На этом iPhone", "items": [
            ["action": "preset", "title": "Короткие", "detail": "", "values": ["quoteCharacters": 64, "quoteCollapsed": 1]],
            ["action": "control", "key": "quoteCharacters", "title": "Длина", "detail": "", "choices": [64, 200]],
            ["action": "archive", "title": "Архив", "detail": ""]
        ]]]
        func sign(_ revision: Int, _ changes: [String: Any] = [:]) throws -> Data {
            var object: [String: Any] = ["schema": 1, "revision": revision, "minimumBuild": 80231, "maximumBuild": 89999,
                "issuedAt": originalTime - 60, "expiresAt": originalTime + 3600, "note": "Новое оформление", "groups": group,
                "settings": ["quoteCharacters": 45, "quoteDivider": 2, "quoteAuthorStyle": 1,
                             "ringbackPauseMillis": 1400, "ringbackTone": 2, "futureOption": 4]]
            object.merge(changes) { _, rhs in rhs }
            let payload = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            let signature = try privateKey.signature(for: Data("AvaGram/rules/v1\n".utf8) + payload)
            return try JSONEncoder().encode(["payload": payload, "signature": signature])
        }
        let v1 = try sign(1)
        precondition(store.enabled && store.current == .builtIn)
        precondition(store.accept(v1) == .updated && store.accept(v1) == .unchanged)
        let active = store.current
        precondition(active.revision == 1 && active.groups[0].items.count == 3 && active[.quoteCharacters] == 45)
        precondition(active[.deletedOpacity] == 82 && active[.quoteDivider] == 2)
        precondition(AvaRingback.makeWave(rules: active).count == 44 + 2 * 16000 * 24 / 10)
        let sample = AvaRecord(key: AvaMessageKey(peer: 5, namespace: 0, number: 2), chat: "Дом", sender: "Юлия",
            sentAt: 1, group: nil, viewOnce: false,
            versions: [AvaRevision(text: String(repeating: "☀️", count: 60), editedAt: 1, attachments: [])],
            removedAt: Date(), capturedAt: Date())
        let quote = AvaReplyText(sample, answer: "Да", limit: 4096, rules: active)!
        precondition(quote.authorLength == "Юлия".utf16.count && quote.text == "Юлия — " + String(repeating: "☀️", count: 45) + "…\nДа")
        let foreign = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        precondition(AvaLiveRules.verify(v1, key: foreign, build: 80231, now: now) == nil)
        precondition(AvaLiveRules.verify(v1, key: pin, build: 80230, now: now) == nil)
        precondition(AvaLiveRules.verify(v1, key: pin, build: 90000, now: now) == nil)
        precondition(AvaLiveRules.verify(v1, key: pin, build: 80231, now: now - 600) == nil)
        var corrupted = try JSONDecoder().decode([String: Data].self, from: v1)
        corrupted["payload"]![7] ^= 1
        let damaged = try JSONEncoder().encode(corrupted)
        precondition(store.accept(damaged) == .rejected && store.accept(Data(repeating: 0, count: 16_385)) == .rejected)
        for change: [String: Any] in [
            ["schema": 2], ["revision": 0], ["note": "bad\nlink"], ["expiresAt": originalTime + 181 * 86400],
            ["settings": ["deletedOpacity": 101]], ["settings": ["quoteAuthorStyle": -1]],
            ["settings": ["refreshMinutes": 0]], ["settings": ["quoteCollapsed": 9]],
            ["groups": [["title": "x", "footer": "", "items": [["action": "clear", "title": "x", "detail": ""]]]]],
            ["groups": [["title": "x", "footer": "", "items": [["action": "preset", "title": "x", "detail": "", "values": ["ghost": 1]]]]]],
            ["groups": [["title": "x", "footer": "", "items": [["action": "control", "title": "x", "detail": "", "key": "quoteCharacters", "choices": [20, 200]]]]]]
        ] {
            let bad = try sign(2, change)
            precondition(store.accept(bad) == .rejected && store.current == active)
        }
        let clash = try sign(1, ["note": "Другая версия"])
        precondition(store.accept(clash) == .rejected)
        let preset = active.groups[0].items[0].preset
        precondition(store.choose(preset, revision: 1) && store.current[.quoteCharacters] == 64)
        precondition(!store.choose([.quoteCharacters: 3], revision: 1))
        precondition(!store.choose([.refreshMinutes: 10], revision: 1))
        let v2 = try sign(2, ["settings": ["quoteCharacters": 220, "deletedOpacity": 86]])
        precondition(store.accept(v2) == .updated && store.accept(v1) == .rejected)
        precondition(!store.choose([.quoteCharacters: 280], revision: 1))
        precondition(store.current[.quoteCharacters] == 64 && store.current[.deletedOpacity] == 86)
        let restored = AvaRuleStore(key: pin, build: 80232, defaults: preferences, clock: { now })
        precondition(restored.current == store.current)
        precondition(restored.choose([:], resetting: [.quoteCharacters], revision: 2))
        precondition(restored.current[.quoteCharacters] == 220)
        restored.enabled = false
        precondition(restored.current == .builtIn && restored.accept(v2) == .rejected)
        restored.enabled = true
        precondition(restored.current.revision == 2)
        now += 3700
        precondition(restored.current == .builtIn && restored.accept(v2) == .rejected)
        let old = try sign(1, ["expiresAt": now + 3600])
        let offline = AvaRuleStore(key: pin, build: 80232, defaults: preferences, clock: { now })
        precondition(offline.current == .builtIn && offline.accept(old) == .rejected)
        let rollback = try sign(3, ["expiresAt": now + 3600, "groups": [], "settings": [:] as [String: Int]])
        precondition(offline.accept(rollback) == .updated && offline.current[.quoteCharacters] == 200)
        print("PASS • signed live rules, catalog, personal overrides, quote and tone, replay, expiry, corruption and rollback")
    }

    static func revisionTools() throws {
        func pieces(_ value: String, _ ranges: [NSRange]) -> [String] {
            ranges.map {
                guard let part = Range($0, in: value) else { preconditionFailure("Split a grapheme") }
                return String(value[part])
            }
        }
        let family = "👩🏽‍🚀"
        let before = "Ждём \(family) в субботу у дома."
        let after = "Ждём 🧑🏻‍💻 в воскресенье у дома!"
        let delta = AvaTextDiff.compare(old: before, new: after)
        precondition(pieces(before, delta.removed) == [family, "субботу", "."])
        precondition(pieces(after, delta.added) == ["🧑🏻‍💻", "воскресенье", "!"])
        let prefix = String(repeating: "☀️ День ", count: 3000)
        let long = AvaTextDiff.compare(old: prefix + "ночь", new: prefix + "утро")
        precondition(long.added == [NSRange(location: prefix.utf16.count, length: 4)])
        let a = String(repeating: "🪁", count: 501), b = String(repeating: "🥇", count: 501)
        let bounded = AvaTextDiff.compare(old: a, new: b)
        precondition(pieces(a, bounded.removed) == [a] && pieces(b, bounded.added) == [b])
        let samples = ["", "е\u{308}", "ё", "👨‍👧‍👦", "👨‍👧‍👦!", "a  a", "b\na", "🇬🇪🇷🇺", "№7",
                       "У дома, у дома", "У дома", "1️⃣ 2️⃣", "A\tB 😅", "A\tC 😅"]
        func unmarked(_ text: String, _ ranges: [NSRange]) -> String {
            let result = NSMutableString(string: text)
            for range in ranges.reversed() {
                precondition(Range(range, in: text) != nil && range.length > 0)
                result.deleteCharacters(in: range)
            }
            return result as String
        }
        for lhs in samples {
            for rhs in samples {
                let result = AvaTextDiff.compare(old: lhs, new: rhs)
                precondition(unmarked(lhs, result.removed) == unmarked(rhs, result.added))
                if lhs == rhs { precondition(result.removed.isEmpty && result.added.isEmpty) }
            }
        }
        let file = AvaAttachment(resource: "doc", name: "Отчёт за июнь.pdf", kind: "Файл")
        let revisions = [AvaRevision(text: prefix + "В пятницу\nна каток", editedAt: 1, attachments: [file]),
                         AvaRevision(text: "В субботу", editedAt: 2, attachments: [])]
        let row = AvaRecord(key: AvaMessageKey(peer: 5, namespace: 0, number: 2), chat: "Дом", sender: "Юлия",
                            sentAt: 1, group: nil, viewOnce: false, versions: revisions, capturedAt: Date())
        let hit = AvaArchiveHit.find(in: row, term: "ПЯТНИЦУ")
        precondition(hit?.revision == 0 && hit?.excerpt?.hasSuffix("В пятницу на каток") == true)
        precondition(AvaArchiveHit.find(in: row, term: "отчет")?.file == file.name)
        precondition(AvaArchiveHit.find(in: row, term: "В ")?.revision == 1)
        precondition(AvaArchiveHit.find(in: row, term: "юлия")?.revision == 1)
        precondition(AvaArchiveHit.find(in: row, term: "май") == nil)
        var deleted = row
        deleted.removedAt = Date()
        let answer = "Уже еду 👋"
        let quoted = AvaReplyText(deleted, answer: answer, limit: 4096)!
        precondition(quoted.text == "Юлия: В субботу\n" + answer)
        precondition(quoted.authorLength == 4 && quoted.bodyOffset == 6)
        precondition((quoted.text as NSString).substring(from: quoted.answerOffset) == answer)
        precondition(quoted.originalBody == 0 ..< "В субботу".utf16.count)
        precondition(AvaReplyText(deleted, answer: String(repeating: "а", count: 4093), limit: 4096) == nil)
        deleted.versions = [AvaRevision(text: "День " + family + " конец", editedAt: 3, attachments: [])]
        precondition(AvaReplyText(deleted, answer: "", limit: 15)?.text == "Юлия: День …")
        deleted.versions = [AvaRevision(text: "  Кто?\nЯ 🌟 ", editedAt: 4, attachments: [])]
        let multibyte = AvaReplyText(deleted, answer: "🇷🇺", limit: 40)!
        precondition(multibyte.text == "Юлия: Кто? Я 🌟\n🇷🇺")
        precondition(multibyte.originalBody == 2 ..< 11)
        deleted.versions = [AvaRevision(text: String(repeating: family, count: 210), editedAt: 5, attachments: [])]
        let longQuote = AvaReplyText(deleted, answer: "ok", limit: 4096)!
        precondition(longQuote.text == "Юлия: " + String(repeating: family, count: 200) + "…\nok")
        deleted.versions = [AvaRevision(text: "", editedAt: 6, attachments: [file])]
        precondition(AvaReplyText(deleted, answer: "ok", limit: 1024)?.text == "Юлия: 📎 " + file.kind + "\nok")
        deleted.chatKind = .secret
        precondition(AvaReplyText(deleted, answer: answer, limit: 4096) == nil)
        precondition(AvaReplyText(row, answer: "ok", limit: 4096) == nil)
        print("PASS • archived reply, text and media labels, UTF-16, 200 graphemes, caption limit and protected sources")
        print("PASS • word and emoji differences, UTF-16 boundaries, bounded long rewrites, old captions and filenames")
    }

    static func selectiveMediaCleanup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        var vault = try AvaVault(directory: root, secret: secret)
        let photo = AvaAttachment(resource: "photo", name: "лето.jpg", kind: "Фото", tinyPreview: Data([1]))
        let voice = AvaAttachment(resource: "voice", name: "вопрос.ogg", kind: "Голосовое")
        let emoji = AvaAttachment(resource: "emoji/31", name: "emoji", kind: "Стикер", emojiFileId: 31)
        func row(peer: Int64, number: Int32, edit: Int32 = 1, once: Bool = false) -> AvaRecord {
            let v = AvaRevision(text: "версия \(edit)", editedAt: edit, attachments: once ? [photo] : [photo, voice],
                                emojiFiles: once ? nil : [emoji])
            return AvaRecord(key: AvaMessageKey(peer: peer, namespace: 0, number: number), chat: "Чат", sender: "Автор",
                             sentAt: 1, group: nil, viewOnce: once, versions: [v], capturedAt: Date(), photoState: once ? .held : nil)
        }
        func save(_ r: AvaRecord) throws {
            try vault.capture(r)
            for file in r.latest.allResources {
                try vault.importMedia(r.key, resource: file.resource, length: 30) { _, n in Data(repeating: 1, count: n) }
            }
        }
        let first = row(peer: 7, number: 1), second = row(peer: 8, number: 1), pinned = row(peer: 7, number: 2, once: true)
        try save(first)
        try vault.capture(row(peer: 7, number: 1, edit: 2))
        try save(second)
        try save(pinned)
        let snapshot = vault.mediaInventory(peer: 7)
        precondition(snapshot.total.bytes == 120 && snapshot.total.count == 4 && snapshot.preserved.bytes == 60)
        precondition(snapshot.messages == 2 && snapshot.revisions == 1 && snapshot.byKind[.photo]?.count == 1)
        precondition(snapshot.amount(for: [.photo, .voice]).bytes == 60 && snapshot.byKind[.sticker] == nil)
        let later = row(peer: 7, number: 3)
        try save(later)
        let removed = try vault.removeMedia(snapshot, kinds: [.photo, .sticker])
        precondition(removed.count == 1 && removed.bytes == 30)
        let again = try vault.removeMedia(snapshot, kinds: [.photo])
        precondition(again.count == 0)
        precondition(vault.mediaBytes == 270)
        let copies = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        precondition(copies.filter { $0.pathExtension == "blob" }.count == 9)
        vault = try AvaVault(directory: root, secret: secret)
        try rejects("inventory from a closed vault") { try vault.removeMedia(snapshot, kinds: [.voice]) }
        for untouched in [second, pinned, later] {
            precondition(vault.record(untouched.key)?.latest.attachments[0].isStored == true)
        }
        try vault.capture(row(peer: 7, number: 1, edit: 3))
        guard let clean = vault.record(first.key) else { throw TestError.expectedFailure("missing edited text") }
        precondition(clean.versions.count == 3 && clean.wasCleared(photo.resource))
        for version in clean.versions {
            precondition(!version.attachments[0].isStored && version.attachments[0].tinyPreview == nil)
            precondition(version.attachments[1].isStored && version.emojiFiles?.first?.isStored == true)
        }
        try rejects("late MediaBox result") {
            try vault.importMedia(first.key, resource: photo.resource, length: 30) { _, _ in preconditionFailure() }
        }
        precondition(!AvaArchiveOptions().permitsDownload(photo, in: clean, source: .personal, length: 30,
                                                         on: .wifi, opened: false, showingPage: true, age: 0))
        let cleared = try vault.removeMedia(vault.mediaInventory(peer: nil), kinds: Set(AvaMediaKind.allCases))
        precondition(cleared.count == 5 && vault.mediaBytes == 120 && vault.rollingBytes == 90)
        precondition(vault.record(pinned.key)?.keptPhoto == true)
        precondition(vault.record(first.key)?.versions.map(\.text) == ["версия 1", "версия 2", "версия 3"])
        print("PASS • scoped cleanup, snapshots, duplicate references, emoji, text, pinned photos, restart and late arrivals")
    }

    static func downloadPriority() {
        struct Request: AvaDownloadRequest {
            let tag: String
            var opened = false
        }
        var queue = AvaDownloadQueue<Request>()
        for tag in ["video", "music", "document", "photo"] { precondition(queue.submit(Request(tag: tag))) }
        precondition(queue.startNext()?.tag == "video")
        precondition(queue.startNext()?.tag == "music")
        precondition(queue.startNext() == nil)
        precondition(queue.submit(Request(tag: "photo", opened: true)))
        precondition(queue.startNext()?.tag == "photo" && queue.running.count == 3)
        precondition(!queue.submit(Request(tag: "photo", opened: true)))
        precondition(!queue.submit(Request(tag: "photo")) && queue.startNext() == nil)
        precondition(queue.finish("photo")?.opened == true && !queue.contains("photo"))
        precondition(queue.startNext() == nil)
        // If a Wi-Fi prefetch is now a manual request, a network change must
        // treat the existing transfer as manual without starting a second one.
        precondition(!queue.submit(Request(tag: "music", opened: true)))
        precondition(queue.running["music"]?.opened == true)
        var rule = AvaMediaRule()
        rule.mobile = []
        var settings = AvaArchiveOptions()
        settings.allowViewOnce = true
        settings.privacy.fetchOncePhotos = true
        settings.setRule(rule, for: .account)
        let photo = AvaAttachment(resource: "one", name: "photo.jpg", kind: "Фото")
        let archived = AvaRecord(key: AvaMessageKey(peer: 44, namespace: 0, number: 7), chat: "Чат", sender: "Маша",
                                 sentAt: 1, group: nil, viewOnce: true,
                                 versions: [AvaRevision(text: "", editedAt: 1, attachments: [photo])],
                                 capturedAt: Date(), chatKind: .personal, photoState: .held)
        func allowed(_ network: AvaTransfer?, opened: Bool, row: AvaRecord) -> Bool {
            settings.permitsDownload(photo, in: row, source: .personal, length: 42, on: network,
                                     opened: opened, showingPage: false, age: 0)
        }
        precondition(allowed(.wifi, opened: false, row: archived))
        precondition(!allowed(nil, opened: false, row: archived))
        let cancelled = queue.running.values.filter { !allowed(.mobile, opened: $0.opened, row: archived) }
        precondition(cancelled.map(\.tag) == ["video"])
        var changed = archived
        changed.versions[0].attachments = []
        precondition(!allowed(.wifi, opened: true, row: changed))
        changed = archived
        changed.versions[0].attachments[0].bytes = 42
        precondition(!allowed(.wifi, opened: true, row: changed))
        settings.privacy.fetchOncePhotos = false
        precondition(!allowed(.wifi, opened: false, row: archived))
        precondition(allowed(.mobile, opened: true, row: archived))
        settings.chats[44] = false
        precondition(!allowed(.wifi, opened: true, row: archived))
        for request in cancelled { queue.finish(request.tag) }
        precondition(queue.startNext()?.tag == "document")
        precondition(queue.running.count == 2 && queue.finish("music")?.opened == true)
        queue.removeAll()
        for i in 0 ..< 50 { precondition(queue.submit(Request(tag: String(i)))) }
        precondition(!queue.submit(Request(tag: "full")))
        precondition(queue.submit(Request(tag: "49", opened: true)))
        precondition(queue.submit(Request(tag: "extra", opened: true)))
        queue.cancelPending { $0.tag == "0" }
        precondition(!queue.contains("0") && !queue.contains("full"))
        precondition(queue.startNext()?.tag == "49")
        precondition(queue.startNext()?.tag == "extra")
        precondition(queue.startNext() == nil)
        queue.removeAll()
        precondition(queue.running.isEmpty && queue.startNext() == nil)
        var automatic = AvaArchiveOptions()
        automatic.allowViewOnce = true
        automatic.privacy.fetchOncePhotos = true
        var limited = automatic
        limited.privacy.fetchOncePhotos = false
        precondition(limited.restrictsDownloads(comparedTo: automatic))
        limited = automatic
        limited.privacy.manualBurn = false
        precondition(limited.restrictsDownloads(comparedTo: automatic))
        print("PASS • foreground promotion, network change, bounded queue, cancellation and no duplicate downloads")
    }

    static func advancedRules() throws {
        let v6 = #"{"enabled":true,"download":true,"allowViewOnce":true,"allowSecretScreenshots":true,"lock":true,"days":30,"megabytes":1024,"chats":[88,false,99,true]}"#
        var options = try JSONDecoder().decode(AvaArchiveOptions.self, from: Data(v6.utf8))
        precondition(options.exceptionPeers == [88, 99] && options.includes(99, kind: .secret))
        precondition(!options.hideSecretShotNotice && options.canHoldPhoto && !options.privacy.hidesPresence)
        precondition(!options.privacy.hidesTyping && !options.privacy.hidesStories && options.privacy.protectedFiles != true)
        let formats: [String] = ["Фото", "Видео", "Голосовое", "Кружок", "Аудио", "GIF", "Стикер", "Файл"]
        precondition(formats.map(AvaMediaKind.init(label:)) == AvaMediaKind.allCases)
        precondition(AvaMediaKind(label: "Иной формат") == .document)
        let chat = AvaRuleScope.chat(42, .group)
        let root = options.resolved(chat)
        precondition(root.types(.archive) == AvaMediaKind.all && root.limit(.mobile) == 25)
        precondition(!root.shouldFetch(showingPage: false, age: 0))
        precondition(root.shouldFetch(showingPage: true, age: 0))
        var general = AvaMediaRule()
        general.wifiMB = 1024
        general.mobileMB = 5
        general.mobile = [AvaMediaKind.voice.rawValue, AvaMediaKind.photo.rawValue]
        general.archive = AvaMediaKind.all.subtracting([AvaMediaKind.photo.rawValue])
        options.setRule(general, for: .account)
        let changed = options
        var group = AvaMediaRule()
        group.ageDays = 7
        group.mobileMB = 10
        group.fetchUnopened = true
        group.saveText = false
        options.setRule(group, for: .source(.group))
        var peerRule = AvaMediaRule()
        peerRule.wifi = []
        peerRule.keepRevisions = false
        options.setRule(peerRule, for: chat)
        let result = options.resolved(chat)
        precondition(!result.keeps(.photo) && result.keeps(.voice) && result.saveText == false && result.keepRevisions == false)
        precondition(result.limit(.wifi) == 1024 && result.limit(.mobile) == 10 && result.types(.wifi).isEmpty)
        precondition(!result.allowsFetch(.voice, on: .wifi, bytes: 42))
        precondition(result.allowsFetch(.voice, on: .mobile, bytes: 10 * 1_048_576))
        precondition(!result.allowsFetch(.photo, on: .mobile, bytes: 1))
        precondition(!result.allowsFetch(.voice, on: .mobile, bytes: 10 * 1_048_576 + 1))
        precondition(!result.allowsFetch(.voice, on: .mobile, bytes: nil))
        precondition(!result.allowsFetch(.video, on: .mobile, bytes: 1))
        precondition(!result.allowsFetch(.document, on: .archive, bytes: 1))
        precondition(result.shouldFetch(showingPage: false, age: 7 * 86400 - 1))
        precondition(!result.shouldFetch(showingPage: false, age: 7 * 86400))
        precondition(!result.shouldFetch(showingPage: true, age: -.infinity))
        precondition(!result.shouldFetch(showingPage: true, age: -301))
        precondition(options.restrictsDownloads(comparedTo: changed))
        precondition(options.resolved(.chat(43, .group)).allowsFetch(.voice, on: .wifi, bytes: 200_000_000))
        precondition(options.resolved(.chat(44, .channel)).limit(.mobile) == 5)
        precondition(options.exceptionPeers == [42, 88, 99] && options.exceptionKinds?[42] == .group)
        options.privacy.ghost = true
        options.privacy.manualBurn = true
        options.privacy.hiddenSecretShots = true
        precondition(options.privacy.hidesPresence && options.privacy.hidesTyping && options.privacy.hidesStories)
        precondition(options.canHoldPhoto && options.hideSecretShotNotice)
        options.privacy.stories = false
        precondition(!options.privacy.hidesStories && options.privacy.hidesTyping && options.privacy.hidesPresence)
        options.privacy.ghost = false
        options.allowSecretScreenshots = false
        options.allowViewOnce = false
        precondition(!options.canHoldPhoto && !options.hideSecretShotNotice && !options.privacy.hidesTyping)
        let restored = try JSONDecoder().decode(AvaArchiveOptions.self, from: JSONEncoder().encode(options))
        precondition(options == restored && restored.resolved(chat) == result)
        options.setChat(42, kind: .group, enabled: false)
        precondition(!options.includes(42, kind: .group))
        options.resetChat(42)
        precondition(options.includes(42, kind: .group) && options.exceptionPeers == [88, 99])
        precondition(options.resolved(chat).types(.wifi) == AvaMediaKind.all)
        options.personal = false
        options.setChat(9, kind: .personal, enabled: true)
        precondition(options.includes(9, kind: .personal) && !options.includes(10, kind: .personal))
        options.enabled = false
        precondition(!options.includes(9, kind: .personal) && !options.includes(99, kind: .secret))
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let vault = try AvaVault(directory: scratch, secret: Data(repeating: 17, count: 32))
        let key = AvaMessageKey(peer: 42, namespace: 0, number: 7)
        let version = AvaRevision(text: "Первая", editedAt: 1, attachments: [AvaAttachment(resource: "a", name: "a.pdf", kind: "Файл")])
        var row = AvaRecord(key: key, chat: "Чат", sender: "Автор", sentAt: 1, group: nil, viewOnce: false, versions: [version], capturedAt: Date())
        try vault.capture(row)
        try vault.importMedia(key, resource: "a", length: 10) { _, size in Data(repeating: 7, count: size) }
        row.versions = [AvaRevision(text: "Новая", editedAt: 2, attachments: [])]
        try vault.capture(row, keepRevisions: false)
        precondition(vault.record(key)?.versions.count == 1 && vault.record(key)?.latest.text == "Новая" && vault.mediaBytes == 0)
        print("PASS • migrated 80006, eight formats, Wi-Fi/cellular, limits, precedence, exclusions, revision cleanup and privacy")
    }

    static func archivedRoundVideo() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        var vault = try AvaVault(directory: root, secret: secret)
        let id = AvaMessageKey(peer: 21, namespace: 0, number: 33)
        let legacy = Data(#"{"resource":"round-1","name":"video.mp4","kind":"Кружок","duration":4,"localId":17}"#.utf8)
        let plain = try JSONDecoder().decode(AvaAttachment.self, from: legacy)
        precondition(plain.roundLayout == nil)
        let layout = AvaRoundVideoLayout(seconds: 4.4375, timeline: Data("test timeline".utf8))
        func row(_ metadata: AvaRoundVideoLayout?, edit: Int32 = 0) -> AvaRecord {
            var file = plain
            file.roundLayout = metadata
            if metadata != nil { file.width = 848; file.height = 848; file.localId = 99 }
            let revision = AvaRevision(text: edit == 0 ? "" : "новая подпись", editedAt: edit, attachments: [file])
            return AvaRecord(key: id, chat: "Группа", sender: "Юлия", sentAt: 123, group: nil,
                             viewOnce: false, versions: [revision], capturedAt: Date())
        }
        try vault.capture(row(nil))
        try vault.importMedia(id, resource: plain.resource, length: 64) { _, n in Data(repeating: 3, count: n) }
        try vault.capture(row(layout))
        try vault.capture(row(nil))
        let enriched = vault.record(id)
        precondition(enriched?.versions.count == 1 && enriched?.latest.attachments.first?.localId == 17)
        precondition(enriched?.latest.attachments.first?.width == 848 && enriched?.latest.attachments.first?.bytes == 64)
        try vault.capture(row(nil, edit: 1))
        try vault.removed(id)
        vault = try AvaVault(directory: root, secret: secret)
        let restored = vault.record(id)
        precondition(restored?.removedAt != nil && restored?.versions.count == 2)
        precondition(restored?.versions.allSatisfy { $0.attachments.first?.roundLayout == layout } == true)
        let result = try vault.removeMedia(vault.mediaInventory(peer: id.peer), kinds: [.roundVideo])
        precondition(result.count == 1 && result.bytes == 64)
        vault = try AvaVault(directory: root, secret: secret)
        precondition(vault.record(id)?.versions.allSatisfy { $0.attachments.first?.roundLayout == nil } == true)
        print("PASS • round video metadata, legacy rows, late enrichment, edits, deletion, restart and cleanup")
    }

    static func archive() throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: scratch) }
        let root = scratch.appendingPathComponent("vault", isDirectory: true)
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        var vault = try AvaVault(directory: root, secret: key)
        let now = Date()
        func record(peer: Int64 = 10, number: Int32 = 55, text: String = "Видимый секрет", edit: Int32 = 0, date: Date? = nil) -> AvaRecord {
            let item = AvaAttachment(resource: "local-image-554", name: "test-photo.jpg", kind: "Фото")
            let version = AvaRevision(text: text, editedAt: edit, attachments: [item])
            return AvaRecord(key: AvaMessageKey(peer: peer, namespace: 0, number: number), chat: "Чат", sender: "Юлия",
                             sentAt: 1234, group: nil, viewOnce: false, versions: [version], capturedAt: date ?? now)
        }
        let first = record(), other = record(peer: 11)
        try vault.capture(first)
        try vault.capture(other)
        try vault.capture(first)
        precondition(vault.count == 2 && vault.list(peer: 10).count == 1)
        let bytes = Data(repeating: 0xA3, count: 1024 * 1024 + 17)
        let resource = first.latest.attachments[0].resource
        try rejects("partial input") {
            try vault.importMedia(first.key, resource: resource, length: 77) { _,_ in Data([0]) }
        }
        try rejects("oversize input") {
            try vault.importMedia(first.key, resource: resource, length: AvaVault.maxFileSize + 1) { _,_ in nil }
        }
        precondition(vault.mediaBytes == 0)
        func store(_ row: AvaRecord) throws {
            try vault.importMedia(row.key, resource: resource, length: Int64(bytes.count)) { offset, count in
                bytes.subdata(in: Int(offset) ..< Int(offset) + count)
            }
        }
        try store(first)
        try store(first)
        try vault.capture(record(text: "Обновление", edit: 30))
        try vault.capture(record(text: "Старые данные", edit: 2))
        precondition(vault.record(first.key)?.versions.count == 2 && vault.mediaBytes == bytes.count)
        try vault.removed(first.key, at: now)
        try vault.capture(record(text: "Запоздалый кадр", edit: 40))
        try vault.removed(first.key, at: now.addingTimeInterval(30))
        precondition(vault.record(first.key)?.removedAt == now && vault.record(first.key)?.latest.text == "Обновление")
        precondition(vault.record(other.key)?.removedAt == nil)
        let files = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        precondition(files.filter { $0.pathExtension == "partial" }.isEmpty)
        for file in files {
            let data = try Data(contentsOf: file)
            for privateText in [first.latest.text, first.sender, resource, "test-photo.jpg"] {
                precondition(data.range(of: Data(privateText.utf8)) == nil && !file.lastPathComponent.contains(privateText))
            }
            precondition(data.range(of: bytes.prefix(128)) == nil)
        }
        try rejects("wrong device key") { _ = try AvaVault(directory: root, secret: Data(repeating: 99, count: 32)) }
        vault = try AvaVault(directory: root, secret: key)
        precondition(vault.mediaBytes == bytes.count && vault.record(first.key)?.latest.attachments[0].isStored == true)
        precondition(vault.deleted(peer: 10).map(\.key) == [first.key])
        precondition(vault.deleted(peer: 11).isEmpty)
        let broken = root.appendingPathComponent("damaged.row")
        let retained = root.appendingPathComponent("unknown.blob")
        try Data([123, 42]).write(to: broken)
        try Data([1]).write(to: retained)
        let recovered = try AvaVault(directory: root, secret: key)
        precondition(recovered.count == 2 && recovered.mediaBytes == vault.mediaBytes)
        precondition(fm.fileExists(atPath: retained.path) && fm.fileExists(atPath: broken.path))
        try fm.removeItem(at: broken)
        vault = try AvaVault(directory: root, secret: key)
        precondition(!fm.fileExists(atPath: retained.path))
        let preview = try vault.imageData(first.key, resource: resource, maximum: 2000000)
        precondition(preview == bytes)
        try rejects("in-memory preview limit") { _ = try vault.imageData(first.key, resource: resource, maximum: 512) }
        let destination = scratch.appendingPathComponent("preview/test.jpg")
        try vault.exportMedia(first.key, resource: resource, to: destination)
        let copy = try Data(contentsOf: destination)
        precondition(copy == bytes)
        try fm.removeItem(at: destination)
        let asset = files.first { $0.pathExtension == "blob" }!
        let original = try Data(contentsOf: asset)
        var damaged = original
        damaged[damaged.count - 4] ^= 0x01
        for invalid in [damaged, original.dropLast(50), original + Data([1])] {
            try invalid.write(to: asset)
            try rejects("corrupt attachment") { try vault.exportMedia(first.key, resource: resource, to: destination) }
            precondition(!fm.fileExists(atPath: destination.path))
        }
        try original.write(to: asset)
        try vault.erase(first.key)
        precondition(vault.deleted(peer: 10).isEmpty)
        precondition(vault.mediaBytes == 0 && vault.count == 1 && !fm.fileExists(atPath: asset.path))
        for n in 1 ... 25 { try vault.capture(record(peer: 11, text: "V\(n)", edit: Int32(n))) }
        precondition(vault.record(other.key)?.versions.count == 20)
        try vault.capture(record(peer: 20, date: now.addingTimeInterval(-43 * 86400)))
        var options = AvaArchiveOptions()
        try vault.trim(options: options, now: now)
        precondition(vault.count == 1 && vault.list(peer: 11).count == 1)
        options.megabytes = 1
        try store(other)
        try vault.trim(options: options, now: now)
        precondition(vault.count == 0 && vault.mediaBytes == 0)
        try vault.capture(first)
        try store(first)
        try fm.removeItem(at: asset)
        try vault.erase(first.key)
        precondition(vault.count == 0 && vault.mediaBytes == 0)
        precondition(!options.allowViewOnce && !options.allowSecretScreenshots && options.lock && options.shouldOfferViewOnce)
        var expanded = options
        expanded.allowViewOnce = true
        expanded.inlineDeleted = false
        precondition(!expanded.restrictsDownloads(comparedTo: options))
        precondition(options.restrictsDownloads(comparedTo: expanded))
        expanded.chats[999] = false
        precondition(expanded.restrictsDownloads(comparedTo: options))
        options.viewOnceChoiceMade = true
        precondition(!options.shouldOfferViewOnce)
        let restoredChoices = try JSONDecoder().decode(AvaArchiveOptions.self, from: JSONEncoder().encode(options))
        precondition(!restoredChoices.shouldOfferViewOnce)
        precondition(!options.includes(1, kind: .secret) && options.includes(1, kind: .personal))
        precondition(options.includes(2, kind: .group) && options.includes(3, kind: .channel))
        options.chats[1] = false
        precondition(!options.includes(1, kind: .personal))
    }

    /// A later edit can leave the same visible caption. Out-of-order history pages
    /// must not override its timestamp, even across a restart or a late media fetch.
    static func archiveDeliveryOrder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        var vault = try AvaVault(directory: root, secret: secret)
        let id = AvaMessageKey(peer: 200, namespace: 0, number: 43)
        let now = Date()
        func message(_ text: String, edit: Int32, local: Int64) -> AvaRecord {
            let item = AvaAttachment(resource: "clip", name: "заметка.ogg", kind: "Голосовое",
                                     duration: 12, mimeType: "audio/ogg", localId: local)
            return AvaRecord(key: id, chat: "Чат", sender: "Юлия", sentAt: 1, group: nil, viewOnce: false,
                             versions: [AvaRevision(text: text, editedAt: edit, attachments: [item])], capturedAt: now)
        }
        try vault.capture(message("Первая подпись", edit: 10, local: 501))
        try vault.capture(message("Вторая подпись", edit: 20, local: 502))
        try vault.capture(message("Вторая подпись", edit: 40, local: 503))
        vault = try AvaVault(directory: root, secret: secret)
        try vault.capture(message("Устаревший ответ", edit: 30, local: 504))
        try vault.removed(id, at: now)
        let clip = Data([4, 8, 15, 16, 23, 42])
        try vault.importMedia(id, resource: "clip", length: Int64(clip.count)) { _, _ in clip }
        vault = try AvaVault(directory: root, secret: secret)
        let rows = vault.deleted(peer: id.peer)
        guard rows.count == 1, let row = rows.first, row.versions.count == 2,
              row.latest.text == "Вторая подпись", row.latest.editedAt == 40 else {
            throw TestError.expectedFailure("stale edit replaced the final caption")
        }
        precondition(row.versions.allSatisfy { $0.attachments[0].localId == 501 && $0.attachments[0].isStored })
        precondition(vault.mediaBytes == clip.count)
        let restored = try vault.imageData(id, resource: "clip", maximum: Int64(clip.count))
        precondition(restored == clip)
        try vault.erase(id)
        try rejects("late download cannot recreate an erased record") {
            try vault.importMedia(id, resource: "clip", length: Int64(clip.count)) { _, _ in clip }
        }
        precondition(vault.mediaBytes == 0 && vault.count == 0)
        print("PASS • reordered edits, restored voice notes after restart and late download cleanup")
    }

    static func inlineEmojiHistory() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        defer { try? fm.removeItem(at: root) }
        var vault = try AvaVault(directory: root, secret: secret)
        let key = AvaMessageKey(peer: 14, namespace: 0, number: 8)
        let first = Data("a:0,2".utf8), second = Data("b:0,2,a:3,2,a:6,2".utf8)
        func message(_ text: String, _ date: Int32, _ entities: Data) -> AvaRecord {
            AvaRecord(key: key, chat: "Канал", sender: "Оля", sentAt: 7, group: nil, viewOnce: false,
                      versions: [AvaRevision(text: text, editedAt: date, attachments: [], entities: entities)],
                      capturedAt: Date(), chatKind: .channel)
        }
        let star = AvaAttachment(resource: "emoji/11", name: "emoji", kind: "Стикер", mimeType: "application/x-tgsticker",
                                 stickerEmoji: "🌟", localId: 55, emojiFileId: 11, emojiPremium: true, emojiSingleColor: true)
        let moon = AvaAttachment(resource: "emoji/12", name: "emoji", kind: "Стикер", mimeType: "video/webm",
                                 stickerEmoji: "🌙", localId: 56, emojiFileId: 12, emojiPremium: false)
        try vault.capture(message("🌟", 7, first))
        let edit = message("🌙 🌟 🌟", 8, second)
        try vault.capture(edit)
        let linked = try vault.linkEmoji(key, entities: second, files: [star, star, moon])
        let repeated = try vault.linkEmoji(key, entities: second, files: [star, moon])
        let refresh = try vault.capture(edit)
        precondition(linked && !repeated && !refresh && vault.record(key)?.versions.count == 2)
        precondition(vault.record(key)?.latest.emojiFiles?.count == 2 && vault.record(key)?.latest.attachments.isEmpty == true)
        try vault.removed(key)
        for file in [star, moon] {
            let bytes = Data(file.resource.utf8)
            try vault.importMedia(key, resource: file.resource, length: Int64(bytes.count)) { offset, count in
                bytes.subdata(in: Int(offset) ..< Int(offset) + count)
            }
        }
        let delayed = try vault.linkEmoji(key, entities: first, files: [star])
        precondition(delayed)
        vault = try AvaVault(directory: root, secret: secret)
        let removed = vault.deleted(peer: key.peer).first!
        precondition(removed.key == key && removed.latest.entities == second && removed.latest.text == "🌙 🌟 🌟")
        precondition(removed.versions.count == 2 && removed.versions.first?.emojiFiles?.first?.isStored == true)
        precondition(removed.latest.emojiFiles?.allSatisfy(\.isStored) == true && removed.latest.attachments.isEmpty)
        precondition(removed.latest.emojiFiles?.first?.emojiSingleColor == true && removed.latest.emojiFiles?.first?.emojiPremium == true)
        precondition(vault.mediaBytes == Int64(star.resource.utf8.count + moon.resource.utf8.count))
        for file in [star, moon] {
            let target = root.appendingPathComponent("export/\(file.localId!)")
            try vault.exportMedia(key, resource: file.resource, to: target)
            let bytes = try Data(contentsOf: target)
            precondition(bytes == Data(file.resource.utf8))
        }
        try vault.erase(key)
        let stale = try vault.linkEmoji(key, entities: first, files: [star])
        precondition(!stale && vault.mediaBytes == 0 && vault.count == 0)
        print("PASS • inline premium emoji, repeated ranges, late files, edits, deletion, restart, export and cleanup")
    }

    static func rapidEmojiEdits() throws {
        let key = AvaMessageKey(peer: 90, namespace: 0, number: 31)
        let first = Data("before".utf8), second = Data("after".utf8)
        let now = Date(timeIntervalSince1970: 100)
        var requests = AvaEmojiRequests()
        precondition(requests.begin(key, version: first, network: true, now: now))
        precondition(!requests.begin(key, version: first, network: true, now: now.addingTimeInterval(0.1)))
        precondition(requests.begin(key, version: second, network: true, now: now.addingTimeInterval(0.2)))
        precondition(requests.begin(key, version: second, network: false, now: now.addingTimeInterval(0.3)))
        precondition(requests.begin(key, version: second, network: true, now: now.addingTimeInterval(0.4)))
        precondition(!requests.begin(key, version: second, network: true, now: now.addingTimeInterval(25)))
        precondition(requests.begin(key, version: second, network: true, now: now.addingTimeInterval(31)))
        for number in 0 ... AvaEmojiRequests.capacity {
            let item = AvaMessageKey(peer: 91, namespace: 0, number: Int32(number))
            precondition(requests.begin(item, version: first, network: false, now: now.addingTimeInterval(Double(35 + number))))
        }
        precondition(requests.keys.count == AvaEmojiRequests.capacity && !requests.keys.contains(key))
        requests.removeAll()
        precondition(requests.keys.isEmpty)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        defer { try? FileManager.default.removeItem(at: root) }
        var vault = try AvaVault(directory: root, secret: secret)
        let star = AvaAttachment(resource: "emoji/11", name: "emoji", kind: "Стикер", mimeType: "image/webp",
                                 stickerEmoji: "⭐", localId: 55, emojiFileId: 11, emojiPremium: true)
        var row = AvaRecord(key: key, chat: "Группа", sender: "Оля", sentAt: 7, group: nil, viewOnce: false,
                            versions: [AvaRevision(text: "⭐", editedAt: 7, attachments: [], entities: first, emojiFiles: [star])],
                            capturedAt: now, originalStableId: 24, originalStableVersion: 1, chatKind: .group)
        try vault.capture(row, keepRevisions: false)
        let blob = Data("original".utf8)
        try vault.importMedia(key, resource: star.resource, length: Int64(blob.count)) { _, _ in blob }
        row.originalStableVersion = 2
        let reused = vault.record(key)?.reusableEmoji([11, 12])
        precondition(reused?.count == 1 && reused?.first?.isStored == true)
        precondition(vault.record(key)?.reusableEmoji([12]) == nil)
        row.versions = [AvaRevision(text: "Привет ⭐ 🌙", editedAt: 7, attachments: [], entities: second, emojiFiles: reused)]
        try vault.capture(row, keepRevisions: false)
        try vault.removed(key)
        vault = try AvaVault(directory: root, secret: secret)
        let restored = vault.deleted(peer: key.peer).first!
        precondition(!restored.isEdited && restored.latest.text == "Привет ⭐ 🌙")
        precondition(restored.latest.emojiFiles?.first?.localId == 55 && vault.mediaBytes == Int64(blob.count))
        let file = root.appendingPathComponent("export/star")
        try vault.exportMedia(key, resource: star.resource, to: file)
        let restoredBytes = try Data(contentsOf: file)
        precondition(restoredBytes == blob)
        print("PASS • rapid emoji edits, offline retry, bounded lookups and original file with revision history disabled")
    }

    static func photoLifetime() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        defer { try? fm.removeItem(at: root) }
        var vault = try AvaVault(directory: root, secret: secret)
        let key = AvaMessageKey(peer: 34, namespace: 0, number: 12)
        let original = AvaAttachment(resource: "full", name: "photo.jpg", kind: "Фото")
        let bytes = Data(repeating: 93, count: 1_100_000)
        let now = Date()
        var row = AvaRecord(key: key, chat: "Личный", sender: "Юлия", sentAt: 10, group: nil, viewOnce: true,
                            versions: [AvaRevision(text: "Подпись", editedAt: 10, attachments: [original])],
                            capturedAt: now, chatKind: .personal, photoState: .held)
        try vault.capture(row)
        try rejects("incomplete original") { try vault.verifyHeldPhoto(key) }
        try rejects("no receipt before saving") { try vault.photoReported(key) }
        try rejects("short download") {
            try vault.importMedia(key, resource: "full", length: Int64(bytes.count)) { _, count in Data(repeating: 1, count: count - 1) }
        }
        try vault.importMedia(key, resource: "full", length: Int64(bytes.count)) { offset, count in
            bytes.subdata(in: Int(offset) ..< Int(offset) + count)
        }
        precondition(vault.rollingCount == 0 && vault.rollingBytes == 0 && vault.mediaBytes == Int64(bytes.count))
        var options = AvaArchiveOptions()
        options.days = 1
        options.megabytes = 1
        options.allowViewOnce = true
        row.versions[0].attachments = [AvaAttachment(resource: "thumb", name: "photo.jpg", kind: "Фото")]
        let replaced = try vault.capture(row)
        precondition(!replaced)
        for pass in 0 ..< 4 {
            vault = try AvaVault(directory: root, secret: secret)
            try vault.trim(options: options, now: now.addingTimeInterval(365 * 86400))
            let saved = vault.record(key)!
            precondition(saved.keptPhoto && saved.latest.attachments.first?.resource == "full")
            precondition(saved.photoState == (pass < 2 ? .held : .reported))
            precondition((saved.removedAt == nil) == (pass < 2))
            let target = root.appendingPathComponent("export/\(pass).jpg")
            try vault.exportMedia(key, resource: "full", to: target)
            let exported = try Data(contentsOf: target)
            precondition(exported == bytes && vault.rollingBytes == 0 && vault.rollingCount == 0)
            if pass < 2 { try vault.verifyHeldPhoto(key) }
            if pass == 1 {
                let blob = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first { $0.pathExtension == "blob" }!
                let valid = try Data(contentsOf: blob)
                try valid.dropLast().write(to: blob)
                try rejects("truncated original") { try vault.verifyHeldPhoto(key) }
                try valid.write(to: blob)
                try vault.verifyHeldPhoto(key)
                try vault.photoReported(key, at: now)
                try vault.photoReported(key, at: now.addingTimeInterval(300))
                precondition(vault.record(key)?.removedAt == now)
                try rejects("already reported") { try vault.verifyHeldPhoto(key) }
            }
        }
        let concealed = vault.deleted(peer: key.peer, options: options)
        precondition(concealed.count == 1 && concealed[0].latest.attachments.isEmpty && !concealed[0].latest.text.contains("Подпись"))
        try vault.erase(key)
        precondition(vault.count == 0 && vault.rollingCount == 0 && vault.rollingBytes == 0 && vault.mediaBytes == 0)
        print("PASS • original verified before reporting, repeated exports, restart, failed download, pinning and manual removal")
    }

    static func viewOnceAndLimits() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        defer { try? fm.removeItem(at: root) }
        var vault = try AvaVault(directory: root, secret: secret)
        let now = Date()
        func record(_ number: Int32, once: Bool, media: Bool, age: Double) -> AvaRecord {
            let item = AvaAttachment(resource: "resource-\(number)", name: "private-name.jpg", kind: "Фото", tinyPreview: Data([0,1,2]))
            return AvaRecord(key: AvaMessageKey(peer: 33, namespace: 0, number: number), chat: "Channel", sender: "Юлия",
                             sentAt: 55, group: nil, viewOnce: once,
                             versions: [AvaRevision(text: "Секретная подпись", editedAt: 55, attachments: media ? [item] : [])],
                             capturedAt: now.addingTimeInterval(-age), chatKind: .channel)
        }
        let photo = record(1, once: true, media: true, age: 30)
        let text = record(2, once: false, media: false, age: 90)
        let ordinary = record(3, once: false, media: true, age: 0)
        for row in [photo, text, ordinary] { try vault.capture(row) }
        try vault.removed(photo.key, at: now.addingTimeInterval(-15))
        let bytes = Data(repeating: 88, count: 620_000)
        for row in [photo, ordinary] {
            try vault.importMedia(row.key, resource: row.latest.attachments[0].resource, length: Int64(bytes.count)) { offset, count in
                bytes.subdata(in: Int(offset) ..< Int(offset) + count)
            }
        }
        vault = try AvaVault(directory: root, secret: secret)
        var options = AvaArchiveOptions()
        precondition(vault.deleted(peer: 33, options: options).isEmpty)
        options.allowViewOnce = true
        let concealed = vault.deleted(peer: 33, options: options)
        precondition(concealed.count == 1 && concealed[0].versions.count == 1)
        precondition(concealed[0].latest.attachments.isEmpty && concealed[0].latest.text == "Фото · Открыть архив")
        let visibleData = try JSONEncoder().encode(concealed)
        precondition(!String(decoding: visibleData, as: UTF8.self).contains("private-name"))
        let page = AvaTimeline.page(concealed, peer: 33, namespace: 0, live: [], lower: nil, upper: nil, includeOpened: true)
        precondition(page == concealed && page[0].latest.text != photo.latest.text)
        precondition(AvaTimeline.page(concealed, peer: 33, namespace: 0, live: [1], lower: nil, upper: nil, includeOpened: true).isEmpty)
        options.channels = false
        precondition(vault.deleted(peer: 33, options: options).isEmpty)
        options.megabytes = 1
        try vault.trim(options: options, now: now)
        precondition(vault.record(ordinary.key) == nil && vault.record(text.key) != nil)
        precondition(vault.record(photo.key)?.latest.attachments[0].isStored == true)
        precondition(vault.historyKeys == [photo.key])
        let target = root.appendingPathComponent("export/test.jpg")
        try vault.exportMedia(photo.key, resource: photo.latest.attachments[0].resource, to: target)
        let exported = try Data(contentsOf: target)
        precondition(exported == bytes)
        try vault.erase(photo.key)
        precondition(vault.historyKeys.isEmpty)
        print("PASS • one-time file after deletion, concealed chat link, export, feed limits and text preservation")
    }

    /// One peer per chat type, all using the same numeric message id. Resource
    /// strings and user-visible filenames may repeat, including across edits.
    static func attachmentVersionsAndIsolation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        var vault = try AvaVault(directory: root, secret: secret)
        let formats: [(String, String)] = [
            ("Фото", "image/jpeg"), ("Видео", "video/mp4"), ("Голосовое", "audio/ogg"),
            ("Кружок", "video/mp4"), ("Аудио", "audio/mpeg"), ("Файл", "application/pdf"),
            ("GIF", "image/gif"), ("Стикер", "image/webp"), ("Стикер", "video/webm"),
            ("Стикер", "application/x-tgsticker")
        ]
        let scopes: [AvaChatKind] = [.personal, .group, .channel]
        let stamp = Date(timeIntervalSince1970: 1_798_500_000)
        var expected: [AvaMessageKey: [String: Data]] = [:]
        for (index, kind) in scopes.enumerated() {
            let key = AvaMessageKey(peer: 800 + Int64(index), namespace: 0, number: 44)
            func make(_ revision: Int, formatting: Bool = false) -> AvaRecord {
                let items = formats.enumerated().map { n, format -> AvaAttachment in
                    let resource = "resource-\(n)" + (n == 0 && revision > 0 ? "-replacement" : "")
                    return AvaAttachment(resource: resource, name: "Одинаковое имя", kind: format.0,
                                         duration: n == 2 ? 17 : nil, mimeType: format.1,
                                         waveform: n == 2 ? Data([3, 5, 8]) : nil, localId: Int64(100 * revision + n + 1))
                }
                let revision = AvaRevision(text: "Подпись", editedAt: 123, attachments: items, entities: formatting ? Data([1]) : nil)
                return AvaRecord(key: key, chat: "Чат", sender: "Автор", sentAt: 123, group: nil, viewOnce: false,
                                 versions: [revision], capturedAt: stamp, thread: kind == .group ? 7 : nil, chatKind: kind)
            }
            try vault.capture(make(0))
            try vault.capture(make(1))
            try vault.capture(make(2, formatting: true))
            try vault.capture(make(3, formatting: true))
            try vault.removed(key, at: stamp)
            let saved = vault.record(key)!
            precondition(saved.versions.count == 3 && saved.latest.entities == Data([1]))
            precondition(saved.latest.attachments[2].localId == saved.versions[0].attachments[2].localId)
            for item in saved.versions.flatMap(\.attachments) where expected[key]?[item.resource] == nil {
                // Use deterministic data to isolate storage from codec and UI tests.
                let data = Data("\(key.peer) • \(item.resource) • \(item.kind)".utf8)
                expected[key, default: [:]][item.resource] = data
                try vault.importMedia(key, resource: item.resource, length: Int64(data.count)) { offset, size in
                    data.subdata(in: Int(offset) ..< Int(offset) + size)
                }
            }
        }
        vault = try AvaVault(directory: root, secret: secret)
        for (key, files) in expected {
            let row = vault.deleted(peer: key.peer).first!
            precondition(row.key == key && row.resources.count == formats.count + 1)
            precondition(row.versions.allSatisfy { $0.attachments.allSatisfy(\.isStored) })
            precondition(row.latest.attachments[2].durationText == "0:17" && row.latest.attachments[2].waveform == Data([3, 5, 8]))
            precondition(row.latest.attachments.map(\.mimeType) == formats.map { $0.1 })
            for (resource, expectedData) in files {
                let url = root.appendingPathComponent("export/\(key.peer)/\(resource)")
                try vault.exportMedia(key, resource: resource, to: url)
                let actual = try Data(contentsOf: url)
                precondition(actual == expectedData)
            }
        }
        let one = AvaMessageKey(peer: 801, namespace: 0, number: 44)
        try vault.erase(one)
        vault = try AvaVault(directory: root, secret: secret)
        precondition(vault.count == 2 && vault.deleted(peer: one.peer).isEmpty)
        for (key, files) in expected where key != one {
            let actual = try vault.imageData(key, resource: "resource-0", maximum: 1024)
            precondition(actual == files["resource-0"])
        }
        print("PASS • independent chat files after edits, formatting, restart, export and selective deletion")
    }

    static func chatScopesAndEdits() throws {
        let json = #"{"enabled":true,"download":true,"allowViewOnce":true,"allowSecretScreenshots":false,"lock":true,"days":30,"megabytes":1024,"chats":[42,false,43,true]}"#
        var preferences = try JSONDecoder().decode(AvaArchiveOptions.self, from: Data(json.utf8))
        precondition(preferences.allowViewOnce && !preferences.includes(42, kind: .group))
        precondition(preferences.includes(1, kind: .group) && preferences.includes(2, kind: .channel))
        precondition(!preferences.includes(3, kind: .secret) && !preferences.includes(43, kind: .unavailable))
        preferences.channels = false
        precondition(!preferences.includes(1, kind: .channel) && preferences.includes(1, kind: .group))
        precondition(preferences.includes(43, kind: .channel))
        precondition(!preferences.shouldFetch(kind: .group, showingPage: false, age: 1))
        precondition(preferences.shouldFetch(kind: .group, showingPage: true, age: 1))
        preferences.backgroundFeeds = true
        precondition(preferences.shouldFetch(kind: .group, showingPage: false, age: 1))
        precondition(!preferences.shouldFetch(kind: .group, showingPage: true, age: 86400))
        preferences.enabled = false
        precondition(!preferences.includes(43, kind: .channel))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        var vault = try AvaVault(directory: directory, secret: secret)
        let now = Date()
        func record(_ number: Int32, _ version: UInt32, topic: Int64?, once: Bool = false) -> AvaRecord {
            let item = AvaAttachment(resource: "image-\(version)", name: "photo.jpg", kind: "Фото")
            let revision = AvaRevision(text: "Подпись", editedAt: 9999, attachments: [item])
            return AvaRecord(key: AvaMessageKey(peer: 77, namespace: 0, number: number), chat: "Группа", sender: "Юлия",
                             sentAt: 9900, group: nil, viewOnce: once, versions: [revision], capturedAt: now,
                             thread: topic, originalStableId: 7, originalStableVersion: version)
        }
        let first = record(25, 0, topic: 12)
        try vault.capture(first)
        for version in 1 ... 25 { try vault.capture(record(25, UInt32(version), topic: 12)) }
        try vault.capture(record(25, 24, topic: 12))
        let saved = vault.record(first.key)!
        precondition(saved.versions.count == 20 && saved.versions[0].attachments[0].resource == "image-0")
        precondition(saved.latest.attachments[0].resource == "image-25")
        try vault.removed(first.key)
        for row in [record(26, 0, topic: 13), record(27, 0, topic: nil), record(28, 0, topic: 12, once: true)] {
            try vault.capture(row)
            try vault.removed(row.key)
        }
        vault = try AvaVault(directory: directory, secret: secret)
        let deleted = vault.deleted(peer: 77)
        func page(_ topic: Int64?, _ forum: Bool) -> [Int32] {
            AvaTimeline.page(deleted, peer: 77, namespace: 0, live: [], lower: nil, upper: nil,
                             thread: topic, separateTopics: forum).map(\.key.number)
        }
        precondition(page(12, true) == [25] && page(13, true) == [26] && page(14, true).isEmpty)
        precondition(page(nil, true) == [27] && page(nil, false) == [25, 26, 27])
        print("PASS • scope migration, per-chat exceptions, thread isolation, same-second media edits and original retention")
    }

    static func timeline() throws {
        var timelinePage = AvaTimeline.VisiblePage()
        precondition(!timelinePage.update([1, 2, 3], sameLocation: false))
        precondition(!timelinePage.update([1, 2, 3, 4], sameLocation: true))
        precondition(timelinePage.update([1, 4, 5, 6], sameLocation: true))
        precondition(!timelinePage.update([1, 4, 5, 6], sameLocation: true))
        precondition(!timelinePage.update([7, 8], sameLocation: false))
        precondition(timelinePage.update([], sameLocation: true))
        precondition(!timelinePage.update(nil, sameLocation: true))
        precondition(!timelinePage.update([4], sameLocation: true))
        let now = Date()
        func entry(_ id: Int32, _ time: Int32, peer: Int64 = 10, space: Int32 = 0, removed: Bool = true, once: Bool = false) -> AvaRecord {
            let item = AvaAttachment(resource: "clip", name: "voice.ogg", kind: "Голосовое", bytes: 42, duration: 74)
            return AvaRecord(key: AvaMessageKey(peer: peer, namespace: space, number: id), chat: "Чат", sender: "Юлия",
                             sentAt: time, group: nil, viewOnce: once,
                             versions: [AvaRevision(text: "Подпись", editedAt: time, attachments: [item])],
                             removedAt: removed ? now : nil, capturedAt: now, incoming: true, authorId: 10, originalStableId: UInt32(id + 100))
        }
        let rows = [entry(1, 100), entry(2, 101), entry(3, 101), entry(4, 101, peer: 11), entry(5, 101, space: 3),
                    entry(6, 102, removed: false), entry(7, 103, once: true), entry(8, 104), entry(9, 105)]
        func visible(_ lower: AvaTimeline.Position?, _ upper: AvaTimeline.Position?, live: Set<Int32> = []) -> [Int32] {
            AvaTimeline.page(rows, peer: 10, namespace: 0, live: live, lower: lower, upper: upper).map(\.key.number)
        }
        precondition(visible(nil, nil) == [1,2,3,8,9])
        precondition(visible(.init(101,3), .init(104,8)) == [3,8])
        precondition(visible(.init(101,2), nil, live: [2,8]) == [3,9])
        precondition(visible(nil, .init(101,2), live: [1]) == [2])
        precondition(visible(.init(104,9), .init(105,8)).isEmpty)
        precondition(rows[0].latest.attachments[0].durationText == "1:14")
        var options = try JSONDecoder().decode(AvaArchiveOptions.self, from: JSONEncoder().encode(AvaArchiveOptions()))
        precondition(options.showDeleted)
        options.inlineDeleted = false
        precondition(!options.showDeleted && options.enabled)
        let data = try JSONEncoder().encode(rows[0])
        let restored = try JSONDecoder().decode(AvaRecord.self, from: data)
        precondition(restored == rows[0] && restored.originalStableId == 101)
        var legacy = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        legacy.removeValue(forKey: "originalStableId")
        let older = try JSONDecoder().decode(AvaRecord.self, from: JSONSerialization.data(withJSONObject: legacy))
        precondition(older.originalStableId == nil && older.key == rows[0].key)
        print("PASS • timeline bounds, duplicate suppression, private media exclusion, duration and persisted direction")
    }

    static func ringback() {
        for mask in 0 ..< 32 {
            let play = AvaRingback.shouldPlay(outgoing: mask & 1 != 0, dialed: mask & 2 != 0,
                audioActive: mask & 4 != 0, connected: mask & 8 != 0, ending: mask & 16 != 0)
            precondition(play == (mask == 7))
        }
        let wave = AvaRingback.makeWave()
        let frames = 54_400
        precondition(wave.count == 44 + 2 * frames)
        precondition(wave.prefix(4) == Data("RIFF".utf8))
        precondition(wave[8 ..< 16] == Data("WAVEfmt ".utf8))
        precondition(wave[36 ..< 40] == Data("data".utf8))
        let two = AvaRingback.makeWave(cycles: 2)
        precondition(two.dropFirst(44) == wave.dropFirst(44) + wave.dropFirst(44))
        var peaks = [0, 0]
        for frame in 0 ..< frames {
            let offset = 44 + 2 * frame
            let sample = abs(Int(Int16(bitPattern: UInt16(wave[offset]) | UInt16(wave[offset + 1]) << 8)))
            let pulse = frame < 5_120 ? 0 : (7_680 ..< 16_000).contains(frame) ? 1 : -1
            if pulse < 0 { precondition(sample == 0) }
            else { peaks[pulse] = max(peaks[pulse], sample) }
            if [0, 5_119, 7_680, 15_999].contains(frame) { precondition(sample == 0) }
        }
        precondition(peaks.allSatisfy { (5_500 ... 5_900).contains($0) })
        print("PASS • outgoing progress only, 32 audio states, two soft pulses and seamless silent loop")
    }

    static func serverMigration() throws {
        for raw in ["calls.new.example", " HTTPS://CALLS.New.Example/ ", "calls.new.example.:443/", "calls.new.example."] {
            precondition(AvaWire.normalizedHost(raw) == "calls.new.example")
        }
        for bad in ["http://calls.new.example", "https://u@calls.new.example", "https://calls.new.example/path",
                    "calls.new.example/#invite=secret", "calls.new.example?debug", "host:80", "host.test:444",
                    "127.0.0.1", "localhost", "[::1]", "a..test", "xn--.net", "myhost.tеst", "a.23",
                    "a.test\nx.org", "a.test//", "a.test\\@evil.net", String(repeating: "a", count: 64) + ".test"] {
            precondition(AvaWire.normalizedHost(bad) == nil)
        }
        let current = AvaWire.host
        let host = "voice2.example.org"
        let oldRelays = AvaWire.allowedRelays
        let prior = UserDefaults.standard.object(forKey: "AvaGram.AvaCall.server.v1")
        defer {
            if let prior { UserDefaults.standard.set(prior, forKey: "AvaGram.AvaCall.server.v1") }
            else { UserDefaults.standard.removeObject(forKey: "AvaGram.AvaCall.server.v1") }
        }
        var device = AvaWire.Device(id: "qa-move")
        let peer = try AvaWire.Device(id: "qa-partner").contact
        device.contacts["1/2"] = peer
        let legacy = try JSONEncoder().encode(device)
        var restored = try JSONDecoder().decode(AvaWire.Device.self, from: legacy)
        precondition(restored.serverHost == nil)
        let previousLink = peer.link
        AvaWire.selectHost("https://invalid/path")
        precondition(AvaWire.host == current)
        AvaWire.selectHost(host)
        restored.serverHost = host
        let copy = try JSONDecoder().decode(AvaWire.Device.self, from: JSONEncoder().encode(restored))
        precondition(copy.serverHost == host && copy.contacts == device.contacts && copy.secret == device.secret && copy.token == device.token)
        precondition(AvaWire.host == host && AvaWire.base == "https://" + host)
        precondition(AvaWire.enroll.absoluteString == "https://" + host + "/v1/enroll")
        precondition(AvaWire.signaling.absoluteString == "wss://" + host + "/v1/calls")
        precondition(AvaWire.Contact(link: previousLink) == nil && AvaWire.Contact(link: peer.link) == peer)
        precondition(peer.link.hasPrefix(AvaWire.base + "/#contact="))
        precondition(AvaWire.allowedRelays.isDisjoint(with: oldRelays))
        precondition(AvaWire.Relay(urls: Array(AvaWire.allowedRelays), username: "qa", credential: "qa").valid)
        precondition(!AvaWire.Relay(urls: Array(oldRelays), username: "qa", credential: "qa").valid)
        let key = Curve25519.Signing.PrivateKey()
        let pin = key.publicKey.rawRepresentation
        let nonce = AvaWire.challenge()
        let signature = try key.signature(for: Data("AvaCall/server/1\n\(host)\n\(nonce)".utf8)).avaBase64
        let proof = AvaWire.Packet(kind: "server", id: nonce, peer: host, signature: signature)
        precondition(AvaWire.verifiedServer(proof, nonce: nonce, host: host, key: pin))
        precondition(!AvaWire.verifiedServer(proof, nonce: nonce, host: host, key: nil))
        precondition(!AvaWire.verifiedServer(proof, nonce: nonce, host: current, key: pin))
        precondition(!AvaWire.verifiedServer(proof, nonce: AvaWire.challenge(), host: host, key: pin))
        precondition(!AvaWire.verifiedServer(proof, nonce: nonce, host: host, key: Data(repeating: 3, count: 32)))
        print("PASS • domain validation, key and contact continuity, signed server, HTTPS, WSS, links and both relays")
    }

    static func wire() throws {
        let a = AvaWire.Device(id: "qa-a"), b = AvaWire.Device(id: "qa-b")
        let alice = try a.contact, bob = try b.contact
        precondition(AvaWire.Contact(link: " \(alice.link)\n") == alice)
        precondition(AvaWire.Contact(link: alice.link + "!") == nil)
        precondition(AvaWire.Contact(link: alice.link.replacingOccurrences(of: "#contact=", with: "#invite=")) == nil)
        precondition(AvaWire.Contact(link: alice.link.replacingOccurrences(of: AvaWire.base, with: "https://example.net")) == nil)
        let id = UUID().uuidString.lowercased()
        var offer = try a.packet(kind: "offer", call: id, peer: bob, video: true, sdp: "v=0\r\na=fingerprint:sha-256 TEST\r\n")
        offer.peer = alice.id
        offer.key = alice.key
        let fromServer = try JSONDecoder().decode(AvaWire.Packet.self, from: JSONEncoder().encode(offer))
        precondition(b.check(fromServer, kind: "offer", peer: alice))
        offer.video = false
        precondition(!b.check(offer, kind: "offer", peer: alice))
        offer.video = true
        offer.sdp = "changed"
        precondition(!b.check(offer, kind: "offer", peer: alice))
        let match = try a.verification(call: id, peer: bob) == b.verification(call: id, peer: alice)
        precondition(match)
        let other = try a.verification(call: UUID().uuidString, peer: bob) != b.verification(call: id, peer: alice)
        precondition(other)
        let relay = AvaWire.Relay(urls: ["turn:example.org:3478"], username: "test", credential: "test")
        precondition(!relay.valid)
    }
}
