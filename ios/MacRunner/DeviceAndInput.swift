import SwiftUI
import UIKit
import GameController

/// Shared folder exposed to Mac apps in Documents/Shared.
enum Sharing {
    static var folder: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("Shared", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// Host device capabilities and display geometry.
enum Device {
    static let isPad = UIDevice.current.userInterfaceIdiom == .pad
    static let name = isPad ? "iPad" : "iPhone"

    static var fittingScreen: (width: Int, height: Int) {
        let size = UIScreen.main.bounds.size
        let shape = max(size.width, size.height) / max(min(size.width, size.height), 1)
        return (1920, min(max(Int((1920 / shape / 8).rounded()) * 8, 1080), 1440))
    }

    static var performanceScreen: (width: Int, height: Int) {
        let fit = fittingScreen
        return (1600, Int((Double(fit.height) * 5 / 6 / 8).rounded()) * 8)
    }

    static var retinaScreen: (width: Int, height: Int) {
        let n = UIScreen.main.nativeBounds.size
        return (Int(max(n.width, n.height)) / 8 * 8, Int(min(n.width, n.height)) / 8 * 8)
    }

    static var physicalMemoryGB: Int {
        Int((ProcessInfo.processInfo.physicalMemory + (512 << 20)) >> 30)
    }

    static var memoryBudget: GuestRAMBudget {
        GuestRAMBudget(
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            jitCacheMB: JITBootstrap.jitBytes >> 20
        )
    }

    static var adaptiveGuestRAMMB: Int { memoryBudget.allPhysicalRAMMB }
    static var suggestedRAMGB: Int { adaptiveGuestRAMMB / 1024 }

    static let memoryChoices = 1...16
    static let memoryChoicesMB = GuestRAMBudget.portableRAMRange

    static var quickRAMChoicesGB: [Int] {
        let choices = physicalMemoryGB >= 14 ? [4, 6, 8, 12]
            : physicalMemoryGB >= 10 ? [4, 6, 8]
            : physicalMemoryGB >= 7 ? [2, 4, 6]
            : [2, 3, 4]
        return choices.filter { memoryChoices.contains($0) }
    }

    static var modelIdentifier: String { HengeLog.deviceModel }
    static var marketingName: String { DeviceIdentity.name(modelIdentifier) }
    static var chipName: String? { DeviceIdentity.chip(modelIdentifier) }
}

/// Pointer lock helper for hardware mice and trackpads on iPadOS.
enum PointerLock {
    private static var wanted = false
    private static var patched: Set<ObjectIdentifier> = []
    static var isWanted: Bool { wanted }
    static var isLocked: Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.contains { $0.pointerLockState?.isLocked == true }
    }

    static func set(_ on: Bool) {
        wanted = on
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        for window in windows {
            var vc = window.rootViewController
            while let current = vc {
                let kind: AnyClass = type(of: current)
                if patched.insert(ObjectIdentifier(kind)).inserted {
                    let answer: @convention(block) (UIViewController) -> Bool = { _ in wanted }
                    class_replaceMethod(kind, #selector(getter: UIViewController.prefersPointerLocked), imp_implementationWithBlock(answer), "B@:")
                }
                current.setNeedsUpdateOfPrefersPointerLocked()
                vc = current.presentedViewController
            }
        }
    }

    static var refused: Bool {
        guard Device.isPad, wanted, GCMouse.current != nil else { return false }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.filter { $0.activationState == .foregroundActive }
        return !scenes.isEmpty && !scenes.contains { $0.pointerLockState?.isLocked == true }
    }
}
