import Foundation

/// 多语言无痕/隐私浏览窗口检测器。
///
/// 在读取窗口正文与控件值前执行强制拦截，不可被用户白名单或清空黑名单绕过。
/// 检测仅依据浏览器应用标识与窗口标题，不宣称对未暴露标题特征的浏览器百分之百有效。
public enum PrivateBrowsingDetector {
    private static let browserBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.google.Chrome.beta",
        "com.google.Chrome.dev",
        "org.chromium.Chromium",
        "com.brave.Browser",
        "com.brave.Browser.beta",
        "com.brave.Browser.nightly",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.Beta",
        "com.microsoft.edgemac.Dev",
        "com.microsoft.edgemac.Canary",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "app.zen-browser.zen",
        "com.duckduckgo.macos.browser",
        "company.thebrowser.Browser",
        "company.thebrowser.dia",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
        "com.operasoftware.OperaGX",
    ]

    /// 覆盖 30+ 种语言的主流浏览器无痕窗口标题特征（统一转为小写比较）。
    private static let privateTitleIndicators: [String] = [
        // 英文
        "private browsing", "private window", "incognito", "inprivate", "fire window",
        // 简体中文 / 繁体中文
        "无痕", "无痕模式", "无痕窗口", "隐私浏览", "隐私窗口", "隐身模式", "隐身窗口",
        "無痕", "無痕模式", "無痕視窗", "隱私瀏覽", "隱私瀏覽模式", "隱私視窗", "無痕瀏覽",
        // 日语 / 韩语
        "シークレット", "プライベートブラウズ", "プライベートウィンドウ",
        "시크릿", "사생활 보호", "비공개 창",
        // 德语 / 法语 / 西班牙语 / 葡萄牙语 / 意大利语 / 荷兰语
        "privater modus", "privates fenster", "inkognito",
        "navigation privée", "fenêtre privée",
        "navegación privada", "ventana privada", "de incógnito", "incógnito",
        "navegação privada", "janela privada", "anônima", "anónima",
        "navigazione in incognito", "finestra anonima", "navigazione privata",
        "privévenster", "privémodus", "incognitovenster",
        // 俄语 / 乌克兰语 / 波兰语 / 捷克语 / 斯洛伐克语 / 匈牙利语 / 罗马尼亚语 / 保加利亚语
        "инкогнито", "приватное окно", "приватный просмотр",
        "анонімне вікно", "приватне вікно",
        "tryb incognito", "okno prywatne",
        "anonymní okno", "anonymní prohlížení",
        "súkromné okno", "inkognito",
        "privát ablak", "inkognitó",
        "fereastră privată", "navigare privată",
        "поверително", "инкогнито прозорец",
        // 北欧与波罗的海语言
        "privat fönster", "inkognito", "privat surfing",
        "privat vindue", "privat browsing",
        "privat vindu", "inkognitomodus",
        "yksityinen ikkuna", "yksityinen selaus",
        "privaataken", "inkognito", "privātais logs", "privātā pārlūkošana", "privatus langas",
        // 希腊语 / 土耳其语 / 希伯来语 / 阿拉伯语 / 泰语 / 越南语 / 印尼语 / 马来语 / 印地语
        "ιδιωτική περιήγηση", "ανώνυμη περιήγηση",
        "gizli pencere", "gizli gezinti", "özel gezinme",
        "גלישה פרטית", "חלון פרטי", "גלישה בסתר",
        "تصفح خاص", "نافذة خاصة", "وضع التصفح المتخفي",
        "ไม่ระบุตัวตน", "หน้าต่างส่วนตัว",
        "ẩn danh", "cửa sổ riêng tư",
        "samaran", "jendela pribadi", "tetingkap peribadi",
        "गुप्त", "निजी विंडो",
    ]

    public static func isKnownBrowser(bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return browserBundleIDs.contains(bundleID)
    }

    public static func isPrivateBrowserWindow(app: EventStreamApp?, window: EventStreamWindow?) -> Bool {
        guard let title = window?.title, !title.isEmpty else { return false }
        let loweredTitle = title.lowercased()
        let isBrowser = isKnownBrowser(bundleID: app?.bundleIdentifier)
        if !isBrowser {
            // 未登记的第三方浏览器若在窗口标题中显式携带强烈无痕标志仍予以拦截。
            return loweredTitle.contains("private browsing")
                || loweredTitle.contains("inprivate")
                || loweredTitle.contains("incognito")
                || loweredTitle.contains("无痕")
                || loweredTitle.contains("無痕")
                || loweredTitle.contains("隐私浏览")
                || loweredTitle.contains("隱私瀏覽")
        }
        return privateTitleIndicators.contains { loweredTitle.contains($0) }
    }
}
