import SwiftUI
import UIKit
import GameController
import UniformTypeIdentifiers
import Darwin
import os

/// A Mac app's screen (Mac apps with windows, experimental): the windows Henge's AppKit hands over, scaled to fit,
/// with the Mac's pointer drawn over them, fingers as a trackpad (or, in touch mode, as a mouse where they land), and
/// the iOS keyboard as a Mac keyboard.
final class MacScreenUIView: UIView, UIKeyInput, UIGestureRecognizerDelegate, UIPointerInteractionDelegate, UIPencilInteractionDelegate, UIScribbleInteractionDelegate {
    private var pointerInteractionRef: UIPointerInteraction?
    private var observers: [NSObjectProtocol] = []
    private var attachedMice: [GCMouse] = []
    private var gcButtons: Int = 0
    private var lastGcClick = Date.distantPast
    private var lastGcClickAt = CGPoint.zero
    private var lastGcClickButton: Int = -1
    private var lastGcClickCount: Int32 = 1
    private var lastWarpSeq: UInt64 = 0
    private var warpedDuringDrag = false
    private var lastUIKitPointerTime: CFTimeInterval = 0
    private var hwModifierFlags: UInt = 0
    private var activeModifiers: UInt { hwModifierFlags | sticky.flags }
    private var sawAppLock = false
    private var hasHostedUIViews = false
    private var pencilDeviceType: Int32 = 1 // 1 = NSPointingDeviceTypePen, 3 = NSPointingDeviceTypeEraser
    private var pencilInProximity = false
    private var pencilHoverActive = false
    private var pencilActive = false
    private var lastPencilTapTime = Date.distantPast
    private var lastPencilTapAt = CGPoint.zero
    private var pencilClickCount: Int32 = 1
    var onCursorStateChange: (() -> Void)?
    private let stage = CALayer()
    private var holders: [CALayer] = []
    var screen = CGSize(width: 1180, height: 680)

    /// The Mac's pointer, kept hidden so the native iPadOS cursor is used.
    private var cursor = CGPoint(x: 590, y: 340)
    private let arrow = CAShapeLayer()
    private var touchGestures: [UIGestureRecognizer] = []
    private var padGestures: [UIGestureRecognizer] = []
    private var indirectScrollGestures: [UIGestureRecognizer] = []

    /// Trackpad mode: fingers work the pointer as on a Mac's trackpad. Off (default): direct touch & native iPadOS pointer.
    static let trackpadKey = "henge.macapps.trackpad"
    var trackpad = UserDefaults.standard.object(forKey: MacScreenUIView.trackpadKey) as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(trackpad, forKey: Self.trackpadKey)
            applyMode()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.08, alpha: 1)
        isMultipleTouchEnabled = true // two-finger taps and slides (a view gets one touch otherwise)
        stage.name = "MacScreenStage"
        stage.anchorPoint = .zero
        stage.isGeometryFlipped = true // the Mac's way up: origin at the bottom left
        stage.masksToBounds = true
        stage.backgroundColor = UIColor(white: 0.16, alpha: 1).cgColor
        layer.addSublayer(stage)
        // Touch mode: a tap clicks where it lands; one finger scrolls, as everywhere on iOS; two drag with the mouse
        // button down (select, move); a long press right-clicks.
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        tap.require(toFail: doubleTap)
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.maximumNumberOfTouches = 1
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.minimumNumberOfTouches = 2
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        touchGestures = [tap, doubleTap, pan, scroll, press]
        // Trackpad mode: one finger moves the pointer, a tap clicks at it (two quick taps double-click), two fingers
        // tap to right-click and slide to scroll, and a press held a moment then moved drags.
        let padMove = UIPanGestureRecognizer(target: self, action: #selector(padMoved(_:)))
        padMove.maximumNumberOfTouches = 1
        let padTap = UITapGestureRecognizer(target: self, action: #selector(padTapped(_:)))
        let padRight = UITapGestureRecognizer(target: self, action: #selector(padRightTapped(_:)))
        padRight.numberOfTouchesRequired = 2
        let padScroll = UIPanGestureRecognizer(target: self, action: #selector(padScrolled(_:)))
        padScroll.minimumNumberOfTouches = 2
        padScroll.maximumNumberOfTouches = 2
        let padHold = UILongPressGestureRecognizer(target: self, action: #selector(padHeld(_:)))
        padHold.minimumPressDuration = 0.3
        padHold.allowableMovement = 10
        padMove.delegate = self
        padHold.delegate = self
        padGestures = [padMove, padTap, padRight, padScroll, padHold]
        for g in touchGestures + padGestures {
            g.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            addGestureRecognizer(g)
        }
        // A mouse or trackpad attached to the device: split discrete scroll wheel (zoom in Blender/3D apps) from
        // continuous trackpad/Magic Mouse scrolling (smooth pan/orbit) and trackpad pinch-to-zoom.
        let discreteWheel = UIPanGestureRecognizer(target: self, action: #selector(discreteWheelScrolled(_:)))
        discreteWheel.minimumNumberOfTouches = 0
        discreteWheel.maximumNumberOfTouches = 0
        discreteWheel.allowedScrollTypesMask = .discrete
        discreteWheel.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        discreteWheel.delegate = self
        let continuousWheel = UIPanGestureRecognizer(target: self, action: #selector(continuousWheelScrolled(_:)))
        continuousWheel.minimumNumberOfTouches = 0
        continuousWheel.maximumNumberOfTouches = 0
        continuousWheel.allowedScrollTypesMask = .continuous
        continuousWheel.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        continuousWheel.delegate = self
        let trackpadPinch = UIPinchGestureRecognizer(target: self, action: #selector(trackpadPinched(_:)))
        trackpadPinch.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        trackpadPinch.delegate = self
        indirectScrollGestures = [discreteWheel, continuousWheel, trackpadPinch]
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        hover.delegate = self
        let pencilHover = UIHoverGestureRecognizer(target: self, action: #selector(pencilHovered(_:)))
        pencilHover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        drag.maximumNumberOfTouches = 1
        let click = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        click.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        let rightClick = UITapGestureRecognizer(target: self, action: #selector(rightClicked(_:)))
        rightClick.buttonMaskRequired = .secondary
        rightClick.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        for g in [discreteWheel, continuousWheel, trackpadPinch, hover, pencilHover, drag, click, rightClick] as [UIGestureRecognizer] {
            addGestureRecognizer(g)
        }
        let pencilInteraction = UIPencilInteraction()
        pencilInteraction.delegate = self
        addInteraction(pencilInteraction)
        // Disable iPadOS Scribble on this UIKeyInput canvas so Apple Pencil strokes aren't cancelled or turned into text.
        let scribble = UIScribbleInteraction(delegate: self)
        addInteraction(scribble)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        addGestureRecognizer(pinch)
        // Always hide the drawn macOS arrow so the native iPadOS cursor is used.
        arrow.isHidden = true
        layer.addSublayer(arrow)
        applyMode()
        sticky.onChange = { [weak self] _ in
            guard let self else { return }
            henge_tl_app_flags_changed(self.activeModifiers)
        }
        inputAssistantItem.leadingBarButtonGroups = [] // no shortcut bar over the Mac's screen
        inputAssistantItem.trailingBarButtonGroups = []
        let pi = UIPointerInteraction(delegate: self)
        pointerInteractionRef = pi
        addInteraction(pi)
        henge_tl_app_on_cursor_change { DispatchQueue.main.async { MacScreenHub.shared.view?.refreshCursorState() } }
    }

    deinit {
        detachInput()
    }

    func refreshCursorState(requestLock: Bool = true) {
        let appWantsLock = henge_tl_app_mouse_locked() != 0
        if appWantsLock {
            sawAppLock = true
        }
        arrow.isHidden = true
        pointerInteractionRef?.invalidate()
        if requestLock && window != nil {
            PointerLock.set(appWantsLock)
        }
        onCursorStateChange?()
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        if henge_tl_app_mouse_locked() != 0 {
            if #available(iOS 15.0, *) { return UIPointerStyle.hidden() }
        }
        return nil
    }

    private func attachInput() {
        guard observers.isEmpty else {
            GCMouse.mice().forEach(attachMouse)
            return
        }
        GCMouse.mice().forEach(attachMouse)
        observers.append(NotificationCenter.default.addObserver(forName: .GCMouseDidConnect, object: nil, queue: .main) { [weak self] n in
            guard let self else { return }
            if let m = n.object as? GCMouse { self.attachMouse(m) }
            else { GCMouse.mice().forEach(self.attachMouse) }
            if self.window != nil && henge_tl_app_mouse_locked() != 0 { PointerLock.set(true) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .GCMouseDidDisconnect, object: nil, queue: .main) { [weak self] n in
            guard let self, let m = n.object as? GCMouse else { return }
            self.detachMouse(m)
        })
        observers.append(NotificationCenter.default.addObserver(forName: UIPointerLockState.didChangeNotification, object: nil, queue: .main) { [weak self] note in
            let scene = note.userInfo?[UIPointerLockState.sceneUserInfoKey] as? UIScene
            let locked = scene?.pointerLockState?.isLocked ?? false
            HengeLog.log("input", "macscreen pointer lock: \(locked ? "on" : "off")")
            self?.refreshCursorState(requestLock: false)
        })
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.window != nil else { return }
            if !self.hasHostedUIViews {
                _ = self.becomeFirstResponder()
            }
            GCMouse.mice().forEach(self.attachMouse)
            PointerLock.set(henge_tl_app_mouse_locked() != 0)
            self.onCursorStateChange?()
            self.refreshCursorState(requestLock: false)
        })
        observers.append(NotificationCenter.default.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.window != nil else { return }
            PointerLock.set(henge_tl_app_mouse_locked() != 0)
            self.onCursorStateChange?()
            self.refreshCursorState(requestLock: false)
        })
    }

    private func detachInput() {
        releaseGcButtons()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        for m in attachedMice { clearHandlers(m) }
        attachedMice.removeAll()
    }

    private func clearHandlers(_ mouse: GCMouse) {
        guard let input = mouse.mouseInput else { return }
        input.mouseMovedHandler = nil
        input.leftButton.pressedChangedHandler = nil
        input.rightButton?.pressedChangedHandler = nil
        input.middleButton?.pressedChangedHandler = nil
        input.auxiliaryButtons?.forEach { $0.pressedChangedHandler = nil }
        input.scroll.valueChangedHandler = nil
    }

    private func attachMouse(_ mouse: GCMouse) {
        guard let input = mouse.mouseInput, !attachedMice.contains(where: { $0 === mouse }) else { return }
        attachedMice.append(mouse)
        mouse.handlerQueue = .main
        HengeLog.log("input", "macscreen mouse connected: \(mouse.vendorName ?? "?") (right=\(input.rightButton != nil), middle=\(input.middleButton != nil), aux=\(input.auxiliaryButtons?.count ?? 0))")
        input.mouseMovedHandler = { [weak self] _, dx, dy in self?.gcMouseMoved(dx, dy) }
        input.leftButton.pressedChangedHandler = { [weak self] _, _, pressed in self?.gcMouseButton(0, pressed) }
        input.rightButton?.pressedChangedHandler = { [weak self] _, _, pressed in self?.gcMouseButton(1, pressed) }
        input.middleButton?.pressedChangedHandler = { [weak self] _, _, pressed in self?.gcMouseButton(2, pressed) }
        if let aux = input.auxiliaryButtons {
            for (idx, button) in aux.enumerated() where idx < 5 {
                let num = 3 + idx
                button.pressedChangedHandler = { [weak self] _, _, pressed in self?.gcMouseButton(num, pressed) }
            }
        }
        input.scroll.valueChangedHandler = { [weak self] _, x, y in self?.gcMouseScrolled(x, y) }
    }

    private func detachMouse(_ mouse: GCMouse) {
        releaseGcButtons()
        clearHandlers(mouse)
        attachedMice.removeAll { $0 === mouse }
        HengeLog.log("input", "macscreen mouse disconnected: \(mouse.vendorName ?? "?")")
    }

    private func syncCursorIfWarped() {
        var wx = 0.0, wy = 0.0
        let seq = henge_tl_app_cursor_warp_sync(&wx, &wy)
        if seq != lastWarpSeq {
            lastWarpSeq = seq
            if gcButtons != 0 { warpedDuringDrag = true }
            moveCursor(to: CGPoint(x: wx, y: wy))
        }
    }

    private func exitPencilProximityIfNeeded() {
        if pencilInProximity && !pencilActive {
            pencilInProximity = false
            henge_tl_app_tablet_proximity(cursor.x, cursor.y, 0, pencilDeviceType)
        }
    }

    private func activeDragEvent() -> (Int32, Int32) {
        if (gcButtons & 1) != 0 { return (6, 0) }
        if (gcButtons & 2) != 0 { return (7, 1) }
        if (gcButtons & ~3) != 0 {
            for b in 2..<8 where (gcButtons & (1 << b)) != 0 {
                return (27, Int32(b))
            }
            return (27, 2)
        }
        return (5, 0)
    }

    private func releaseGcButtons() {
        for btn in 0..<8 where (gcButtons & (1 << btn)) != 0 {
            let upType: Int32 = btn == 0 ? 2 : btn == 1 ? 4 : 26
            henge_tl_app_mouse_button(upType, cursor.x, cursor.y, 1, activeModifiers, Int32(btn))
        }
        gcButtons = 0
        warpedDuringDrag = false
    }

    private func gcMouseMoved(_ dx: Float, _ dy: Float) {
        exitPencilProximityIfNeeded()
        let appLocked = henge_tl_app_mouse_locked() != 0
        let locked = PointerLock.isLocked || appLocked
        if !locked {
            // While hovering with no button held, UIHoverGestureRecognizer keeps cursor synced 1:1 with the iPadOS pointer.
            // When any button is held (especially middle/right drag in Blender, or after a cursor wrap), iPadOS stops
            // firing hover updates, so GCMouse relative deltas drive the drag smoothly.
            guard gcButtons != 0 else { return }
            syncCursorIfWarped()
            if !warpedDuringDrag && CACurrentMediaTime() - lastUIKitPointerTime < 0.04 { return }
        }
        if appLocked {
            arrow.isHidden = true
            henge_tl_app_mouse_delta(Double(dx), Double(-dy), activeModifiers)
        } else {
            syncCursorIfWarped()
            let scale = 1.0 / max(zoom, 1.0)
            moveCursor(to: CGPoint(x: cursor.x + CGFloat(dx) * scale, y: cursor.y + CGFloat(dy) * scale))
            let (moveType, btn) = activeDragEvent()
            henge_tl_app_mouse_button(moveType, cursor.x, cursor.y, 0, activeModifiers, btn)
        }
    }

    private func gcMouseButton(_ btn: Int, _ pressed: Bool) {
        /* GCMouse reports every hardware mouse/trackpad button, locked or not. The UIKit indirect-pointer tap
           gestures below are suppressed while a GCMouse is attached so clicks are not delivered twice. */
        exitPencilProximityIfNeeded()
        let bit = 1 << btn
        if pressed {
            guard (gcButtons & bit) == 0 else { return }
            gcButtons |= bit
            if btn >= 1 {
                // UIKit does not deliver hover/touch updates while middle/right/side mouse buttons are held,
                // so let gcMouseMoved take over immediately from pixel 1 of the drag.
                lastUIKitPointerTime = 0
            }
        } else {
            guard (gcButtons & bit) != 0 else { return }
            gcButtons &= ~bit
            if gcButtons == 0 { warpedDuringDrag = false }
        }
        let type: Int32
        switch btn {
        case 0: type = pressed ? 1 : 2
        case 1: type = pressed ? 3 : 4
        default: type = pressed ? 25 : 26
        }
        var clicks: Int32 = 1
        if pressed {
            let now = Date()
            let relative = PointerLock.isLocked || henge_tl_app_mouse_locked() != 0
            if !relative && btn == lastGcClickButton && now.timeIntervalSince(lastGcClick) < 0.4 && hypot(cursor.x - lastGcClickAt.x, cursor.y - lastGcClickAt.y) < 6 {
                clicks = 2
            }
            lastGcClick = now
            lastGcClickAt = cursor
            lastGcClickButton = btn
            lastGcClickCount = clicks
        } else {
            clicks = lastGcClickCount
        }
        henge_tl_app_mouse_button(type, cursor.x, cursor.y, clicks, activeModifiers, Int32(btn))
    }

    private var gcScrollAccumX: Float = 0
    private var gcScrollAccumY: Float = 0
    private func gcMouseScrolled(_ x: Float, _ y: Float) {
        // On iPadOS, UIPanGestureRecognizer (.discrete / .continuous) handles both mouse wheels and Magic Keyboard
        // trackpads accurately when unlocked (matching Moonlight & UTM). GCMouse.scroll fires for both devices
        // without distinguishing discrete vs continuous and emits multi-frame smoothing ramps, so only use it while
        // pointer lock suppresses UIKit scroll gestures.
        guard PointerLock.isLocked else { return }
        guard x.isFinite, y.isFinite, (abs(x) > 0.001 || abs(y) > 0.001) else { return }
        exitPencilProximityIfNeeded()
        let sx: Float = abs(y) > abs(x) * 3 ? 0 : x
        let sy: Float = abs(x) > abs(y) * 3 ? 0 : y
        if (sy > 0 && gcScrollAccumY < 0) || (sy < 0 && gcScrollAccumY > 0) { gcScrollAccumY = 0 }
        if (sx > 0 && gcScrollAccumX < 0) || (sx < 0 && gcScrollAccumX > 0) { gcScrollAccumX = 0 }
        gcScrollAccumX += sx
        gcScrollAccumY += sy
        while abs(gcScrollAccumY) >= 0.8 {
            let step: Float = gcScrollAccumY > 0 ? 1 : -1
            henge_tl_app_scroll(cursor.x, cursor.y, 0, CGFloat(step), 0)
            gcScrollAccumY -= step * 0.8
        }
        while abs(gcScrollAccumX) >= 0.8 {
            let step: Float = gcScrollAccumX > 0 ? 1 : -1
            henge_tl_app_scroll(cursor.x, cursor.y, CGFloat(step), 0, 0)
            gcScrollAccumX -= step * 0.8
        }
    }

    private func applyMode() {
        touchGestures.forEach { $0.isEnabled = !trackpad }
        padGestures.forEach { $0.isEnabled = trackpad }
        placeArrow()
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        if padGestures.contains(g) && padGestures.contains(other) { return true }
        if indirectScrollGestures.contains(g) || indirectScrollGestures.contains(other) { return true }
        return false
    }

    /// The arrow at the pointer (the stage is flipped: Core Animation converts).
    private func placeArrow() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arrow.position = layer.convert(cursor, from: stage)
        CATransaction.commit()
    }

    private func moveCursor(to p: CGPoint) {
        cursor = CGPoint(x: min(max(p.x, 0), screen.width - 1), y: min(max(p.y, 0), screen.height - 1))
        if henge_tl_app_mouse_locked() != 0 { sawAppLock = true }
        arrow.isHidden = true
        placeArrow()
        if trackpad { followPointer() }
    }

    private func pointerEvent(_ type: Int32, clicks: Int32 = 1, flags: UInt? = nil) {
        henge_tl_app_mouse(type, cursor.x, cursor.y, clicks, flags ?? activeModifiers)
    }

    // MARK: trackpad mode

    private var dragging = false
    private var lastHold = CGPoint.zero
    private var lastTap = Date.distantPast
    private var lastTapAt = CGPoint.zero

    /// Finger movement in this view to the pointer's: as far on the screen as the finger went, a little more.
    private func pointerDelta(_ d: CGPoint) -> CGPoint {
        let s = 1.6 / max(shown, 0.01)
        return CGPoint(x: d.x * s, y: -d.y * s) // the Mac's y runs up
    }

    @objc private func padMoved(_ g: UIPanGestureRecognizer) {
        guard !dragging, g.state == .changed else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        let d = pointerDelta(t)
        moveCursor(to: CGPoint(x: cursor.x + d.x, y: cursor.y + d.y))
        pointerEvent(5, clicks: 0)
    }

    @objc private func padTapped(_ g: UITapGestureRecognizer) {
        let quick = Date().timeIntervalSince(lastTap) < 0.4 && hypot(cursor.x - lastTapAt.x, cursor.y - lastTapAt.y) < 6
        let clicks: Int32 = quick ? 2 : 1
        lastTap = Date()
        lastTapAt = cursor
        pointerEvent(1, clicks: clicks)
        pointerEvent(2, clicks: clicks)
    }

    @objc private func padRightTapped(_ g: UITapGestureRecognizer) {
        pointerEvent(3)
        pointerEvent(4)
    }

    private var lastPadScroll = CGPoint.zero
    @objc private func padScrolled(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        let s = max(shown, 0.01)
        switch g.state {
        case .began:
            lastPadScroll = t
            henge_tl_app_scroll(cursor.x, cursor.y, t.x / s, t.y / s, 1)
        case .changed:
            let dx = (t.x - lastPadScroll.x) / s
            let dy = (t.y - lastPadScroll.y) / s
            lastPadScroll = t
            if abs(dx) > 0.001 || abs(dy) > 0.001 {
                henge_tl_app_scroll(cursor.x, cursor.y, dx, dy, 4)
            }
        case .ended, .cancelled, .failed:
            let dx = (t.x - lastPadScroll.x) / s
            let dy = (t.y - lastPadScroll.y) / s
            if abs(dx) > 0.001 || abs(dy) > 0.001 {
                henge_tl_app_scroll(cursor.x, cursor.y, dx, dy, 4)
            }
            henge_tl_app_scroll(cursor.x, cursor.y, 0, 0, 8)
            lastPadScroll = .zero
        default: break
        }
    }

    @objc private func padHeld(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began:
            dragging = true
            lastHold = p
            pointerEvent(1)
        case .changed:
            let d = pointerDelta(CGPoint(x: p.x - lastHold.x, y: p.y - lastHold.y))
            lastHold = p
            moveCursor(to: CGPoint(x: cursor.x + d.x, y: cursor.y + d.y))
            pointerEvent(6)
        case .ended, .cancelled, .failed:
            if dragging { pointerEvent(2) }
            dragging = false
        default: break
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            attachInput()
            PointerLock.set(henge_tl_app_mouse_locked() != 0)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                if !self.hasHostedUIViews {
                    _ = self.becomeFirstResponder()
                }
                PointerLock.set(henge_tl_app_mouse_locked() != 0)
            }
        } else {
            sawAppLock = false
            detachInput()
            PointerLock.set(false)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private var fit: CGFloat { min(bounds.width / max(screen.width, 1), bounds.height / max(screen.height, 1)) }

    /// Pinch zoom (1x: the whole screen fits) and where the zoomed screen is moved to (from centred, view points).
    private var zoom: CGFloat = 1
    private var offset = CGPoint.zero
    private var shown: CGFloat { fit * zoom }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeStage()
    }

    /// The screen at the zoom, centred where it is smaller than the view, else moved by the offset but always
    /// covering the view.
    private func placeStage() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let s = shown, w = screen.width * s, h = screen.height * s
        var x = (bounds.width - w) / 2 + offset.x, y = (bounds.height - h) / 2 + offset.y
        x = w > bounds.width ? min(0, max(bounds.width - w, x)) : (bounds.width - w) / 2
        y = h > bounds.height ? min(0, max(bounds.height - h, y)) : (bounds.height - h) / 2
        offset = CGPoint(x: x - (bounds.width - w) / 2, y: y - (bounds.height - h) / 2)
        stage.bounds = CGRect(origin: .zero, size: screen)
        stage.transform = CATransform3DMakeScale(s, s, 1)
        stage.position = CGPoint(x: x, y: y)
        CATransaction.commit()
        placeArrow()
    }

    /// Two fingers pinching zoom in and out about the point between them, which stays under them (moving them
    /// moves the zoomed screen).
    private var pinchAnchor = CGPoint.zero
    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        let c = g.location(in: self)
        switch g.state {
        case .began:
            pinchAnchor = mac(c)
        case .changed:
            zoom = min(max(zoom * g.scale, 1), 4)
            g.scale = 1
            placeStage()
            let now = layer.convert(pinchAnchor, from: stage)
            offset.x += c.x - now.x
            offset.y += c.y - now.y
            placeStage()
        case .ended, .cancelled:
            if zoom < 1.05 {
                zoom = 1
                offset = .zero
                placeStage()
            }
        default: break
        }
    }

    /// Zoomed in, the screen moves to keep the pointer in view.
    private func followPointer() {
        guard zoom > 1 else { return }
        let v = layer.convert(cursor, from: stage), m: CGFloat = 36
        var d = CGPoint.zero
        if v.x < m { d.x = m - v.x } else if v.x > bounds.width - m { d.x = bounds.width - m - v.x }
        if v.y < m { d.y = m - v.y } else if v.y > bounds.height - m { d.y = bounds.height - m - v.y }
        guard d != .zero else { return }
        offset.x += d.x
        offset.y += d.y
        placeStage()
    }

    /// Puts every window the app shows at its place, back to front. Unchanged trees are left alone:
    /// detaching a guest CAMetalLayer even briefly makes its nextDrawable nil.
    func refresh() {
        let count = Int(henge_tl_app_window_count())
        var specs: [(CALayer, CGRect)] = []
        specs.reserveCapacity(count)
        for i in 0..<count {
            guard let raw = henge_tl_app_window_layer(Int32(i)) else { continue }
            let root = Unmanaged<CALayer>.fromOpaque(raw).takeUnretainedValue()
            var x = 0.0, y = 0.0, w = 0.0, h = 0.0
            guard henge_tl_app_window_frame(Int32(i), &x, &y, &w, &h) == 0 else { continue }
            specs.append((root, CGRect(x: x, y: y, width: w, height: h)))
        }
        let unchanged = specs.count == holders.count && zip(specs, holders).allSatisfy { pair in
            let (spec, holder) = pair
            return holder.sublayers?.first === spec.0 && holder.frame == spec.1
        }
        if !unchanged {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            holders.forEach { $0.removeFromSuperlayer() }
            holders.removeAll()
            for (root, frame) in specs {
                let holder = CALayer()
                holder.anchorPoint = .zero
                holder.frame = frame
                root.removeFromSuperlayer()
                holder.addSublayer(root)
                stage.addSublayer(holder)
                holders.append(holder)
            }
            CATransaction.commit()
        }

        // Mount any real UIKit views (e.g., WKWebView / Tauri WryWebView) directly into
        // MacScreenView so WebKit renders live and receives native iOS touch, scroll, and keyboard.
        let hostedCount = Int(henge_tl_app_hosted_uiview_count())
        var activeHosted: [UIView] = []
        for i in 0..<hostedCount {
            guard let raw = henge_tl_app_hosted_uiview(Int32(i)) else { continue }
            let v = Unmanaged<UIView>.fromOpaque(raw).takeUnretainedValue()
            activeHosted.append(v)
            if v.superview !== self {
                v.removeFromSuperview()
                v.frame = bounds
                v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                addSubview(v)
            } else if v.frame != bounds {
                v.frame = bounds
            }
        }
        let hasHosted = !activeHosted.isEmpty
        hasHostedUIViews = hasHosted
        gestureRecognizers?.forEach { $0.isEnabled = !hasHosted }
        if hasHosted {
            if isFirstResponder { resignFirstResponder() }
            PointerLock.set(false)
        }
    }

    /// A point in this view to the Mac's screen (points, origin at the bottom left).
    private func mac(_ p: CGPoint) -> CGPoint { stage.convert(p, from: layer) }

    private func mouse(_ type: Int32, _ p: CGPoint, clicks: Int32 = 1, flags: UInt? = nil) {
        exitPencilProximityIfNeeded()
        moveCursor(to: mac(p))
        henge_tl_app_mouse(type, cursor.x, cursor.y, clicks, flags ?? activeModifiers)
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        if g.allowedTouchTypes.contains(NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)) &&
            (PointerLock.isLocked || !attachedMice.isEmpty) { return }
        let p = g.location(in: self)
        mouse(5, p, clicks: 0)
        mouse(1, p)
        mouse(2, p)
    }

    /// The keyboard button: the iOS keyboard comes up as the Mac's keyboard, or goes (the screen keeps the hardware
    /// keyboard either way).
    private var softKeyboard = false
    private let noKeyboard = UIView(frame: .zero)
    override var inputView: UIView? { softKeyboard ? nil : noKeyboard }
    func toggleKeyboard() {
        softKeyboard.toggle()
        if !isFirstResponder { _ = becomeFirstResponder() }
        reloadInputViews()
    }

    /// Above the iOS keyboard, the Mac's keys it lacks: esc, tab, the modifiers (held for the next key) and arrows.
    let sticky = MacStickyKeys()
    private lazy var keyRow: UIHostingController<MacKeyRow> = {
        let host = UIHostingController(rootView: MacKeyRow(sticky: sticky, press: { [weak self] code, chars in
            self?.typeSpecial(code, chars)
        }, hide: { [weak self] in self?.toggleKeyboard() }))
        host.sizingOptions = []
        host.view.backgroundColor = .clear
        host.view.frame = CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 50)
        host.view.autoresizingMask = .flexibleWidth
        return host
    }()
    override var inputAccessoryView: UIView? { softKeyboard ? keyRow.view : nil }

    /// A key of the row (esc, tab, an arrow), with the modifiers held for it.
    func typeSpecial(_ code: UInt16, _ chars: String) {
        key(code, chars, flags: activeModifiers)
        sticky.clear()
    }

    @objc private func doubleTapped(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        mouse(5, p, clicks: 0)
        mouse(1, p, clicks: 1)
        mouse(2, p, clicks: 1)
        mouse(1, p, clicks: 2)
        mouse(2, p, clicks: 2)
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began:
            mouse(5, p, clicks: 0)
            mouse(1, p)
        case .changed: mouse(6, p)
        case .ended, .cancelled, .failed: mouse(2, p)
        default: break
        }
    }

    private var lastScroll = CGPoint.zero
    private var lastScrollPos = CGPoint.zero
    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        let s = max(shown, 0.01)
        switch g.state {
        case .began:
            lastScrollPos = mac(g.location(in: self))
            lastScroll = t
            henge_tl_app_scroll(lastScrollPos.x, lastScrollPos.y, t.x / s, t.y / s, 1)
        case .changed:
            lastScrollPos = mac(g.location(in: self))
            let dx = (t.x - lastScroll.x) / s
            let dy = (t.y - lastScroll.y) / s
            lastScroll = t
            if abs(dx) > 0.001 || abs(dy) > 0.001 {
                henge_tl_app_scroll(lastScrollPos.x, lastScrollPos.y, dx, dy, 4)
            }
        case .ended, .cancelled, .failed:
            let dx = (t.x - lastScroll.x) / s
            let dy = (t.y - lastScroll.y) / s
            if abs(dx) > 0.001 || abs(dy) > 0.001 {
                henge_tl_app_scroll(lastScrollPos.x, lastScrollPos.y, dx, dy, 4)
            }
            henge_tl_app_scroll(lastScrollPos.x, lastScrollPos.y, 0, 0, 8)
            lastScroll = .zero
        default: break
        }
    }

    private var lastDiscreteScroll = CGPoint.zero
    private var discreteAccumX: CGFloat = 0
    private var discreteAccumY: CGFloat = 0
    private var discreteSentTick = false
    private var scrollLogCount = 0

    @objc private func discreteWheelScrolled(_ g: UIPanGestureRecognizer) {
        if PointerLock.isLocked { return }
        let t = g.translation(in: self)
        if g.state == .began {
            lastDiscreteScroll = .zero
            discreteAccumX = 0
            discreteAccumY = 0
            discreteSentTick = false
        }
        if g.state == .began || g.state == .changed {
            exitPencilProximityIfNeeded()
            moveCursor(to: mac(g.location(in: self)))
        }
        let dx = t.x - lastDiscreteScroll.x
        let dy = t.y - lastDiscreteScroll.y
        lastDiscreteScroll = t

        // Filter cross-axis noise when scrolling predominantly along one axis.
        let fx: CGFloat = abs(dy) > abs(dx) * 3 ? 0 : dx
        let fy: CGFloat = abs(dx) > abs(dy) * 3 ? 0 : dy

        // Reset accumulator immediately on direction reversal so scroll feels crisp.
        if (fy > 0 && discreteAccumY < 0) || (fy < 0 && discreteAccumY > 0) { discreteAccumY = 0 }
        if (fx > 0 && discreteAccumX < 0) || (fx < 0 && discreteAccumX > 0) { discreteAccumX = 0 }
        discreteAccumX += fx
        discreteAccumY += fy

        // On iPadOS, one physical scroll wheel notch produces ~18-40pt of translation across 1+ callbacks.
        // Accumulate into discrete ±1 ticks so Blender zooms 1 step per wheel notch instead of 1 per frame,
        // and flush 1 tick on .ended/.cancelled if a slow/small notch stayed below threshold.
        let detent: CGFloat = 20.0
        var ticksY = 0
        var ticksX = 0
        while abs(discreteAccumY) >= detent && ticksY < 4 {
            let step: CGFloat = discreteAccumY > 0 ? 1.0 : -1.0
            henge_tl_app_scroll(cursor.x, cursor.y, 0, step, 0)
            discreteAccumY -= step * detent
            discreteSentTick = true
            ticksY += 1
        }
        while abs(discreteAccumX) >= detent && ticksX < 4 {
            let step: CGFloat = discreteAccumX > 0 ? 1.0 : -1.0
            henge_tl_app_scroll(cursor.x, cursor.y, step, 0, 0)
            discreteAccumX -= step * detent
            discreteSentTick = true
            ticksX += 1
        }

        if g.state == .ended || g.state == .cancelled || g.state == .failed {
            if !discreteSentTick {
                if abs(discreteAccumY) >= 1.0 && abs(discreteAccumY) >= abs(discreteAccumX) {
                    let step: CGFloat = discreteAccumY > 0 ? 1.0 : -1.0
                    henge_tl_app_scroll(cursor.x, cursor.y, 0, step, 0)
                    ticksY += 1
                } else if abs(discreteAccumX) >= 1.0 {
                    let step: CGFloat = discreteAccumX > 0 ? 1.0 : -1.0
                    henge_tl_app_scroll(cursor.x, cursor.y, step, 0, 0)
                    ticksX += 1
                }
            }
            if scrollLogCount < 30 {
                scrollLogCount += 1
                HengeLog.log("input", "scroll discrete end state=\(g.state.rawValue) total=(\(Int(t.x)),\(Int(t.y))) ticks=(\(ticksX),\(ticksY))")
            }
            lastDiscreteScroll = .zero
            discreteAccumX = 0
            discreteAccumY = 0
            discreteSentTick = false
        } else if (ticksX != 0 || ticksY != 0 || abs(dx) >= 0.5 || abs(dy) >= 0.5), scrollLogCount < 30 {
            scrollLogCount += 1
            HengeLog.log("input", "scroll discrete state=\(g.state.rawValue) d=(\(String(format: "%.1f", Double(dx))),\(String(format: "%.1f", Double(dy)))) t=(\(Int(t.x)),\(Int(t.y))) ticks=(\(ticksX),\(ticksY))")
        }
    }

    private var lastContinuousScroll = CGPoint.zero
    private var continuousScrollActive = false
    @objc private func continuousWheelScrolled(_ g: UIPanGestureRecognizer) {
        if PointerLock.isLocked { return }
        let t = g.translation(in: self)
        let s = max(shown, 0.01)
        switch g.state {
        case .began:
            exitPencilProximityIfNeeded()
            moveCursor(to: mac(g.location(in: self)))
            lastContinuousScroll = t
            continuousScrollActive = true
            // Send NSEventPhaseBegan so Blender enters multi_touch_scroll_ before deltas arrive.
            henge_tl_app_scroll(cursor.x, cursor.y, t.x / s, t.y / s, 1)
            if scrollLogCount < 30 {
                scrollLogCount += 1
                HengeLog.log("input", "scroll continuous began t=(\(String(format: "%.1f", Double(t.x))),\(String(format: "%.1f", Double(t.y)))) s=\(String(format: "%.2f", Double(s)))")
            }
        case .changed:
            exitPencilProximityIfNeeded()
            moveCursor(to: mac(g.location(in: self)))
            let dx = (t.x - lastContinuousScroll.x) / s
            let dy = (t.y - lastContinuousScroll.y) / s
            lastContinuousScroll = t
            if !continuousScrollActive {
                continuousScrollActive = true
                henge_tl_app_scroll(cursor.x, cursor.y, dx, dy, 1)
            } else if abs(dx) > 0.001 || abs(dy) > 0.001 {
                henge_tl_app_scroll(cursor.x, cursor.y, dx, dy, 4)
            }
        case .ended, .cancelled, .failed:
            if continuousScrollActive {
                let dx = (t.x - lastContinuousScroll.x) / s
                let dy = (t.y - lastContinuousScroll.y) / s
                if abs(dx) > 0.001 || abs(dy) > 0.001 {
                    henge_tl_app_scroll(cursor.x, cursor.y, dx, dy, 4)
                }
                // End with zero delta and NSEventPhaseEnded (8): Blender clears multi_touch_scroll_ before
                // checking deltaX/deltaY, so a non-zero ended event would fire a stray wheel zoom tick.
                henge_tl_app_scroll(cursor.x, cursor.y, 0, 0, 8)
                if scrollLogCount < 30 {
                    scrollLogCount += 1
                    HengeLog.log("input", "scroll continuous end state=\(g.state.rawValue) total=(\(Int(t.x)),\(Int(t.y)))")
                }
            }
            continuousScrollActive = false
            lastContinuousScroll = .zero
        default:
            break
        }
    }

    @objc private func trackpadPinched(_ g: UIPinchGestureRecognizer) {
        if PointerLock.isLocked { return }
        switch g.state {
        case .began:
            exitPencilProximityIfNeeded()
            moveCursor(to: mac(g.location(in: self)))
            g.scale = 1.0
            henge_tl_app_magnify(cursor.x, cursor.y, 0, 1)
        case .changed:
            exitPencilProximityIfNeeded()
            moveCursor(to: mac(g.location(in: self)))
            let mag = g.scale - 1.0
            g.scale = 1.0
            if abs(mag) > 0.0001 {
                henge_tl_app_magnify(cursor.x, cursor.y, mag, 4)
            }
        case .ended, .cancelled, .failed:
            henge_tl_app_magnify(cursor.x, cursor.y, 0, 8)
        default:
            break
        }
    }

    @objc private func pressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        let p = g.location(in: self)
        mouse(5, p, clicks: 0)
        mouse(3, p)
        mouse(4, p)
    }

    @objc private func hovered(_ g: UIHoverGestureRecognizer) {
        if PointerLock.isLocked || (henge_tl_app_mouse_locked() != 0 && !attachedMice.isEmpty) { return }
        if g.state == .began || g.state == .changed {
            exitPencilProximityIfNeeded()
            syncCursorIfWarped()
            if warpedDuringDrag { return }
            lastUIKitPointerTime = CACurrentMediaTime()
            let p = g.location(in: self)
            moveCursor(to: mac(p))
            let (type, btn) = activeDragEvent()
            henge_tl_app_mouse_button(type, cursor.x, cursor.y, 0, activeModifiers, btn)
            arrow.isHidden = true // a mouse or trackpad shows its own pointer
        }
    }

    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        if PointerLock.isLocked || !attachedMice.isEmpty { return }
        let p = g.location(in: self)
        switch g.state {
        case .began:
            mouse(5, p, clicks: 0)
            mouse(1, p)
        case .changed: mouse(6, p)
        case .ended, .cancelled, .failed: mouse(2, p)
        default: break
        }
    }

    @objc private func rightClicked(_ g: UITapGestureRecognizer) {
        if PointerLock.isLocked || !attachedMice.isEmpty { return }
        let p = g.location(in: self)
        mouse(5, p, clicks: 0)
        mouse(3, p)
        mouse(4, p)
    }

    // MARK: Apple Pencil (pressure, tilt, azimuth, barrel roll, hover, double-tap, squeeze)

    func scribbleInteraction(_ interaction: UIScribbleInteraction, shouldBeginAt location: CGPoint) -> Bool {
        false
    }

    private func pencilTilt(altitude: CGFloat, azimuth: CGVector) -> (Double, Double) {
        let mag = cos(altitude) // 0 when upright (pi/2), 1 when flat (0)
        return (Double(azimuth.dx * mag), Double(-azimuth.dy * mag))
    }

    private func pencilTouchParams(_ touch: UITouch, isDown: Bool = false, isUp: Bool = false) -> (pressure: Float, tiltX: Double, tiltY: Double, rotation: Float) {
        let pressure: Float
        if isUp {
            pressure = 0.0
        } else if touch.maximumPossibleForce > 0 {
            let raw = Float(min(max(touch.force / touch.maximumPossibleForce, 0), 1))
            if isDown && raw < 0.01 {
                // On iPadOS, touch.force on frame 0 (touchesBegan) is frequently 0.0 until estimated force updates arrive.
                pressure = 0.15
            } else {
                pressure = raw > 0 ? powf(raw, 0.75) : 0.0
            }
        } else {
            pressure = 1.0
        }
        let (tx, ty) = pencilTilt(altitude: touch.altitudeAngle, azimuth: touch.azimuthUnitVector(in: self))
        var rotation: Float = 0
        if #available(iOS 17.5, *) {
            rotation = Float(touch.rollAngle * 180.0 / .pi)
        }
        return (pressure, tx, ty, rotation)
    }

    private func sendPencilTouch(_ touch: UITouch, type: Int32, clicks: Int32) {
        let p = touch.preciseLocation(in: self)
        moveCursor(to: mac(p))
        let params = pencilTouchParams(touch, isDown: type == 1, isUp: type == 2)
        henge_tl_app_tablet_mouse(type, cursor.x, cursor.y, clicks, activeModifiers,
                                  params.pressure, params.tiltX, params.tiltY, params.rotation, pencilDeviceType)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        var handled = false
        for touch in touches {
            if touch.type == .pencil {
                handled = true
                pencilActive = true
                let p = touch.preciseLocation(in: self)
                moveCursor(to: mac(p))
                if !pencilInProximity {
                    pencilInProximity = true
                    henge_tl_app_tablet_proximity(cursor.x, cursor.y, 1, pencilDeviceType)
                }
                // Always deliver MouseMoved to the touch location before LeftMouseDown so apps like Blender
                // (whose GHOST_EventButton has no coordinates) click/start strokes at the exact Pencil point
                // even on iPads without Apple Pencil Hover.
                let moveParams = pencilTouchParams(touch)
                henge_tl_app_tablet_mouse(5 /* MouseMoved */, cursor.x, cursor.y, 0, activeModifiers,
                                          0, moveParams.tiltX, moveParams.tiltY, moveParams.rotation, pencilDeviceType)
                let now = Date()
                if now.timeIntervalSince(lastPencilTapTime) <= 0.4 &&
                    hypot(p.x - lastPencilTapAt.x, p.y - lastPencilTapAt.y) <= 18 {
                    pencilClickCount += 1
                } else {
                    pencilClickCount = 1
                }
                lastPencilTapTime = now
                lastPencilTapAt = p
                sendPencilTouch(touch, type: 1 /* LeftMouseDown */, clicks: pencilClickCount)
            } else if touch.type == .indirectPointer && !PointerLock.isLocked && henge_tl_app_mouse_locked() == 0 && !attachedMice.isEmpty {
                syncCursorIfWarped()
                if !warpedDuringDrag {
                    lastUIKitPointerTime = CACurrentMediaTime()
                    moveCursor(to: mac(touch.preciseLocation(in: self)))
                }
            }
        }
        if !handled { super.touchesBegan(touches, with: event) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var handled = false
        for touch in touches {
            if touch.type == .pencil {
                handled = true
                let coalesced = event?.coalescedTouches(for: touch) ?? [touch]
                for sample in coalesced {
                    sendPencilTouch(sample, type: 6 /* LeftMouseDragged */, clicks: pencilClickCount)
                }
            } else if touch.type == .indirectPointer && !PointerLock.isLocked && henge_tl_app_mouse_locked() == 0 && !attachedMice.isEmpty {
                syncCursorIfWarped()
                if !warpedDuringDrag {
                    let m = mac(touch.preciseLocation(in: self))
                    if hypot(m.x - cursor.x, m.y - cursor.y) > 0.1 {
                        lastUIKitPointerTime = CACurrentMediaTime()
                        moveCursor(to: m)
                        let (moveType, btn) = activeDragEvent()
                        henge_tl_app_mouse_button(moveType, cursor.x, cursor.y, 0, activeModifiers, btn)
                    }
                }
            }
        }
        if !handled { super.touchesMoved(touches, with: event) }
    }

    override func touchesEstimatedPropertiesUpdated(_ touches: Set<UITouch>) {
        super.touchesEstimatedPropertiesUpdated(touches)
        guard pencilActive else { return }
        for touch in touches where touch.type == .pencil {
            sendPencilTouch(touch, type: 6 /* LeftMouseDragged */, clicks: pencilClickCount)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        var handled = false
        for touch in touches where touch.type == .pencil {
            handled = true
            sendPencilTouch(touch, type: 2 /* LeftMouseUp */, clicks: pencilClickCount)
            pencilActive = false
            if !pencilHoverActive && pencilInProximity {
                pencilInProximity = false
                henge_tl_app_tablet_proximity(cursor.x, cursor.y, 0, pencilDeviceType)
            }
        }
        if !handled { super.touchesEnded(touches, with: event) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        var handled = false
        for touch in touches where touch.type == .pencil {
            handled = true
            sendPencilTouch(touch, type: 2 /* LeftMouseUp */, clicks: pencilClickCount)
            pencilActive = false
            if !pencilHoverActive && pencilInProximity {
                pencilInProximity = false
                henge_tl_app_tablet_proximity(cursor.x, cursor.y, 0, pencilDeviceType)
            }
        }
        if !handled { super.touchesCancelled(touches, with: event) }
    }

    @objc private func pencilHovered(_ g: UIHoverGestureRecognizer) {
        let p = g.location(in: self)
        moveCursor(to: mac(p))
        let (tx, ty) = pencilTilt(altitude: g.altitudeAngle, azimuth: g.azimuthUnitVector(in: self))
        var rotation: Float = 0
        if #available(iOS 17.5, *) {
            rotation = Float(g.rollAngle * 180.0 / .pi)
        }
        switch g.state {
        case .began:
            pencilHoverActive = true
            if !pencilInProximity {
                pencilInProximity = true
                henge_tl_app_tablet_proximity(cursor.x, cursor.y, 1, pencilDeviceType)
            }
            henge_tl_app_tablet_mouse(5 /* MouseMoved */, cursor.x, cursor.y, 0, activeModifiers,
                                      0, tx, ty, rotation, pencilDeviceType)
        case .changed:
            pencilHoverActive = true
            if !pencilActive {
                henge_tl_app_tablet_mouse(5 /* MouseMoved */, cursor.x, cursor.y, 0, activeModifiers,
                                          0, tx, ty, rotation, pencilDeviceType)
            }
        case .ended, .cancelled:
            pencilHoverActive = false
            if pencilInProximity && !pencilActive {
                pencilInProximity = false
                henge_tl_app_tablet_proximity(cursor.x, cursor.y, 0, pencilDeviceType)
            }
        default:
            break
        }
    }

    private func togglePencilEraser() {
        pencilDeviceType = (pencilDeviceType == 1) ? 3 : 1
        henge_tl_app_tablet_proximity(cursor.x, cursor.y, 1, pencilDeviceType)
    }

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        switch UIPencilInteraction.preferredTapAction {
        case .switchEraser, .switchPrevious:
            togglePencilEraser()
        case .ignore:
            break
        default:
            pointerEvent(3)
            pointerEvent(4)
        }
    }

    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard squeeze.phase == .ended else { return }
        if let pose = squeeze.hoverPose {
            moveCursor(to: mac(pose.location))
        }
        switch UIPencilInteraction.preferredSqueezeAction {
        case .switchEraser, .switchPrevious:
            togglePencilEraser()
        case .ignore:
            break
        default:
            pointerEvent(3)
            pointerEvent(4)
        }
    }

    // MARK: the keyboard

    override var canBecomeFirstResponder: Bool { !hasHostedUIViews }
    var hasText: Bool { true }

    func insertText(_ text: String) {
        let held = sticky.flags
        for ch in text {
            var s = String(ch)
            if s == "\n" { key(36, "\r", flags: held); continue }
            let (code, shift) = MacKeys.code(for: ch)
            var flags = held | (shift ? 1 << 17 : 0)
            // With Command or Control held the key's plain character, as AppKit's key equivalents expect (⌘L, ⌃A);
            // Shift held from the row makes a letter a capital.
            if held & (1 << 20 | 1 << 18) != 0 { s = s.lowercased() }
            else if held & (1 << 17) != 0 { s = s.uppercased(); flags |= 1 << 17 }
            key(code, s, flags: flags)
        }
        sticky.clear()
    }

    func deleteBackward() {
        key(51, "\u{7f}", flags: sticky.flags)
        sticky.clear()
    }

    private func key(_ code: UInt16, _ chars: String, flags: UInt = 0) {
        chars.withCString { c in
            henge_tl_app_key(1, code, c, flags)
            henge_tl_app_key(0, code, c, flags)
        }
    }

    /// A hardware keyboard: every key with its Mac key code, held as long as it is held, with its modifiers (Command
    /// shortcuts included). Standalone modifier presses send NSEventTypeFlagsChanged so Shift+MMB / Ctrl+MMB / Alt+LMB
    /// work in Blender and other Mac apps.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if hasHostedUIViews {
            super.pressesBegan(presses, with: event)
            return
        }
        var rest = Set<UIPress>()
        for p in presses {
            guard let k = p.key else { rest.insert(p); continue }
            if let mod = MacKeys.modifierFlag(for: k.keyCode) {
                hwModifierFlags = MacKeys.flags(k.modifierFlags) | mod
                henge_tl_app_flags_changed(activeModifiers)
                continue
            }
            guard let code = MacKeys.hid(k.keyCode) else { rest.insert(p); continue }
            hwModifierFlags = MacKeys.flags(k.modifierFlags)
            henge_tl_app_key(1, code.0, MacKeys.chars(k, code), activeModifiers)
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if hasHostedUIViews {
            super.pressesEnded(presses, with: event)
            return
        }
        var rest = Set<UIPress>()
        for p in presses {
            guard let k = p.key else { rest.insert(p); continue }
            if let mod = MacKeys.modifierFlag(for: k.keyCode) {
                hwModifierFlags = MacKeys.flags(k.modifierFlags) & ~mod
                henge_tl_app_flags_changed(activeModifiers)
                continue
            }
            guard let code = MacKeys.hid(k.keyCode) else { rest.insert(p); continue }
            hwModifierFlags = MacKeys.flags(k.modifierFlags)
            henge_tl_app_key(0, code.0, MacKeys.chars(k, code), activeModifiers)
        }
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if hasHostedUIViews {
            super.pressesCancelled(presses, with: event)
            return
        }
        pressesEnded(presses, with: event)
    }
}

/// Modifiers tapped on the key row: held for the next key, then let go (AppKit's flag bits).
final class MacStickyKeys: ObservableObject {
    @Published private(set) var flags: UInt = 0
    var onChange: ((UInt) -> Void)?
    func toggle(_ flag: UInt) {
        flags ^= flag
        onChange?(flags)
    }
    func clear() {
        if flags != 0 {
            flags = 0
            onChange?(0)
        }
    }
}

/// The row over the iOS keyboard on a Mac app's screen.
struct MacKeyRow: View {
    @ObservedObject var sticky: MacStickyKeys
    let press: (UInt16, String) -> Void
    let hide: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            key("esc", 53, "\u{1b}")
            key("tab", 48, "\t")
            modifier("⌃", 1 << 18, "Control")
            modifier("⌥", 1 << 19, "Option")
            modifier("⇧", 1 << 17, "Shift")
            modifier("⌘", 1 << 20, "Command")
            key("←", 123, "\u{F702}")
            key("↑", 126, "\u{F700}")
            key("↓", 125, "\u{F701}")
            key("→", 124, "\u{F703}")
            Button(action: hide) {
                Image(systemName: "keyboard.chevron.compact.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Desk.text)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Desk.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .accessibilityLabel("Hide Keyboard")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .frame(height: 50)
    }

    private func key(_ label: String, _ code: UInt16, _ chars: String) -> some View {
        Button {
            press(code, chars)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            Text(label)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Desk.text)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Desk.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .accessibilityLabel(label)
    }

    private func modifier(_ symbol: String, _ flag: UInt, _ name: String) -> some View {
        let on = sticky.flags & flag != 0
        return Button {
            sticky.toggle(flag)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            Text(symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(on ? Color.white : Desk.text)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(on ? Desk.accent : Desk.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .accessibilityLabel(name)
    }
}

/// The Mac's key codes (Carbon's kVK_ values) for what the iOS keyboard types.
enum MacKeys {
    private static let ansi: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "\t": 48, " ": 49, "`": 50,
    ]
    private static let shifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0", "_": "-",
        "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    static func code(for ch: Character) -> (UInt16, Bool) {
        if let c = ansi[ch] { return (c, false) }
        if ch.isUppercase, let lower = ch.lowercased().first, let c = ansi[lower] { return (c, true) }
        if let base = shifted[ch], let c = ansi[base] { return (c, true) }
        return (0, false)
    }

    /// Keys whose characters are not what they print: arrows, escape, return, delete, tab, function and page keys
    /// (AppKit's NSUpArrowFunctionKey and friends).
    static let special: [UIKeyboardHIDUsage: (UInt16, String)] = [
        .keyboardLeftArrow: (123, "\u{F702}"), .keyboardRightArrow: (124, "\u{F703}"), .keyboardDownArrow: (125, "\u{F701}"),
        .keyboardUpArrow: (126, "\u{F700}"), .keyboardEscape: (53, "\u{1b}"), .keyboardReturnOrEnter: (36, "\r"),
        .keypadEnter: (76, "\u{3}"), .keyboardDeleteOrBackspace: (51, "\u{7f}"), .keyboardTab: (48, "\t"),
        .keyboardDeleteForward: (117, "\u{F728}"), .keyboardHome: (115, "\u{F729}"), .keyboardEnd: (119, "\u{F72B}"),
        .keyboardPageUp: (116, "\u{F72C}"), .keyboardPageDown: (121, "\u{F72D}"),
        .keyboardF1: (122, "\u{F704}"), .keyboardF2: (120, "\u{F705}"), .keyboardF3: (99, "\u{F706}"), .keyboardF4: (118, "\u{F707}"),
        .keyboardF5: (96, "\u{F708}"), .keyboardF6: (97, "\u{F709}"), .keyboardF7: (98, "\u{F70A}"), .keyboardF8: (100, "\u{F70B}"),
        .keyboardF9: (101, "\u{F70C}"), .keyboardF10: (109, "\u{F70D}"), .keyboardF11: (103, "\u{F70E}"), .keyboardF12: (111, "\u{F70F}"),
    ]

    /// Printing keys by position (US layout positions, as the Mac's key codes are): letters, digits, punctuation, space.
    private static let printing: [UIKeyboardHIDUsage: UInt16] = [
        .keyboardA: 0, .keyboardS: 1, .keyboardD: 2, .keyboardF: 3, .keyboardH: 4, .keyboardG: 5, .keyboardZ: 6, .keyboardX: 7,
        .keyboardC: 8, .keyboardV: 9, .keyboardB: 11, .keyboardQ: 12, .keyboardW: 13, .keyboardE: 14, .keyboardR: 15,
        .keyboardY: 16, .keyboardT: 17, .keyboard1: 18, .keyboard2: 19, .keyboard3: 20, .keyboard4: 21, .keyboard6: 22,
        .keyboard5: 23, .keyboardEqualSign: 24, .keyboard9: 25, .keyboard7: 26, .keyboardHyphen: 27, .keyboard8: 28,
        .keyboard0: 29, .keyboardCloseBracket: 30, .keyboardO: 31, .keyboardU: 32, .keyboardOpenBracket: 33, .keyboardI: 34,
        .keyboardP: 35, .keyboardL: 37, .keyboardJ: 38, .keyboardQuote: 39, .keyboardK: 40, .keyboardSemicolon: 41,
        .keyboardBackslash: 42, .keyboardComma: 43, .keyboardSlash: 44, .keyboardN: 45, .keyboardM: 46, .keyboardPeriod: 47,
        .keyboardSpacebar: 49, .keyboardGraveAccentAndTilde: 50,
    ]

    /// A hardware key's Mac key code and fixed characters (empty: the key's own), or nil for keys not passed on
    /// (modifiers alone, media keys).
    static func hid(_ usage: UIKeyboardHIDUsage) -> (UInt16, String)? {
        if let s = special[usage] { return s }
        if let c = printing[usage] { return (c, "") }
        return nil
    }

    static func chars(_ k: UIKey, _ code: (UInt16, String)) -> String {
        if !code.1.isEmpty { return code.1 }
        // With Command (or Control) held, the plain character, as AppKit's key equivalents expect.
        if k.modifierFlags.contains(.command) || k.modifierFlags.contains(.control) { return k.charactersIgnoringModifiers }
        return k.characters
    }

    static func modifierFlag(for usage: UIKeyboardHIDUsage) -> UInt? {
        switch usage {
        case .keyboardCapsLock: return 1 << 16
        case .keyboardLeftShift, .keyboardRightShift: return 1 << 17
        case .keyboardLeftControl, .keyboardRightControl: return 1 << 18
        case .keyboardLeftAlt, .keyboardRightAlt: return 1 << 19
        case .keyboardLeftGUI, .keyboardRightGUI: return 1 << 20
        default: return nil
        }
    }

    static func flags(_ m: UIKeyModifierFlags) -> UInt {
        var f: UInt = 0
        if m.contains(.alphaShift) { f |= 1 << 16 }
        if m.contains(.shift) { f |= 1 << 17 }
        if m.contains(.control) { f |= 1 << 18 }
        if m.contains(.alternate) { f |= 1 << 19 }
        if m.contains(.command) { f |= 1 << 20 }
        return f
    }
}

final class MacScreenHostVC: UIViewController {
    let screenView = MacScreenUIView()
    override func loadView() {
        view = screenView
        screenView.onCursorStateChange = { [weak self] in
            if #available(iOS 14.0, *) { self?.setNeedsUpdateOfPrefersPointerLocked() }
        }
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if screenView.canBecomeFirstResponder {
            _ = screenView.becomeFirstResponder()
        }
        PointerLock.set(henge_tl_app_mouse_locked() != 0)
        if #available(iOS 14.0, *) { setNeedsUpdateOfPrefersPointerLocked() }
    }
    override var prefersPointerLocked: Bool { PointerLock.isWanted }
}

struct MacScreenView: UIViewControllerRepresentable {
    let screen: CGSize
    var isMinimized: Bool = false
    final class Coordinator {
        var screen: CGSize?
        var minimized: Bool?
    }
    func makeCoordinator() -> Coordinator {
        let c = Coordinator()
        c.screen = screen
        c.minimized = isMinimized
        return c
    }
    func makeUIViewController(context: Context) -> MacScreenHostVC {
        let vc = MacScreenHostVC()
        vc.screenView.screen = screen
        MacScreenHub.shared.view = vc.screenView
        return vc
    }
    func updateUIViewController(_ vc: MacScreenHostVC, context: Context) {
        let c = context.coordinator
        vc.view.isHidden = isMinimized
        vc.view.isUserInteractionEnabled = !isMinimized
        if c.screen != screen {
            c.screen = screen
            vc.screenView.screen = screen
            vc.screenView.setNeedsLayout()
            if !isMinimized { vc.screenView.refresh() }
        }
        if c.minimized != isMinimized {
            c.minimized = isMinimized
            if !isMinimized { vc.screenView.refresh() }
        }
    }
}

/// The app's menu bar menus (a Mac app's menu bar has no place on the phone), as an iOS menu: built afresh each time
/// it opens, so items are enabled, ticked and filled in as the app has them then.
struct MacMenuButton: UIViewRepresentable {
    func makeUIView(context: Context) -> UIButton {
        var c = UIButton.Configuration.plain()
        c.image = UIImage(systemName: "menubar.rectangle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium))
        c.baseForegroundColor = UIColor.white.withAlphaComponent(0.9)
        c.background.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        c.background.cornerRadius = 19
        c.contentInsets = .zero
        let b = UIButton(configuration: c)
        b.showsMenuAsPrimaryAction = true
        b.menu = UIMenu(children: [UIDeferredMenuElement.uncached { done in done(MacMenuButton.elements()) }])
        return b
    }

    func updateUIView(_ b: UIButton, context: Context) {}

    static func elements() -> [UIMenuElement] {
        guard let raw = henge_tl_app_main_menu(),
              let items = Unmanaged<NSArray>.fromOpaque(raw).takeRetainedValue() as? [[String: Any]], !items.isEmpty else {
            return [UIAction(title: L10n.text("This app has no menu bar items"), attributes: .disabled) { _ in }]
        }
        return build(items)
    }

    /// Items as iOS menu elements; a Mac menu's separators become iOS's inline groups.
    private static func build(_ items: [[String: Any]]) -> [UIMenuElement] {
        var groups: [[UIMenuElement]] = [[]]
        for it in items {
            if it["separator"] as? Bool == true {
                groups.append([])
                continue
            }
            let title = it["title"] as? String ?? ""
            let path = (it["path"] as? [NSNumber] ?? []).map { Int32(truncating: $0) }
            if let kids = it["children"] as? [[String: Any]] {
                groups[groups.count - 1].append(UIMenu(title: title, children: build(kids)))
                continue
            }
            let enabled = it["enabled"] as? Bool ?? true
            let state = it["state"] as? Int ?? 0
            let a = UIAction(title: title, attributes: enabled ? [] : .disabled,
                             state: state > 0 ? .on : state < 0 ? .mixed : .off) { _ in
                path.withUnsafeBufferPointer { henge_tl_app_menu_choose($0.baseAddress, Int32(path.count)) }
            }
            groups[groups.count - 1].append(a)
        }
        let filled = groups.filter { !$0.isEmpty }
        if filled.count == 1 { return filled[0] }
        return filled.map { UIMenu(title: "", options: .displayInline, children: $0) }
    }
}

/// Where Henge's AppKit's "a window changed" lands (a C callback, on the main thread).
final class MacScreenHub {
    static let shared = MacScreenHub()
    weak var view: MacScreenUIView?
}

/// Samples guest FPS, physical RAM footprint, available memory before Jetsam, and thermal state for the live HUD.
final class MacAppFPS: ObservableObject {
    @Published var fps = 0
    @Published var usedMB: Double = 0
    @Published var availMB: Double = 0
    @Published var thermal: ProcessInfo.ThermalState = .nominal
    private var timer: Timer?
    private var lastCount: UInt64 = 0
    private var lastTime: CFTimeInterval = 0

    func setActive(_ on: Bool) {
        if on {
            guard timer == nil else { return }
            lastCount = henge_tl_frame_count()
            lastTime = CACurrentMediaTime()
            sampleMemoryAndThermal()
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.sample() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else {
            timer?.invalidate()
            timer = nil
            fps = 0
        }
    }

    private func sampleMemoryAndThermal() {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if kr == KERN_SUCCESS {
            usedMB = Double(info.phys_footprint) / 1_048_576.0
        }
        availMB = Double(os_proc_available_memory()) / 1_048_576.0
        thermal = ProcessInfo.processInfo.thermalState
    }

    private func sample() {
        let now = CACurrentMediaTime()
        let count = henge_tl_frame_count()
        let dt = now - lastTime
        guard dt >= 0.1 else { return }
        let delta = count >= lastCount ? count - lastCount : 0
        fps = Int((Double(delta) / dt).rounded())
        lastCount = count
        lastTime = now
        sampleMemoryAndThermal()
    }

    deinit { timer?.invalidate() }
}

/// Its own view so the half-second HUD publication only invalidates this badge, not MacAppScreen
/// (removing and re-adding the guest's window layers on every tick detaches CAMetalLayer).
private struct MacFPSOverlay: View {
    @StateObject private var meter = MacAppFPS()

    private static func fmtMem(_ mb: Double) -> String {
        if mb >= 1024 { return String(format: "%.1fG", mb / 1024.0) }
        return String(format: "%.0fM", mb)
    }

    private var memColor: Color {
        if meter.availMB > 0 && meter.availMB < 512 { return .red }
        if meter.availMB > 0 && meter.availMB < 1024 { return .orange }
        return .white.opacity(0.92)
    }

    private var thermalInfo: (label: String, icon: String, color: Color) {
        switch meter.thermal {
        case .nominal: return ("Cool", "thermometer.low", .green)
        case .fair: return ("Warm", "thermometer.medium", .yellow)
        case .serious: return ("Hot", "thermometer.high", .orange)
        case .critical: return ("Crit", "flame.fill", .red)
        @unknown default: return ("Cool", "thermometer.medium", .gray)
        }
    }

    var body: some View {
        let th = thermalInfo
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Circle()
                    .fill(meter.fps >= 30 ? Color.green : (meter.fps > 0 ? Color.yellow : Color.gray))
                    .frame(width: 6, height: 6)
                Text("\(meter.fps) FPS")
                    .foregroundStyle(.white)
            }

            Rectangle()
                .fill(.white.opacity(0.22))
                .frame(width: 1, height: 11)

            Text("\(Self.fmtMem(meter.usedMB)) / \(Self.fmtMem(meter.availMB)) free")
                .foregroundStyle(memColor)

            Rectangle()
                .fill(.white.opacity(0.22))
                .frame(width: 1, height: 11)

            HStack(spacing: 3) {
                Image(systemName: th.icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(th.label)
            }
            .foregroundStyle(th.color)
        }
        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.66), in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.75))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.leading, 14)
        .padding(.top, 14)
        .allowsHitTesting(false)
        .onAppear { meter.setActive(true) }
        .onDisappear { meter.setActive(false) }
    }
}

/// The full-screen place a windowed Mac app runs in: loads it, enters its main, shows its windows.
struct MacAppScreen: View {
    let app: MacApp
    var isMinimized: Bool = false
    var onMinimize: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var interfaceLocale
    @State private var status = "Loading…"
    @State private var loadFailure: String?
    @State private var started = false
    @State private var trackpad = UserDefaults.standard.object(forKey: MacScreenUIView.trackpadKey) as? Bool ?? false
    @State private var hudHidden = false
    @State private var showFolders = false
    @AppStorage("henge.tl.resAuto") private var resAuto = true
    @AppStorage("henge.tl.resW") private var resW = 0
    @AppStorage("henge.tl.resH") private var resH = 0
    @AppStorage("henge.tl.resRetina") private var resRetina = false
    @AppStorage("henge.tl.showFPS") private var showFPS = false

    private static func activeDisplayScreen() -> UIScreen {
        for scene in UIApplication.shared.connectedScenes {
            if let ws = scene as? UIWindowScene, ws.activationState == .foregroundActive {
                return ws.screen
            }
        }
        if let ext = UIScreen.screens.first(where: { $0 !== UIScreen.main }) {
            return ext
        }
        return UIScreen.main
    }

    private var screen: CGSize {
        if resAuto { return MacAppScreen.screenSize() }
        let nb = MacAppScreen.activeDisplayScreen().nativeBounds
        let defW = max(640, (Int((max(nb.width, nb.height) * 0.5).rounded()) / 2) * 2)
        let defH = max(480, (Int((min(nb.width, nb.height) * 0.5).rounded()) / 2) * 2)
        let w = resW > 0 ? resW : defW
        let h = resH > 0 ? resH : defH
        return CGSize(width: CGFloat(max(640, min(5120, w))), height: CGFloat(max(480, min(3200, h))))
    }

    private var screenScale: CGFloat {
        let active = MacAppScreen.activeDisplayScreen()
        return resAuto ? min(active.scale, 2) : (resRetina ? 2.0 : 1.0)
    }

    /// The Mac's screen in points: matches the active display's current bounds so apps fill the screen
    /// edge-to-edge without black letterbox bars in portrait, landscape, Split View, or external display.
    static func screenSize() -> CGSize {
        let active = activeDisplayScreen()
        let b = active.bounds.size
        let isExternal = (active !== UIScreen.main)
        let zoom: CGFloat = (isExternal || UIDevice.current.userInterfaceIdiom == .pad) ? 1.0 : 1.25
        return CGSize(width: max(320, (b.width * zoom).rounded()), height: max(320, (b.height * zoom).rounded()))
    }

    var body: some View {
        let _ = interfaceLocale
        ZStack(alignment: .topLeading) {
            MacScreenView(screen: screen, isMinimized: isMinimized).ignoresSafeArea()
            if loadFailure == nil {
                Group {
                    if hudHidden {
                        HStack(spacing: 8) {
                            if let onMinimize {
                                Button {
                                    PointerLock.set(false)
                                    MacScreenHub.shared.view?.endEditing(true)
                                    MacScreenHub.shared.view?.resignFirstResponder()
                                    onMinimize()
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "chevron.left")
                                        Text("MacRunner")
                                    }
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(.black.opacity(0.55), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) { hudHidden = false }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.8))
                                    .frame(width: 30, height: 30)
                                    .background(.black.opacity(0.45), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.text("Show Controls"))
                        }
                    } else {
                        HStack(spacing: 10) {
                            if let onMinimize {
                                Button {
                                    PointerLock.set(false)
                                    MacScreenHub.shared.view?.endEditing(true)
                                    MacScreenHub.shared.view?.resignFirstResponder()
                                    onMinimize()
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "chevron.left")
                                            .font(.system(size: 13, weight: .bold))
                                        Text("MacRunner")
                                            .font(.system(size: 13, weight: .semibold))
                                    }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14).padding(.vertical, 9)
                                    .background(.black.opacity(0.65), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(L10n.text("Return to MacRunner"))
                            }
                            Button {
                                trackpad.toggle()
                                MacScreenHub.shared.view?.trackpad = trackpad
                            } label: {
                                Image(systemName: trackpad ? "cursorarrow" : "hand.point.up.left")
                                    .font(.system(size: 15, weight: .medium)).foregroundStyle(.white.opacity(0.9))
                                    .frame(width: 38, height: 38).background(.black.opacity(0.55), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(trackpad ? L10n.text("Trackpad Mode") : L10n.text("Direct Touch Mode"))
                            MacMenuButton().frame(width: 38, height: 38)
                            Button {
                                PointerLock.set(false)
                                MacScreenHub.shared.view?.endEditing(true)
                                MacScreenHub.shared.view?.resignFirstResponder()
                                showFolders = true
                            } label: {
                                Image(systemName: "folder.badge.plus")
                                    .font(.system(size: 15, weight: .medium)).foregroundStyle(.white.opacity(0.9))
                                    .frame(width: 38, height: 38).background(.black.opacity(0.55), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.text("iPad Folders & Files"))
                            Button { MacScreenHub.shared.view?.toggleKeyboard() } label: {
                                Image(systemName: "keyboard").font(.system(size: 15, weight: .medium)).foregroundStyle(.white.opacity(0.9))
                                    .frame(width: 38, height: 38).background(.black.opacity(0.55), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.text("Keyboard"))
                            Button {
                                showFPS.toggle()
                            } label: {
                                Image(systemName: "speedometer")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(showFPS ? Color.green : Color.white.opacity(0.9))
                                    .frame(width: 38, height: 38).background(.black.opacity(0.55), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.text(showFPS ? "Hide FPS Counter" : "Show FPS Counter"))
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) { hudHidden = true }
                            } label: {
                                Image(systemName: "eye.slash").font(.system(size: 14, weight: .medium)).foregroundStyle(.white.opacity(0.85))
                                    .frame(width: 34, height: 34).background(.black.opacity(0.55), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.text("Hide Controls"))
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 18)
                .padding(.bottom, 18)
                .zIndex(100)
            }
            if showFPS {
                MacFPSOverlay()
                    .zIndex(101)
            }
            if showFolders {
                MacInAppFoldersOverlay(appName: app.name) {
                    showFolders = false
                }
                .zIndex(200)
            }
            if let loadFailure {
                ZStack {
                    Color.black.opacity(0.65).ignoresSafeArea()
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L10n.text("Unable to Open App"))
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                        Text(loadFailure)
                            .font(.system(size: 14))
                            .foregroundStyle(.white.opacity(0.8))
                        Button(L10n.text("Close")) {
                            if let onClose { onClose() } else { dismiss() }
                        }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(20)
                    .frame(maxWidth: 380, alignment: .leading)
                    .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .padding(24)
                }
            } else if !started || !status.isEmpty {
                Text(L10n.text(status))
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.black.opacity(0.55), in: Capsule()).padding(16)
            }
        }
        .statusBarHidden(!isMinimized)
        .task { await start() }
        .onDisappear { PointerLock.set(false) }
    }

    private func start() async {
        guard !started else { return }
        started = true
        MacLinkedFoldersStore.shared.prepare()
        // 2x at most: the Mac's screen is shown scaled down to fit, and the app draws in software
        henge_tl_app_set_screen(screen.width, screen.height, screenScale)
        HengeLog.log("macapps", "screen \(Int(screen.width))x\(Int(screen.height)) scale=\(screenScale) auto=\(resAuto)")
        henge_tl_app_on_change { MacScreenHub.shared.view?.refresh() }
        let path = app.url.path
        HengeLog.log("macapps", "opening \(app.name) with windows (\(path))")
        let failure: String? = await Task.detached(priority: .userInitiated) {
            var err = [CChar](repeating: 0, count: 512)
            return henge_tl_app_load(path, &err, err.count) == 0 ? nil : String(cString: err)
        }.value
        if let failure {
            HengeLog.log("macapps", "could not load \(app.name): \(failure)")
            loadFailure = failure
            status = ""
            return
        }
        status = "Starting…"
        henge_tl_app_run_soon { rc in
            HengeLog.log("macapps", "the app's main returned \(rc)")
        }
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        status = ""
    }
}

private enum MacInAppPickerMode: Identifiable {
    case linkFolder
    case importFile

    var id: Int {
        switch self {
        case .linkFolder: return 1
        case .importFile: return 2
        }
    }

    var types: [UTType] {
        switch self {
        case .linkFolder: return [.folder]
        case .importFile: return [.item]
        }
    }
}

private struct MacInAppFoldersOverlay: View {
    let appName: String
    let onClose: () -> Void
    @ObservedObject private var store = MacLinkedFoldersStore.shared
    @State private var pickerMode: MacInAppPickerMode?
    @State private var copiedID: String?

    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            VStack(spacing: 0) {
                HStack {
                    Label("iPad Folders & Files", systemImage: "folder.badge.plus")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button("Done") { onClose() }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .background(Color.accentColor, in: Capsule())
                        .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)

                Divider().overlay(Color.white.opacity(0.12))

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Grant \(appName) access to any iPad folder (On My iPad, Downloads, iCloud Drive, or USB drives). Linked folders appear under Volumes, System, and iPad Folders inside File → Open.")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.75))

                        HStack(spacing: 10) {
                            Button {
                                pickerMode = .linkFolder
                            } label: {
                                Label("Link iPad Folder", systemImage: "folder.badge.plus")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(Color.accentColor, in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                pickerMode = .importFile
                            } label: {
                                Label("Import File", systemImage: "doc.badge.plus")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 11)
                                    .background(Color.white.opacity(0.16), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        if let notice = store.lastNotice {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                Text(notice).font(.system(size: 12)).foregroundStyle(.white.opacity(0.9))
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.green.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        if let err = store.lastError {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                Text(err).font(.system(size: 12)).foregroundStyle(.white.opacity(0.9))
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Built-in MacRunner Folder")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.55))
                            folderRow(
                                id: "files",
                                title: "MacRunner Files",
                                subtitle: "Files app › On My iPad › MacRunner › Files",
                                path: MacLinkedFoldersStore.filesFolder.path,
                                removableBadge: nil,
                                onRemove: nil
                            )
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Linked iPad Folders (\(store.folders.count))")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.55))
                            if store.folders.isEmpty {
                                Text("No iPad folders linked yet. Tap “Link iPad Folder” above to allow \(appName) to open folders outside MacRunner.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.white.opacity(0.6))
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            } else {
                                ForEach(store.folders) { folder in
                                    folderRow(
                                        id: folder.id.uuidString,
                                        title: folder.name,
                                        subtitle: folder.url.path,
                                        path: folder.url.path,
                                        removableBadge: folder.isPersistent ? nil : "Session",
                                        onRemove: { store.unlinkFolder(folder) }
                                    )
                                }
                            }
                        }

                        Text("Tip: If Blender's File Browser is already open, reopen File → Open or open “iPad Folders” to see newly linked folders.")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .padding(20)
                }
            }
            .frame(maxWidth: 480, maxHeight: 540)
            .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 28, y: 12)
            .padding(24)
        }
        .sheet(item: $pickerMode) { mode in
            MacDocumentPickerSheet(
                contentTypes: mode.types,
                onPick: { url in
                    pickerMode = nil
                    switch mode {
                    case .linkFolder:
                        store.linkFolder(url)
                    case .importFile:
                        store.importDocumentFile(url)
                    }
                },
                onCancel: {
                    pickerMode = nil
                }
            )
            .ignoresSafeArea()
        }
    }

    private func folderRow(
        id: String,
        title: String,
        subtitle: String,
        path: String,
        removableBadge: String?,
        onRemove: (() -> Void)?
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: onRemove == nil ? "folder.fill" : "externaldrive.fill.badge.checkmark")
                .font(.system(size: 16))
                .foregroundStyle(Color.accentColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let removableBadge {
                        Text(removableBadge)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.orange.opacity(0.2), in: Capsule())
                    }
                }
                Text(subtitle)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button {
                UIPasteboard.general.string = path
                copiedID = id
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if copiedID == id { copiedID = nil }
                }
            } label: {
                Image(systemName: copiedID == id ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 13))
                    .foregroundStyle(copiedID == id ? .green : .white.opacity(0.8))
                    .frame(width: 30, height: 30)
                    .background(Color.white.opacity(0.1), in: Circle())
            }
            .buttonStyle(.plain)
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "trash")
                        .font(.system(size: 13))
                        .foregroundStyle(.red.opacity(0.9))
                        .frame(width: 30, height: 30)
                        .background(Color.red.opacity(0.15), in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(11)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

private struct MacSaveFilenamePromptView: View {
    let title: String
    let folderName: String
    let saveLabel: String
    @State var filename: String
    let onCancel: () -> Void
    let onSave: (String) -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { onCancel() }

            VStack(alignment: .leading, spacing: 14) {
                Text(title)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.primary)

                if !folderName.isEmpty {
                    Text("Folder: \(folderName)")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                TextField("File name", text: $filename)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                    .submitLabel(.done)
                    .focused($isFocused)
                    .onSubmit { onSave(filename) }

                HStack(spacing: 12) {
                    Spacer()
                    Button("Cancel", role: .cancel) {
                        onCancel()
                    }
                    .buttonStyle(.bordered)

                    Button(saveLabel) {
                        onSave(filename)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(maxWidth: 380)
            .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: 24, y: 10)
            .padding(24)
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                isFocused = true
            }
        }
    }
}

private func macRunnerTopViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let activeScene = scenes.first(where: { $0.activationState == .foregroundActive })
        ?? scenes.first(where: { $0.activationState == .foregroundInactive })
        ?? scenes.first
    let keyWin = activeScene?.windows.first(where: { $0.isKeyWindow })
        ?? activeScene?.windows.first(where: { !$0.isHidden })
    var vc = keyWin?.rootViewController
    while let presented = vc?.presentedViewController, !presented.isBeingDismissed {
        vc = presented
    }
    return vc
}

@_cdecl("henge_ios_prompt_save_filename")
public func henge_ios_prompt_save_filename(
    _ titlePtr: UnsafePointer<CChar>?,
    _ folderPtr: UnsafePointer<CChar>?,
    _ defaultNamePtr: UnsafePointer<CChar>?,
    _ saveLabelPtr: UnsafePointer<CChar>?,
    _ callback: @escaping @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void,
    _ context: UnsafeMutableRawPointer?
) {
    let title = titlePtr.map { String(cString: $0) } ?? "Save As"
    let folder = folderPtr.map { String(cString: $0) } ?? ""
    let defaultName = defaultNamePtr.map { String(cString: $0) } ?? "Untitled"
    let saveLabel = saveLabelPtr.map { String(cString: $0) } ?? "Save"

    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
        guard let presenter = macRunnerTopViewController() else {
            defaultName.withCString { callback($0, context) }
            return
        }
        var completed = false
        var hostRef: UIHostingController<MacSaveFilenamePromptView>?
        let finish: (String?) -> Void = { result in
            guard !completed else { return }
            completed = true
            hostRef?.dismiss(animated: false) {
                if let result {
                    result.withCString { callback($0, context) }
                } else {
                    callback(nil, context)
                }
            }
        }
        let view = MacSaveFilenamePromptView(
            title: title,
            folderName: folder,
            saveLabel: saveLabel,
            filename: defaultName,
            onCancel: { finish(nil) },
            onSave: { name in finish(name) }
        )
        let host = UIHostingController(rootView: view)
        host.modalPresentationStyle = .overFullScreen
        host.view.backgroundColor = .clear
        hostRef = host
        presenter.present(host, animated: false)
    }
}

