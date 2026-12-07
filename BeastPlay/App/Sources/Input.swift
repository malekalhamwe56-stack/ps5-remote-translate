// SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
import GameController

struct PadState {
    var buttons: UInt32 = 0
    var l2: UInt8 = 0
    var r2: UInt8 = 0
    var leftX: Int16 = 0
    var leftY: Int16 = 0
    var rightX: Int16 = 0
    var rightY: Int16 = 0
}

/// Maps Apple's GameController layout to chiaki's button bits.
final class GamepadManager {
    private let onState: (PadState) -> Void
    private let onName: (String?) -> Void
    private var observers: [NSObjectProtocol] = []

    init(onState: @escaping (PadState) -> Void, onName: @escaping (String?) -> Void) {
        self.onState = onState
        self.onName = onName
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            if let controller = note.object as? GCController {
                self?.attach(controller)
            }
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            self?.onState(PadState()) // release everything that was held
            self?.onName(GCController.controllers().first?.vendorName)
        })
    }

    func start() {
        GCController.controllers().forEach(attach)
    }

    private func attach(_ controller: GCController) {
        guard let pad = controller.extendedGamepad else { return }
        // Keep the system from taking the PS and Create buttons.
        pad.buttonHome?.preferredSystemGestureState = .disabled
        pad.buttonOptions?.preferredSystemGestureState = .disabled
        pad.valueChangedHandler = { [weak self] pad, _ in
            self?.onState(Self.state(of: pad))
        }
        onName(controller.vendorName ?? "Controller")
    }

    private static func state(of pad: GCExtendedGamepad) -> PadState {
        var state = PadState()
        func set(_ pressed: Bool, _ bit: Int) {
            if pressed { state.buttons |= UInt32(1) << bit }
        }
        set(pad.buttonA.isPressed, 0)                       // Cross
        set(pad.buttonB.isPressed, 1)                       // Circle
        set(pad.buttonX.isPressed, 2)                       // Square
        set(pad.buttonY.isPressed, 3)                       // Triangle
        set(pad.dpad.left.isPressed, 4)
        set(pad.dpad.right.isPressed, 5)
        set(pad.dpad.up.isPressed, 6)
        set(pad.dpad.down.isPressed, 7)
        set(pad.leftShoulder.isPressed, 8)
        set(pad.rightShoulder.isPressed, 9)
        set(pad.leftThumbstickButton?.isPressed ?? false, 10)
        set(pad.rightThumbstickButton?.isPressed ?? false, 11)
        set(pad.buttonMenu.isPressed, 12)                   // Options
        set(pad.buttonOptions?.isPressed ?? false, 13)      // Create
        var touchpad = false
        if let dualSense = pad as? GCDualSenseGamepad {
            touchpad = dualSense.touchpadButton.isPressed
        } else if let dualShock = pad as? GCDualShockGamepad {
            touchpad = dualShock.touchpadButton.isPressed
        }
        set(touchpad, 14)
        set(pad.buttonHome?.isPressed ?? false, 15)         // PS

        func trigger(_ value: Float) -> UInt8 { UInt8(max(0, min(1, value)) * 255) }
        func axis(_ value: Float) -> Int16 { Int16(max(-1, min(1, value)) * 32767) }
        state.l2 = trigger(pad.leftTrigger.value)
        state.r2 = trigger(pad.rightTrigger.value)
        state.leftX = axis(pad.leftThumbstick.xAxis.value)
        state.leftY = axis(-pad.leftThumbstick.yAxis.value) // PlayStation: down is positive
        state.rightX = axis(pad.rightThumbstick.xAxis.value)
        state.rightY = axis(-pad.rightThumbstick.yAxis.value)
        return state
    }
}
