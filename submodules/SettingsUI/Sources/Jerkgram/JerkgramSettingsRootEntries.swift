import Foundation
import UIKit
import Display
import AccountContext
import TelegramCore
import TelegramPresentationData

public struct JerkgramSettingsRootEntry {
    public let id: Int
    public let page: String
    public let title: String
    public let icon: UIImage?
}

public func jerkgramSettingsIsBotAccount(context: AccountContext, peer: EnginePeer?) -> Bool {
    if case let .user(user) = peer, user.botInfo != nil {
        return true
    }
    return UserDefaults.standard.bool(forKey: "jerkgram.BotAccount.\(context.account.peerId.toInt64())")
}

public func jerkgramSettingsRootEntries(strings: PresentationStrings, isBotAccount: Bool) -> [JerkgramSettingsRootEntry] {
    let strings = strings.jerkgram
    func entry(_ id: Int, _ page: String, _ title: String, _ asset: String, _ color: UInt32) -> JerkgramSettingsRootEntry {
        return JerkgramSettingsRootEntry(id: id, page: page, title: title, icon: renderSettingsIcon(name: asset, backgroundColors: [UIColor(rgb: color)]))
    }
    let label = strings.languageCode.hasPrefix("ru") ? "AvaGram · Дополнения" : "AvaGram · Extras"
    return [entry(0, "root", label, "Chat/Context Menu/ApplyTheme", 0x3564BA)]
}
