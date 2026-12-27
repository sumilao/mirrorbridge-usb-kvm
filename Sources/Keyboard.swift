import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem

/// Converts local physical key events into USB HID boot keyboard reports.
/// The target computer handles its own layout, input method and key repeat.
struct Keyboard {
    var swapCommandControl = false
    private var modifiers: UInt8 = 0
    private var held: [UInt8] = []
    private var capsLock: Bool?

    /// Send this report on loss of focus or whenever control ends.
    @discardableResult
    mutating func reset() -> [UInt8] {
        modifiers = 0
        held.removeAll()
        capsLock = nil
        return report
    }

    // A modifier held before entry may have no local flagsChanged event.
    // Preserve normal held keys and never toggle Caps Lock from a pointer event.
    mutating func syncModifiers(_ flags: NSEvent.ModifierFlags) -> [UInt8]? {
        let next = Self.readModifiers(flags, changed: nil, previous: modifiers)
        guard next != modifiers else { return nil }
        modifiers = next
        return report
    }

    mutating func handle(_ event: NSEvent) -> [[UInt8]] {
        guard [.keyDown, .keyUp, .flagsChanged].contains(event.type) else { return [] }
        if event.type == .keyDown && event.isARepeat { return [] }

        let previous = report
        let code = Int(event.keyCode)
        let flags = event.modifierFlags
        let caps = flags.contains(.capsLock)
        let toggleCaps = event.type == .flagsChanged && code == kVK_CapsLock && capsLock != caps
        capsLock = caps
        modifiers = Self.readModifiers(flags, changed: event.type == .flagsChanged ? code : nil,
                                       previous: modifiers)
        if toggleCaps && held.count < 6 {
            // macOS exposes a latched flag. Each change is one momentary USB press.
            held.append(0x39)
            let press = report
            held.removeLast()
            return [press, report]
        }
        if let usage = Self.usages[code] {
            if event.type == .keyDown && !held.contains(usage) { held.append(usage) }
            if event.type == .keyUp { held.removeAll { $0 == usage } }
        }
        let current = report
        return previous == current ? [] : [current]
    }

    private var report: [UInt8] {
        var bits = modifiers
        if swapCommandControl {
            // Swap Control and GUI within both the left and right nibbles.
            bits = (bits & 0x66) | ((bits & 0x11) << 3) | ((bits & 0x88) >> 3)
        }
        // HID ErrorRollOver. Retain all keys so the next release restores the chord.
        if held.count > 6 { return [bits, 0, 1, 1, 1, 1, 1, 1] }
        return [bits, 0] + held + Array(repeating: 0, count: 6 - held.count)
    }

    private static func readModifiers(_ flags: NSEvent.ModifierFlags, changed: Int?,
                                      previous: UInt8) -> UInt8 {
        var result: UInt8 = 0
        func add(_ flag: NSEvent.ModifierFlags, _ left: Int32, _ right: Int32,
                 _ leftCode: Int, _ rightCode: Int, _ bit: UInt8) {
            guard flags.contains(flag) else { return }
            let sides = flags.rawValue & UInt(left | right)
            if sides != 0 {
                if sides & UInt(left) != 0 { result |= bit }
                if sides & UInt(right) != 0 { result |= bit << 4 }
                return
            }
            // Some event sources supply aggregate flags only. Track each side
            // until the aggregate clears and default to left on initial focus.
            var old = previous & (bit | (bit << 4))
            if changed == leftCode { old ^= bit }
            if changed == rightCode { old ^= bit << 4 }
            result |= old == 0 ? bit : old
        }
        add(.control, NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK, kVK_Control, kVK_RightControl, 1)
        add(.shift, NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK, kVK_Shift, kVK_RightShift, 2)
        add(.option, NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK, kVK_Option, kVK_RightOption, 4)
        add(.command, NX_DEVICELCMDKEYMASK, NX_DEVICERCMDKEYMASK, kVK_Command, kVK_RightCommand, 8)
        return result
    }

    // macOS virtual key codes, grouped in HID usage page 0x07 order.
    private static let usages: [Int: UInt8] = {
        var map: [Int: UInt8] = [:]
        func assign(_ first: UInt8, _ codes: [Int]) {
            for (i, code) in codes.enumerated() { map[code] = first + UInt8(i) }
        }
        assign(0x04, [
            kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G,
            kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N,
            kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U,
            kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X, kVK_ANSI_Y, kVK_ANSI_Z
        ])
        assign(0x1e, [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                      kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9, kVK_ANSI_0])
        assign(0x28, [kVK_Return, kVK_Escape, kVK_Delete, kVK_Tab, kVK_Space, kVK_ANSI_Minus,
                      kVK_ANSI_Equal, kVK_ANSI_LeftBracket, kVK_ANSI_RightBracket, kVK_ANSI_Backslash])
        assign(0x33, [kVK_ANSI_Semicolon, kVK_ANSI_Quote, kVK_ANSI_Grave, kVK_ANSI_Comma,
                      kVK_ANSI_Period, kVK_ANSI_Slash])
        assign(0x3a, [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
                      kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12])
        assign(0x49, [kVK_Help, kVK_Home, kVK_PageUp, kVK_ForwardDelete, kVK_End, kVK_PageDown,
                      kVK_RightArrow, kVK_LeftArrow, kVK_DownArrow, kVK_UpArrow])
        assign(0x53, [
            kVK_ANSI_KeypadClear, kVK_ANSI_KeypadDivide, kVK_ANSI_KeypadMultiply,
            kVK_ANSI_KeypadMinus, kVK_ANSI_KeypadPlus, kVK_ANSI_KeypadEnter,
            kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4,
            kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8,
            kVK_ANSI_Keypad9, kVK_ANSI_Keypad0, kVK_ANSI_KeypadDecimal
        ])
        assign(0x64, [kVK_ISO_Section, kVK_ContextualMenu])
        assign(0x67, [kVK_ANSI_KeypadEquals, kVK_F13, kVK_F14, kVK_F15, kVK_F16,
                      kVK_F17, kVK_F18, kVK_F19, kVK_F20])
        map[kVK_JIS_KeypadComma] = 0x85
        map[kVK_JIS_Underscore] = 0x87
        map[kVK_JIS_Yen] = 0x89
        assign(0x90, [kVK_JIS_Kana, kVK_JIS_Eisu])
        return map
    }()
}
