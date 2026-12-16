import AppKit
import ApplicationServices

@MainActor
enum TextPasteTarget {
    case permissionRequired
    case noTarget
    case field(name: String, isCurrent: () -> Bool, insert: (String) -> Bool)
}

@MainActor
protocol TextPasting {
    func captureTarget() -> TextPasteTarget
}

@MainActor
final class SystemTextPaster: TextPasting {
    func captureTarget() -> TextPasteTarget {
        guard AXIsProcessTrusted() else { return .permissionRequired }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app != .current, app.isActive, !app.isTerminated else { return .noTarget }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.2)
        guard let window = application.element(kAXFocusedWindowAttribute),
              let field = application.element(kAXFocusedUIElementAttribute),
              field.element(kAXWindowAttribute) == window else { return .noTarget }
        AXUIElementSetMessagingTimeout(field, 0.2)
        var writable = DarwinBoolean(false)
        guard field.attribute(kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &writable) == .success,
              writable.boolValue,
              let value = field.attribute(kAXValueAttribute) as? String,
              let selection = field.selection,
              let range = Range(selection, in: value) else { return .noTarget }

        return .field(name: app.localizedName ?? app.bundleIdentifier ?? "app", isCurrent: {
            guard AXIsProcessTrusted(), !app.isTerminated, app.isActive,
                  NSWorkspace.shared.frontmostApplication == app,
                  application.element(kAXFocusedWindowAttribute) == window,
                  application.element(kAXFocusedUIElementAttribute) == field,
                  field.element(kAXWindowAttribute) == window,
                  let current = field.attribute(kAXValueAttribute) as? String,
                  current.utf16.elementsEqual(value.utf16) else { return false }
            return field.selection == selection
        }, insert: { text in
            // Address only the original field, never whatever happens to receive a key event.
            guard AXUIElementSetAttributeValue(
                field, kAXSelectedTextAttribute as CFString, text as CFString
            ) == .success, let updated = field.attribute(kAXValueAttribute) as? String else { return false }
            let expected = value.replacingCharacters(in: range, with: text)
            return !updated.utf16.elementsEqual(value.utf16) && updated.utf16.elementsEqual(expected.utf16)
        })
    }
}

private extension AXUIElement {
    func attribute(_ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &result) == .success else { return nil }
        return result
    }

    func element(_ name: String) -> AXUIElement? {
        guard let value = attribute(name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    var selection: NSRange? {
        guard let value = attribute(kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0,
              range.length <= Int.max - range.location else { return nil }
        return NSRange(location: range.location, length: range.length)
    }
}
