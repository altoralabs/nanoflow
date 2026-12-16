import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import NanoFlowCore

private final class EventTapResources: @unchecked Sendable {
    var flagsTap: CFMachPort?
    var flagsSource: CFRunLoopSource?
    var keyDownTap: CFMachPort?
    var keyDownSource: CFRunLoopSource?
    var keyDownEnabled: Bool = false

    func setKeyDownEnabled(_ enabled: Bool) {
        guard let tap = keyDownTap, keyDownEnabled != enabled else { return }
        keyDownEnabled = enabled
        CGEvent.tapEnable(tap: tap, enable: enabled)
    }

    func invalidate() {
        if let tap = keyDownTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            keyDownTap = nil
        }
        if let source = keyDownSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            keyDownSource = nil
        }
        keyDownEnabled = false

        if let tap = flagsTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            flagsTap = nil
        }
        if let source = flagsSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            flagsSource = nil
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
    /// Fired immediately when Right Option is pressed down so models can begin pre-warming
    /// during the brief hold / speech window.
    public var onWakeIntent: (() -> Void)?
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

    /// Starts two `.listenOnly` event taps:
    /// 1. An always-on `.flagsChanged` tap for Right Option (zero wakeups during normal typing).
    /// 2. A `.keyDown` tap kept disabled while idle and toggled on instantaneously only while
    ///    Right Option is down or dictation is active (for chord cancellation & Esc cancel).
    @discardableResult
    public func start() -> Bool {
        if isRunning {
            return true
        }

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let flagsMask: CGEventMask = 1 << CGEventType.flagsChanged.rawValue
        let keyDownMask: CGEventMask = 1 << CGEventType.keyDown.rawValue

        guard let flagsTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: flagsMask,
            callback: hotkeyEventTapCallback,
            userInfo: userInfo
        ), let flagsSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, flagsTap, 0) else {
            return false
        }

        guard let keyDownTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: keyDownMask,
            callback: hotkeyEventTapCallback,
            userInfo: userInfo
        ), let keyDownSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, keyDownTap, 0) else {
            CFMachPortInvalidate(flagsTap)
            return false
        }

        tapResources.flagsTap = flagsTap
        tapResources.flagsSource = flagsSource
        tapResources.keyDownTap = keyDownTap
        tapResources.keyDownSource = keyDownSource
        tapResources.keyDownEnabled = false

        CFRunLoopAddSource(CFRunLoopGetMain(), flagsSource, .commonModes)
        CFRunLoopAddSource(CFRunLoopGetMain(), keyDownSource, .commonModes)
        CGEvent.tapEnable(tap: flagsTap, enable: true)
        CGEvent.tapEnable(tap: keyDownTap, enable: false)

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
        syncKeyDownTap()
    }

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        guard prompt else {
            return AXIsProcessTrusted()
        }
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private var shouldMonitorKeyDown: Bool {
        rightOptionIsDown || stateMachine.state != .idle
    }

    private func syncKeyDownTap() {
        tapResources.setKeyDownEnabled(shouldMonitorKeyDown)
    }

    fileprivate func handleTapEvent(_ snapshot: TapEventSnapshot) {
        guard let type = CGEventType(rawValue: snapshot.typeRawValue) else { return }

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let flagsTap = tapResources.flagsTap, !CGEvent.tapIsEnabled(tap: flagsTap) {
                CGEvent.tapEnable(tap: flagsTap, enable: true)
            }
            if let keyDownTap = tapResources.keyDownTap {
                let wantKeyDown = shouldMonitorKeyDown
                tapResources.keyDownEnabled = wantKeyDown
                // Only re-enable when we actually want keyDown active; calling tapEnable(..., enable: false)
                // inside a tapDisabledByUserInput callback causes macOS to emit another disabled event.
                if wantKeyDown && !CGEvent.tapIsEnabled(tap: keyDownTap) {
                    CGEvent.tapEnable(tap: keyDownTap, enable: true)
                }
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
            // Enable keyDown immediately before processing so fast Option+key chords are caught.
            syncKeyDownTap()

            if isRightOptionDown {
                onWakeIntent?()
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

        syncKeyDownTap()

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
