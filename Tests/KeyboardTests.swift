import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem

/// Standalone tests. The synthetic events are never posted to the system.
@main
enum KeyboardTests {
    typealias Flags = NSEvent.ModifierFlags

    static func event(_ type: NSEvent.EventType, _ key: Int, _ flags: Flags = [],
                      repeatKey: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                         isARepeat: repeatKey, keyCode: UInt16(key))!
    }

    static func report(_ flags: UInt8 = 0, _ usages: UInt8...) -> [UInt8] {
        [flags, 0] + usages + Array(repeating: 0, count: 6 - usages.count)
    }

    static func main() {
        var keyboard = Keyboard()
        for (code, usage): (Int, UInt8) in [
            (kVK_ANSI_A, 4), (kVK_ANSI_Z, 0x1d), (kVK_ANSI_0, 0x27), (kVK_Return, 0x28),
            (kVK_Escape, 0x29), (kVK_Delete, 0x2a), (kVK_ANSI_Slash, 0x38), (kVK_F12, 0x45),
            (kVK_ForwardDelete, 0x4c), (kVK_UpArrow, 0x52), (kVK_ANSI_KeypadEnter, 0x58),
            (kVK_ANSI_Keypad0, 0x62), (kVK_F20, 0x6f), (kVK_JIS_Yen, 0x89)
        ] {
            precondition(keyboard.handle(event(.keyDown, code)) == [report(0, usage)])
            precondition(keyboard.handle(event(.keyDown, code)).isEmpty)
            precondition(keyboard.handle(event(.keyDown, code, repeatKey: true)).isEmpty)
            precondition(keyboard.handle(event(.keyUp, code)) == [report()])
            precondition(keyboard.handle(event(.keyUp, code)).isEmpty)
        }
        precondition(keyboard.handle(event(.keyDown, 255)).isEmpty)
        precondition(keyboard.handle(event(.flagsChanged, kVK_Function, .function)).isEmpty)

        let both: Flags = [.shift, Flags(rawValue: UInt(NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK))]
        let right: Flags = [.shift, Flags(rawValue: UInt(NX_DEVICERSHIFTKEYMASK))]
        precondition(keyboard.handle(event(.flagsChanged, kVK_Shift, both)) == [report(0x22)])
        precondition(keyboard.handle(event(.flagsChanged, kVK_Shift, right)) == [report(0x20)])
        precondition(keyboard.handle(event(.keyDown, kVK_ANSI_A, right)) == [report(0x20, 4)])
        precondition(keyboard.handle(event(.flagsChanged, kVK_RightShift)) == [report(0, 4)])
        precondition(keyboard.reset() == report())
        precondition(keyboard.handle(event(.keyUp, kVK_ANSI_A)).isEmpty)

        // Mouse snapshots can supply a missing modifier edge, but must retain
        // the held key, side and mapping, without producing a Caps Lock pulse.
        precondition(keyboard.handle(event(.keyDown, kVK_ANSI_A)) == [report(0, 4)])
        precondition(keyboard.syncModifiers(right) == report(0x20, 4))
        precondition(keyboard.syncModifiers([.shift, .capsLock]) == nil)
        precondition(keyboard.syncModifiers(.capsLock) == report(0, 4))
        precondition(keyboard.handle(event(.flagsChanged, kVK_RightShift)).isEmpty)
        precondition(keyboard.reset() == report())

        // Events with no device-specific masks still preserve both sides.
        precondition(keyboard.handle(event(.flagsChanged, kVK_RightOption, .option)) == [report(0x40)])
        precondition(keyboard.handle(event(.flagsChanged, kVK_Option, .option)) == [report(0x44)])
        precondition(keyboard.handle(event(.flagsChanged, kVK_RightOption, .option)) == [report(4)])
        precondition(keyboard.handle(event(.flagsChanged, kVK_Option)) == [report()])
        precondition(keyboard.handle(event(.keyDown, kVK_ANSI_C, .command)) == [report(8, 6)])
        precondition(keyboard.reset() == report())
        keyboard.swapCommandControl = true
        precondition(keyboard.syncModifiers(.command) == report(1))
        precondition(keyboard.syncModifiers(.command) == nil)
        precondition(keyboard.handle(event(.flagsChanged, kVK_Command)) == [report()])
        precondition(keyboard.handle(event(.keyDown, kVK_ANSI_C, .command)) == [report(1, 6)])
        precondition(keyboard.handle(event(.keyUp, kVK_ANSI_C, .command)) == [report(1)])
        precondition(keyboard.reset() == report())
        let ctrl: Flags = [.control, Flags(rawValue: UInt(NX_DEVICERCTLKEYMASK))]
        precondition(keyboard.handle(event(.flagsChanged, kVK_RightControl, ctrl)) == [report(0x80)])
        precondition(keyboard.reset() == report())

        let pulse = [report(0, 0x39), report()]
        precondition(keyboard.handle(event(.flagsChanged, kVK_CapsLock, .capsLock)) == pulse)
        precondition(keyboard.handle(event(.flagsChanged, kVK_CapsLock, .capsLock)).isEmpty)
        precondition(keyboard.handle(event(.flagsChanged, kVK_CapsLock)) == pulse)

        let keys = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F]
        for code in keys { precondition(keyboard.handle(event(.keyDown, code)).count == 1) }
        let overflow = report(0, 1, 1, 1, 1, 1, 1)
        precondition(keyboard.handle(event(.keyDown, kVK_ANSI_G)) == [overflow])
        let recovered = report(0, 4, 6, 7, 8, 9, 10)
        precondition(keyboard.handle(event(.keyUp, kVK_ANSI_B)) == [recovered])
        precondition(keyboard.reset() == report())
        print("Keyboard tests passed")
    }
}
