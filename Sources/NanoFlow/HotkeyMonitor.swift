import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import NanoFlowCore

private final class EventTapResources: @unchecked Sendable {
    var flagsTap: CFMachPort?
    var flagsSource: CFRunLoopSource?
    var keyTap: CFMachPort?
    var keySource: CFRunLoopSource?
    var keyTapEnabled: Bool = false

    func setKeyTapEnabled(_ enabled: Bool) {
        guard let tap = keyTap, keyTapEnabled != enabled else { return }
        keyTapEnabled = enabled
        CGEvent.tapEnable(tap: tap, enable: enabled)
    }

    func invalidate() {
        if let tap = keyTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            keyTap = nil
        }
        if let source = keySource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            keySource = nil
        }
        keyTapEnabled = false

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
    private static let escapeKeyCode: CGKeyCode = CGKeyCode(kVK_Escape) // 53

    // Device-dependent modifier bits from <IOKit/hidsystem/IOLLEvent.h>
    private static let deviceLeftCtlMask: UInt64  = 0x00000001 // NX_DEVICELCTLKEYMASK
    private static let deviceLeftCmdMask: UInt64  = 0x00000008 // NX_DEVICELCMDKEYMASK
    private static let deviceRightCmdMask: UInt64 = 0x00000010 // NX_DEVICERCMDKEYMASK
    private static let deviceLeftAltMask: UInt64  = 0x00000020 // NX_DEVICELALTKEYMASK
    private static let deviceRightAltMask: UInt64 = 0x00000040 // NX_DEVICERALTKEYMASK
    private static let deviceRightCtlMask: UInt64 = 0x00002000 // NX_DEVICERCTLKEYMASK

    public var hotkey: HotkeyChoice {
        didSet {
            guard hotkey != oldValue else { return }
            resetState()
        }
    }

    public var onAction: ((HotkeyAction) -> Void)?
    /// Fired immediately when the configured hotkey is pressed down so models can begin pre-warming
    /// during the brief hold / speech window.
    public var onWakeIntent: (() -> Void)?
    public private(set) var isRunning: Bool = false

    private let config: HotkeyConfig
    private var stateMachine: HotkeyStateMachine
    private let tapResources = EventTapResources()
    private var hotkeyIsDown: Bool = false
    private var doubleTapTimerTask: Task<Void, Never>?

    public init(config: HotkeyConfig = .default, hotkey: HotkeyChoice = .rightOption) {
        self.config = config
        self.hotkey = hotkey
        self.stateMachine = HotkeyStateMachine(config: config)
    }

    /// Starts two `.listenOnly` event taps:
    /// 1. An always-on `.flagsChanged` tap for modifier hotkeys (zero wakeups during normal typing).
    /// 2. A `.keyDown`/`.keyUp` tap kept disabled while idle for modifier hotkeys (enabled only while
    ///    the hotkey is down or recording is locked), or enabled when a function key (e.g. F5) is selected.
    @discardableResult
    public func start() -> Bool {
        if isRunning {
            return true
        }

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let flagsMask: CGEventMask = 1 << CGEventType.flagsChanged.rawValue
        let keyMask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue)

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

        guard let keyTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: keyMask,
            callback: hotkeyEventTapCallback,
            userInfo: userInfo
        ), let keySource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, keyTap, 0) else {
            CFMachPortInvalidate(flagsTap)
            return false
        }

        tapResources.flagsTap = flagsTap
        tapResources.flagsSource = flagsSource
        tapResources.keyTap = keyTap
        tapResources.keySource = keySource

        let enableKeysNow = shouldMonitorKeys
        tapResources.keyTapEnabled = enableKeysNow

        CFRunLoopAddSource(CFRunLoopGetMain(), flagsSource, .commonModes)
        CFRunLoopAddSource(CFRunLoopGetMain(), keySource, .commonModes)
        CGEvent.tapEnable(tap: flagsTap, enable: true)
        CGEvent.tapEnable(tap: keyTap, enable: enableKeysNow)

        isRunning = true
        return true
    }

    public func stop() {
        cancelDoubleTapTimer()
        tapResources.invalidate()
        hotkeyIsDown = false
        isRunning = false
    }

    public func resetState() {
        cancelDoubleTapTimer()
        hotkeyIsDown = false
        stateMachine.reset()
        syncKeyTap()
    }

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        guard prompt else {
            return AXIsProcessTrusted()
        }
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private var shouldMonitorKeys: Bool {
        !hotkey.isModifierKey || hotkeyIsDown || stateMachine.state != .idle
    }

    private func syncKeyTap() {
        tapResources.setKeyTapEnabled(shouldMonitorKeys)
    }

    fileprivate func handleTapEvent(_ snapshot: TapEventSnapshot) {
        guard let type = CGEventType(rawValue: snapshot.typeRawValue) else { return }

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let flagsTap = tapResources.flagsTap, !CGEvent.tapIsEnabled(tap: flagsTap) {
                CGEvent.tapEnable(tap: flagsTap, enable: true)
            }
            if let keyTap = tapResources.keyTap {
                let wantKeys = shouldMonitorKeys
                tapResources.keyTapEnabled = wantKeys
                // Only re-enable when we actually want the key tap active; calling tapEnable(..., enable: false)
                // inside a tapDisabledByUserInput callback causes macOS to emit another disabled event.
                if wantKeys && !CGEvent.tapIsEnabled(tap: keyTap) {
                    CGEvent.tapEnable(tap: keyTap, enable: true)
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
        case .keyUp:
            handleKeyUp(snapshot, at: now)
        default:
            break
        }
    }

    private func handleFlagsChanged(_ snapshot: TapEventSnapshot, at now: TimeInterval) {
        if hotkey.isModifierKey {
            if snapshot.keyCode == CGKeyCode(hotkey.keyCode) {
                let isDown = isModifierPressed(hotkey, rawFlags: snapshot.flagsRawValue)
                guard isDown != hotkeyIsDown else { return }

                hotkeyIsDown = isDown
                // Enable key tap immediately before processing so fast chords (e.g. ⌥←, ⌃C) are caught.
                syncKeyTap()

                if isDown {
                    onWakeIntent?()
                    process(.rightOptionDown(at: now))
                } else {
                    process(.rightOptionUp(at: now))
                }
            } else if hotkeyIsDown {
                process(.otherKeyPressed(at: now))
            }
        } else if hotkeyIsDown {
            // Another modifier was pressed while holding a function-key trigger.
            process(.otherKeyPressed(at: now))
        }
    }

    private func handleKeyDown(_ snapshot: TapEventSnapshot, at now: TimeInterval) {
        if !hotkey.isModifierKey {
            if snapshot.keyCode == CGKeyCode(hotkey.keyCode) {
                guard !snapshot.isAutorepeat else { return }

                // Don't hijack modifier+F-key shortcuts (e.g. ⌘F5 VoiceOver) when starting from idle.
                if stateMachine.state == .idle {
                    let flags = CGEventFlags(rawValue: snapshot.flagsRawValue)
                    let forbidden: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]
                    if !flags.intersection(forbidden).isEmpty {
                        return
                    }
                }

                guard !hotkeyIsDown else { return }
                hotkeyIsDown = true
                onWakeIntent?()
                process(.rightOptionDown(at: now))
                return
            }

            guard hotkeyIsDown || stateMachine.state != .idle else {
                return
            }
            guard !snapshot.isAutorepeat else { return }

            if snapshot.keyCode == Self.escapeKeyCode {
                process(.escapePressed(at: now))
            } else {
                process(.otherKeyPressed(at: now))
            }
            return
        }

        // Modifier-key mode: key tap is only active while hotkeyIsDown or non-idle.
        guard !snapshot.isAutorepeat else {
            return
        }

        if snapshot.keyCode == Self.escapeKeyCode {
            process(.escapePressed(at: now))
        } else {
            process(.otherKeyPressed(at: now))
        }
    }

    private func handleKeyUp(_ snapshot: TapEventSnapshot, at now: TimeInterval) {
        guard !hotkey.isModifierKey else { return }
        if snapshot.keyCode == CGKeyCode(hotkey.keyCode), hotkeyIsDown {
            hotkeyIsDown = false
            process(.rightOptionUp(at: now))
        }
    }

    private func isModifierPressed(_ choice: HotkeyChoice, rawFlags: UInt64) -> Bool {
        let flags = CGEventFlags(rawValue: rawFlags)
        switch choice {
        case .rightOption:
            let hasRight = (rawFlags & Self.deviceRightAltMask) != 0
            let hasLeft = (rawFlags & Self.deviceLeftAltMask) != 0
            return (hasRight || hasLeft) ? hasRight : flags.contains(.maskAlternate)

        case .leftOption:
            let hasLeft = (rawFlags & Self.deviceLeftAltMask) != 0
            let hasRight = (rawFlags & Self.deviceRightAltMask) != 0
            return (hasLeft || hasRight) ? hasLeft : flags.contains(.maskAlternate)

        case .rightCommand:
            let hasRight = (rawFlags & Self.deviceRightCmdMask) != 0
            let hasLeft = (rawFlags & Self.deviceLeftCmdMask) != 0
            return (hasRight || hasLeft) ? hasRight : flags.contains(.maskCommand)

        case .leftControl:
            let hasLeft = (rawFlags & Self.deviceLeftCtlMask) != 0
            let hasRight = (rawFlags & Self.deviceRightCtlMask) != 0
            return (hasLeft || hasRight) ? hasLeft : flags.contains(.maskControl)

        case .rightControl:
            let hasRight = (rawFlags & Self.deviceRightCtlMask) != 0
            let hasLeft = (rawFlags & Self.deviceLeftCtlMask) != 0
            return (hasRight || hasLeft) ? hasRight : flags.contains(.maskControl)

        case .fnGlobe:
            return flags.contains(.maskSecondaryFn)

        case .f5, .f6, .f13, .f18, .f19:
            return false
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

        syncKeyTap()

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
