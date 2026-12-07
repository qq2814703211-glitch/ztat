// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

/// The one-line confirmations shown after a capture whose preview is off.
///
/// The screenshot settings default to no preview and no automatic copy, so a
/// completed shot used to leave no trace at all and a missed shortcut looked
/// identical to a success. These strings give the quiet path a short HUD
/// instead. They are kept out of `ScreenshotFeatureStrings` on purpose: that
/// table carries sixteen languages and adding fields there would mean editing
/// every one of them for four words.
enum ScreenshotCaptureConfirmation {
    static func copied(for language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "已复制到剪贴板"
        case .zhTW, .zhHK: return "已複製到剪貼簿"
        default: return "Copied to clipboard"
        }
    }

    static func saved(for language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "已保存"
        case .zhTW, .zhHK: return "已儲存"
        default: return "Saved"
        }
    }

    static func savedAndCopied(for language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "已保存并复制"
        case .zhTW, .zhHK: return "已儲存並複製"
        default: return "Saved and copied"
        }
    }

    static func taken(for language: AppLanguage) -> String {
        switch language {
        case .zhHans: return "已截图"
        case .zhTW, .zhHK: return "已截圖"
        default: return "Screenshot taken"
        }
    }
}
