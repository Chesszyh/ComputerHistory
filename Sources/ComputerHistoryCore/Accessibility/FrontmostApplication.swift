import Foundation
import AppKit
import ApplicationServices
import Carbon

// 跨采样保留不可变的 AX 代理引用；重读时对象指针会变化，需按 CFEqual 比较。
struct AXElementReference: @unchecked Sendable, Equatable {
    let element: AXUIElement

    func matches(_ element: AXUIElement) -> Bool { CFEqual(self.element, element) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.matches(rhs.element) }
}

struct ObservedWindow: Sendable {
    var details: EventStreamWindow
    var reference: AXElementReference? = nil

    var hasIdentity: Bool { details.windowID != nil || reference != nil }

    func matches(_ other: Self?) -> Bool {
        guard let other, details.url == other.details.url else { return false }
        if let number = details.windowID, let otherNumber = other.details.windowID {
            return number == otherNumber
        }
        guard let reference, let otherReference = other.reference else { return false }
        return reference.matches(otherReference.element)
    }

    func owns(_ element: AXUIElement, access: AccessibilityRead) -> Bool {
        if reference?.matches(element) == true { return true }
        guard let number = details.windowID else { return false }
        return FrontmostApplication.windowID(of: element, access: access) == number
    }
}

/// 前台应用与窗口信息。
///
/// 采集器只关心"哪个应用、哪个窗口"，因此这里把 `NSWorkspace` 与 `CGWindowList`
/// 的细节收敛成 `EventStreamApp` / `EventStreamWindow`。
public enum FrontmostApplication {

    /// 当前前台应用。无法确定时返回 nil（调用方据此跳过该事件）。
    public static func current() -> EventStreamApp? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return EventStreamApp(
            name: app.localizedName,
            secureInput: secureInputState(),
            processIdentifier: app.processIdentifier,
            bundleIdentifier: app.bundleIdentifier
        )
    }

    /// 前台窗口。
    ///
    /// 窗口标题来自 AX（`kAXTitleAttribute`），URL 仅对浏览器类应用有意义——
    /// 官方也是取浏览器窗口的地址栏值，故此处同样优先读 AX 的 `kAXURLAttribute`，
    /// 读不到时退回 `kAXDocumentAttribute`。
    public static func frontWindow(for app: EventStreamApp?) -> EventStreamWindow? {
        guard let app else { return nil }
        // processIdentifier 为 nil 时无从查询。
        return window(pid: app.processIdentifier)
    }

    public static func window(pid: Int32?) -> EventStreamWindow? {
        observedWindow(pid: pid, access: .init())?.details
    }

    static func observedWindow(pid: Int32?, access: AccessibilityRead) -> ObservedWindow? {
        guard let pid, access.canRead else { return nil }
        guard let win = focusedWindow(pid: pid, access: access) else { return nil }
        let title = AXTreeReader.copyString(win, kAXTitleAttribute, access: access)
        let url = windowURL(of: win, access: access)
        let id = windowID(of: win, pid: pid, title: title ?? "", access: access)
        guard access.canRead else { return nil }
        return ObservedWindow(details: .init(title: title ?? "", url: url, windowID: id),
                              reference: .init(element: win))
    }

    static func focusedWindowMatches(_ app: EventStreamApp, window: ObservedWindow, access: AccessibilityRead) -> Bool {
        guard let pid = app.processIdentifier else { return false }
        return focusedWindowMatches(window, access: access,
            readWindow: { focusedWindow(pid: pid, access: access) },
            readURL: { windowURL(of: $0, access: access) })
    }

    static func focusedWindowMatches(_ window: ObservedWindow, access: AccessibilityRead,
                                     readWindow: () -> AXUIElement?, readURL: (AXUIElement) -> String?) -> Bool {
        guard access.canRead, let focused = readWindow(), window.owns(focused, access: access),
              access.canRead else { return false }
        return readURL(focused) == window.details.url && access.canRead
    }

    private static func focusedWindow(pid: Int32, access: AccessibilityRead) -> AXUIElement? {
        AXTreeReader.copyElement(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute, access: access)
    }

    private static func windowURL(of window: AXUIElement, access: AccessibilityRead) -> String? {
        AXTreeReader.copyString(window, kAXURLAttribute, access: access)
            ?? AXTreeReader.copyString(window, kAXDocumentAttribute, access: access)
    }

    /// 聚焦的 UI 元素，用于键盘事件的 `target`。
    public static func focusedElement() -> EventStreamAXElement? {
        let access = AccessibilityRead()
        guard let pid = current()?.processIdentifier,
              let element = AXTreeReader.focusedElement(ofApplication: pid, access: access) else { return nil }
        let target = self.element(attributes: .init(element, access: access))
        return access.canRead ? target : nil
    }

    static func focusedElement(for app: EventStreamApp?, window: ObservedWindow?,
                               access: AccessibilityRead) -> EventStreamAXElement? {
        guard let pid = app?.processIdentifier, let window,
              let el = AXTreeReader.focusedElement(ofApplication: pid, within: window, access: access) else { return nil }
        let target = element(attributes: .init(el, access: access))
        return access.canRead ? target : nil
    }

    static func focusedSelection(for app: EventStreamApp?, window: ObservedWindow?,
                                 access: AccessibilityRead) -> EventStreamSelection? {
        guard let pid = app?.processIdentifier, let window,
              let el = AXTreeReader.focusedElement(ofApplication: pid, within: window, access: access) else {
            return nil
        }
        let attributes = AXTreeReader.Attributes(el, access: access)
        guard !attributes.isSecure, access.canRead else { return nil }
        var range: EventStreamTextRange?
        if let raw = AXTreeReader.copyValue(el, kAXSelectedTextRangeAttribute, access: access),
           let axValue = AXTreeReader.asAXValue(raw) {
            var cfRange = CFRange()
            if AXValueGetValue(axValue, .cfRange, &cfRange),
               cfRange.location != kCFNotFound,
               cfRange.location >= 0,
               cfRange.length >= 0 {
                range = EventStreamTextRange(location: cfRange.location, length: cfRange.length)
            }
        }
        let rawText = AXTreeReader.copyString(el, kAXSelectedTextAttribute, access: access)
        guard access.canRead else { return nil }
        // 按完整 Character 截断，避免破坏 UTF-8 多字节或代理对组合字符。
        let truncated = rawText.map { String($0.prefix(1000)) }.flatMap { $0.isEmpty ? nil : $0 }
        let hasLength = (range?.length ?? 0) > 0
        guard hasLength || truncated != nil else { return nil }
        let target = element(attributes: attributes)
        guard access.canRead else { return nil }
        return EventStreamSelection(target: target, selectedText: truncated, selectedRange: range)
    }

    static func clickedElement(at point: CGPoint, for app: EventStreamApp?, window: ObservedWindow?,
                               access: AccessibilityRead) -> EventStreamAXElement? {
        clickedElement(at: point, for: app, window: window, access: access,
                       hitTest: AXUIElementCopyElementAtPosition,
                       readElement: AXTreeReader.copyElement, readURL: windowURL,
                       readTarget: { element(attributes: .init($0, access: $1)) })
    }

    static func clickedElement(at point: CGPoint, for app: EventStreamApp?, window: ObservedWindow?,
                               access: AccessibilityRead,
                               hitTest: (AXUIElement, Float, Float, UnsafeMutablePointer<AXUIElement?>) -> AXError,
                               readElement: (AXUIElement, String, AccessibilityRead) -> AXUIElement?,
                               readURL: (AXUIElement, AccessibilityRead) -> String?,
                               readTarget: (AXUIElement, AccessibilityRead) -> EventStreamAXElement)
        -> EventStreamAXElement? {
        guard let pid = app?.processIdentifier, let window, window.hasIdentity else { return nil }
        var hit: AXUIElement?
        let result = access.perform {
            hitTest(AXUIElementCreateApplication(pid), Float(point.x), Float(point.y), &hit)
        }
        guard result == .success, let hit else { return nil }
        var hitPID: pid_t = 0
        guard access.perform({ AXUIElementGetPid(hit, &hitPID) }) == .success, hitPID == pid,
              let hitWindow = readElement(hit, kAXWindowAttribute, access),
              window.owns(hitWindow, access: access) else { return nil }
        // 观测策略已在读取目标控件值前按该窗口地址做过校验，此处确认命中窗口地址一致。
        guard readURL(hitWindow, access) == window.details.url, access.canRead else { return nil }
        let target = readTarget(hit, access)
        return access.canRead ? target : nil
    }

    /// 聚焦元素当前的可编辑文本。
    ///
    /// 只读值**不**读选中文本：`kAXValueAttribute` 反映控件内容，
    /// 而输入法提交的结果会写进它，这正是 `keyboard.text` 要记的东西。
    /// 元素不可编辑或读不到时返回 nil，由跟踪器据此切块。
    public static func focusedElementValue() -> String? {
        let access = AccessibilityRead()
        guard let pid = current()?.processIdentifier,
              let el = AXTreeReader.focusedElement(ofApplication: pid, access: access) else { return nil }
        let value = AXTreeReader.Attributes(el, access: access).value
        return access.canRead ? value : nil
    }

    /// 聚焦元素的文本与光标位置。
    ///
    /// 光标位置取 `kAXSelectedTextRangeAttribute` 的 `location`，与 AX 的
    /// UTF-16 `CFRange` 一致。只用增量切分——控件全值不能直接当输入。
    public static func focusedElementObservation() -> TextInputTracker.Observation {
        focusedElementObservation(for: current())
    }

    public static func focusedElementObservation(for app: EventStreamApp?) -> TextInputTracker.Observation {
        let access = AccessibilityRead()
        guard let pid = app?.processIdentifier,
              let element = AXTreeReader.focusedElement(ofApplication: pid, access: access) else {
            return .init(value: nil, caret: nil)
        }
        return focusedTextSnapshot(of: element, attributes: .init(element, access: access), access: access).0
    }

    static func focusedTextSnapshot(for app: EventStreamApp?, window: ObservedWindow?, access: AccessibilityRead)
        -> (TextInputTracker.Observation, EventStreamAXElement?) {
        guard let pid = app?.processIdentifier, let window,
              let el = AXTreeReader.focusedElement(ofApplication: pid, within: window, access: access) else {
            return (.init(value: nil, caret: nil), nil)
        }
        return focusedTextSnapshot(of: el, attributes: .init(el, access: access), access: access)
    }

    static func focusedTextSnapshot(of el: AXUIElement, attributes: AXTreeReader.Attributes,
                                    access: AccessibilityRead = .init())
        -> (TextInputTracker.Observation, EventStreamAXElement?) {
        guard !attributes.isSecure, access.canRead else {
            return (.init(value: nil, caret: nil, subrole: attributes.subrole), nil)
        }
        let role = attributes.readString(kAXRoleAttribute)
        let subrole = attributes.subrole
        let placeholder = attributes.readString(kAXPlaceholderValueAttribute)
        guard access.canRead else { return (.init(value: nil, caret: nil), nil) }
        var settable = DarwinBoolean(false)
        let settableResult = access.perform { AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable) }
        var selection: CFRange?
        if let raw = AXTreeReader.copyValue(el, kAXSelectedTextRangeAttribute, access: access),
           let axValue = AXTreeReader.asAXValue(raw) {
            var range = CFRange()
            if AXValueGetValue(axValue, .cfRange, &range) { selection = range }
        }
        let textRole = role == kAXTextAreaRole as String || role == kAXTextFieldRole as String
            || role == kAXComboBoxRole as String
        // 某些网页编辑器不暴露可设置性；已知非文本角色不作为编辑缓冲。
        let knownNonText = ["AXButton", "AXStaticText", "AXLink", "AXMenuItem", "AXImage"].contains(role ?? "")
        let editable = !knownNonText && (textRole || settableResult == .success && settable.boolValue
            || selection != nil)
        let value = editable ? attributes.value : nil
        guard access.canRead else { return (.init(value: nil, caret: nil), nil) }
        var marked: Bool?
        var markedValue: CFTypeRef?
        let markedResult = access.perform {
            AXUIElementCopyAttributeValue(el, "AXTextInputMarkedTextMarkerRange" as CFString, &markedValue)
        }
        if markedResult == .success { marked = markedValue != nil }
        else if markedResult == .noValue { marked = false }
        if marked == nil,
           let raw = AXTreeReader.copyValue(el, "AXMarkedTextRange", access: access),
           let axValue = AXTreeReader.asAXValue(raw) {
            var range = CFRange()
            if AXValueGetValue(axValue, .cfRange, &range) {
                marked = range.location != kCFNotFound && range.length > 0
            }
        }
        var observation = TextInputTracker.Observation(
            value: value, caret: selection?.location,
            isEditableBuffer: value.map(AXTreeReader.isEditableBuffer) ?? false,
            focusIdentity: Int(truncatingIfNeeded: CFHash(el)),
            role: role, subrole: subrole,
            valueSettable: settableResult == .success ? settable.boolValue : nil,
            placeholder: placeholder, selectionLength: selection?.length, hasMarkedText: marked)
        observation.focusReference = .init(element: el)
        let target: EventStreamAXElement? = observation.isEditableBuffer ? .init(
            role: role, subrole: subrole,
            title: attributes.readString(kAXTitleAttribute),
            description: attributes.readString(kAXDescriptionAttribute),
            value: value, placeholder: placeholder,
            identifier: attributes.readString(kAXIdentifierAttribute)) : nil
        return access.canRead ? (observation, target) : (.init(value: nil, caret: nil), nil)
    }

    /// 把 AXUIElement 转成落盘的 `target`/`element` 结构。
    public static func element(_ el: AXUIElement) -> EventStreamAXElement {
        let access = AccessibilityRead()
        let target = element(attributes: .init(el, access: access))
        return access.canRead ? target : EventStreamAXElement()
    }

    static func element(attributes: AXTreeReader.Attributes) -> EventStreamAXElement {
        let role = attributes.readString(kAXRoleAttribute)
        guard !attributes.isSecure else { return EventStreamAXElement(role: role, subrole: attributes.subrole) }
        return EventStreamAXElement(
            role: role,
            subrole: attributes.subrole,
            title: attributes.readString(kAXTitleAttribute),
            description: attributes.readString(kAXDescriptionAttribute),
            value: attributes.value,
            placeholder: attributes.readString(kAXPlaceholderValueAttribute),
            identifier: attributes.readString(kAXIdentifierAttribute)
        )
    }

    static func windowID(of win: AXUIElement, pid: Int32? = nil, title: String? = nil,
                         access: AccessibilityRead = .init()) -> UInt32? {
        resolveWindowID(access: access, readNumber: {
            AXTreeReader.copyValue(win, "AXWindowNumber", access: access) as? NSNumber
        }, readFrame: {
            windowFrame(.init(element: win), access: access)
        }, readPID: {
            if let pid { return pid }
            var owner: pid_t = 0
            return access.perform { AXUIElementGetPid(win, &owner) } == .success ? owner : nil
        }, readTitle: {
            title ?? AXTreeReader.copyString(win, kAXTitleAttribute, access: access)
        }, candidates: onScreenWindows)
    }

    static func resolveWindowID(access: AccessibilityRead, readNumber: () -> NSNumber?,
                                readFrame: () -> CGRect?, readPID: () -> Int32?,
                                readTitle: () -> String?, candidates: () -> [WindowCandidate]) -> UInt32? {
        guard access.canRead else { return nil }
        if let number = readNumber(), let id = positiveWindowNumber(number), access.canRead { return id }
        guard access.canRead, let frame = readFrame(), WindowCandidate.validFrame(frame), access.canRead,
              let pid = readPID(), access.canRead else { return nil }
        let id = WindowCandidate.match(in: candidates(), pid: pid, frame: frame, title: readTitle)
        return access.canRead ? id : nil
    }

    private static func positiveWindowNumber(_ number: NSNumber) -> UInt32? {
        guard CFGetTypeID(number) != CFBooleanGetTypeID(),
              let id = UInt32(exactly: number.doubleValue), id > 0 else { return nil }
        return id
    }

    private static func onScreenWindows() -> [WindowCandidate] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.compactMap(windowCandidate)
    }

    static func windowCandidate(_ window: [String: Any]) -> WindowCandidate? {
        guard let pid = window[kCGWindowOwnerPID as String] as? Int32,
              let layer = window[kCGWindowLayer as String] as? Int,
              let number = window[kCGWindowNumber as String] as? NSNumber,
              let id = positiveWindowNumber(number),
              let bounds = window[kCGWindowBounds as String] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              WindowCandidate.validFrame(frame) else { return nil }
        return WindowCandidate(id: id, pid: pid, layer: layer, frame: frame,
                               title: window[kCGWindowName as String] as? String)
    }

    static func windowFrame(_ reference: AXElementReference, access: AccessibilityRead) -> CGRect? {
        guard let rawPosition = AXTreeReader.copyValue(reference.element, kAXPositionAttribute, access: access),
              let position = AXTreeReader.asAXValue(rawPosition),
              let rawDimensions = AXTreeReader.copyValue(reference.element, kAXSizeAttribute, access: access),
              let dimensions = AXTreeReader.asAXValue(rawDimensions) else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin),
              AXValueGetValue(dimensions, .cgSize, &size),
              [origin.x, origin.y, size.width, size.height].allSatisfy(\.isFinite),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    public static func secureInputState() -> Bool { IsSecureEventInputEnabled() }
}
