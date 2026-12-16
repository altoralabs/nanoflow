import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import NanoFlowCore

private final class EventTapResources: @unchecked Sendable {
    var eventTap: CFMachPort?
    var runLoopSource: CFRunLoopSource?

    func invalidate() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
    }

    deinit {
        invalidate()
    }
}

private struct TapEventSnapshot: Sendable {
    let typeRawValue: UInt32
    let keyCode: CGKeyCode
    let flagsRawValue: UInt64
    let isAutorepeat: Bool
}

private func hotkeyEventTapCallback(
    proxy _: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }

    let snapshot = TapEventSnapshot(
        typeRawValue: type.rawValue,
        keyCode: CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)),
        flagsRawValue: event.flags.rawValue,
        isAutorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    )
    let pointerBits = UInt(bitPattern: userInfo)

    MainActor.assumeIsolated {
        guard let rawPointer = UnsafeMutableRawPointer(bitPattern: pointerBits) else { return }
        let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(rawPointer).takeUnretainedValue()
        monitor.handleTapEvent(snapshot)
    }

    return Unmanaged.passUnretained(event)
}

@MainActor
public final class HotkeyMonitor {
    private static let rightOptionKeyCode: CGKeyCode = CGKeyCode(kVK_RightOption) // 61
    private static let escapeKeyCode: CGKeyCode = CGKeyCode(kVK_Escape)           // 53

    // Device-dependent Option modifier bits in CGEventFlags.rawValue
    private static let deviceLeftAltMask: UInt64 = 0x00000020   // NX_DEVICELALTKEYMASK
    private static let deviceRightAltMask: UInt64 = 0x00000040  // NX_DEVICERALTKEYMASK

    public var onAction: ((HotkeyAction) -> Void)?
    public private(set) var isRunning: Bool = false

    private let config: HotkeyConfig
    private var stateMachine: HotkeyStateMachine
    private let tapResources = EventTapResources()
    private var rightOptionIsDown: Bool = false
    private var doubleTapTimerTask: Task<Void, Never>?

    public init(config: HotkeyConfig = .default) {
        self.config = config
        self.stateMachine = HotkeyStateMachine(config: config)
    }

    @discardableResult
    public func start() -> Bool {
        if isRunning {
            return true
        }

        let eventMask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: hotkeyEventTapCallback,
            userInfo: userInfo
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }

        tapResources.eventTap = tap
        tapResources.runLoopSource = source

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        isRunning = true
        return true
    }

    public func stop() {
        cancelDoubleTapTimer()
        tapResources.invalidate()
        rightOptionIsDown = false
        isRunning = false
    }

    public func resetState() {
        cancelDoubleTapTimer()
        rightOptionIsDown = false
        stateMachine.reset()
    }

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        guard prompt else {
            return AXIsProcessTrusted()
        }
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    fileprivate func handleTapEvent(_ snapshot: TapEventSnapshot) {
        guard let type = CGEventType(rawValue: snapshot.typeRawValue) else { return }

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = tapResources.eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        let now = ProcessInfo.processInfo.systemUptime

        switch type {
        case .flagsChanged:
            handleFlagsChanged(snapshot, at: now)
        case .keyDown:
            handleKeyDown(snapshot, at: now)
        default:
            break
        }
    }

    private func handleFlagsChanged(_ snapshot: TapEventSnapshot, at now: TimeInterval) {
        if snapshot.keyCode == Self.rightOptionKeyCode {
            let rawFlags = snapshot.flagsRawValue
            let hasRightAltBit = (rawFlags & Self.deviceRightAltMask) != 0
            let hasLeftAltBit = (rawFlags & Self.deviceLeftAltMask) != 0

            let isRightOptionDown: Bool = if hasRightAltBit || hasLeftAltBit {
                hasRightAltBit
            } else {
                CGEventFlags(rawValue: rawFlags).contains(.maskAlternate)
            }

            guard isRightOptionDown != rightOptionIsDown else {
                return
            }

            rightOptionIsDown = isRightOptionDown
            if isRightOptionDown {
                process(.rightOptionDown(at: now))
            } else {
                process(.rightOptionUp(at: now))
            }
        } else if rightOptionIsDown {
            process(.otherKeyPressed(at: now))
        }
    }

    private func handleKeyDown(_ snapshot: TapEventSnapshot, at now: TimeInterval) {
        guard !snapshot.isAutorepeat else {
            return
        }

        if snapshot.keyCode == Self.escapeKeyCode {
            process(.escapePressed(at: now))
        } else {
            process(.otherKeyPressed(at: now))
        }
    }

    private func process(_ event: HotkeyEvent) {
        let previousState = stateMachine.state
        let actions = stateMachine.handle(event)

        if case .awaitingSecondTap = stateMachine.state {
            if stateMachine.state != previousState || doubleTapTimerTask == nil {
                scheduleDoubleTapTimer()
            }
        } else {
            cancelDoubleTapTimer()
        }

        for action in actions {
            onAction?(action)
        }
    }

    private func scheduleDoubleTapTimer() {
        cancelDoubleTapTimer()
        let delay = config.doubleTapWindow + 0.02
        doubleTapTimerTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.doubleTapTimerTask = nil
            let now = ProcessInfo.processInfo.systemUptime
            self.process(.timerFired(at: now))
        }
    }

    private func cancelDoubleTapTimer() {
        doubleTapTimerTask?.cancel()
        doubleTapTimerTask = nil
    }
}
