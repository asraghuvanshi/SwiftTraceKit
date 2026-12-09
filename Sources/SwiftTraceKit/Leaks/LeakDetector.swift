//
//  LeakDetector.swift
//  SwiftTraceKit
//
//  Detects objects that stay alive after the screen that owned them closed.
//
//  The technique: when a screen closes, keep a weak reference to its objects
//  and check again a little later. If the weak reference is still set,
//  something (usually a retain cycle through a closure, a delegate declared
//  `strong`, a timer or a notification observer) is keeping it alive.
//
//  Three ways to feed objects in:
//    - UIKit: view controllers declared in your app (and their root views)
//      are checked automatically when they are popped, dismissed, removed
//      with popToRoot / popTo / setViewControllers, or replaced as a window's
//      root (see ViewControllerLeakTracking).
//    - SwiftUI: `.traceLeaks(of: viewModel)` checks an object when the view
//      leaves the hierarchy (see LeakTrackingModifier).
//    - Anywhere: `SwiftTrace.expectDeallocation(of:)`.
//

import Foundation
import ObjectiveC
import UIKit

@MainActor
final class LeakDetector {

    /// Objects currently waiting for their check, to avoid scheduling the
    /// same object twice when several triggers fire together.
    ///
    /// Keyed by address, with a weak reference to tell a live entry from a
    /// stale one: once an object is freed, a new object can be allocated at
    /// the same address and must still be checked.
    private var pending: [ObjectIdentifier: WeakRef] = [:]

    /// Objects already reported, so a leaked object is reported once.
    private var reported: [ObjectIdentifier: WeakRef] = [:]

    /// How long a reported object keeps being watched. If it is released
    /// within this window the report is replaced by a "slow release" note,
    /// because the object was held too long but did not leak.
    private let lateReleaseWindow: TimeInterval = 30

    /// Incremented by `reset()`. Checks scheduled before a reset compare it
    /// and stop, so nothing is reported into a later session.
    private var generation = 0

    /// Drops every pending check and report. Called when tracing stops.
    func reset() {
        generation += 1
        pending.removeAll()
        reported.removeAll()
    }

    func expectDeallocation(of object: AnyObject, name: String, screen: String, delay: TimeInterval? = nil) {
        expectDeallocation(of: WeakRef(object), name: name, screen: screen, owner: nil, delay: delay)
    }

    /// - Parameter owner: An object checked in the same pass that keeps this
    ///   one alive by design (for example the controller that owns a view).
    ///   When the owner is still alive at check time, only the owner is
    ///   reported, so one retain cycle produces one report instead of many.
    func expectDeallocation(
        of reference: WeakRef,
        name: String,
        screen: String,
        owner: WeakRef? = nil,
        delay: TimeInterval? = nil
    ) {
        let engine = TraceEngine.shared
        guard engine.isRunning, let object = reference.object else { return }

        let id = ObjectIdentifier(object)
        reported = reported.filter { $0.value.object != nil }
        if pending[id]?.object != nil || reported[id] != nil { return }
        pending[id] = reference

        let wait = max(0.1, delay ?? engine.configuration.thresholds.leakCheckDelay)
        let generation = generation
        Task { @MainActor [weak self] in
            // First check: most objects are gone by now. Second check:
            // transitions, SwiftUI's view caches and in-flight async work can
            // legitimately keep an object around a bit longer.
            try? await Task.sleep(for: .seconds(wait))
            if reference.object != nil {
                try? await Task.sleep(for: .seconds(wait))
            }

            guard let self, self.generation == generation else { return }
            // Only clear our own entry; the address may already belong to a
            // newer object that was scheduled in the meantime.
            if self.pending[id] === reference {
                self.pending[id] = nil
            }
            guard reference.object != nil else { return }
            if let owner, owner.object != nil { return }

            let key = "leak|\(UInt(bitPattern: id.hashValue))"
            self.reportLeak(reference: reference, id: id, key: key, name: name, screen: screen, after: wait * 2)
            await self.watchForLateRelease(
                reference, key: key, name: name, screen: screen,
                start: wait * 2, step: wait, generation: generation
            )
        }
    }

    private func reportLeak(
        reference: WeakRef,
        id: ObjectIdentifier,
        key: String,
        name: String,
        screen: String,
        after seconds: TimeInterval
    ) {
        reported[id] = reference
        TraceEngine.shared.issues.report(
            .memoryLeak,
            severity: .critical,
            title: "Possible memory leak: \(name)",
            message: "\(name) from \"\(screen)\" is still in memory \(Int(seconds.rounded())) s after the screen "
                + "closed. Common causes: closures capturing self strongly, strong delegates, timers, "
                + "Combine subscriptions or notification observers that are never removed.",
            screen: screen,
            key: key
        )
    }

    /// Keeps polling a reported object. If it goes away within
    /// `lateReleaseWindow`, the leak report is withdrawn and replaced by an
    /// informational note, which removes the most common false positive.
    private func watchForLateRelease(
        _ reference: WeakRef,
        key: String,
        name: String,
        screen: String,
        start: TimeInterval,
        step: TimeInterval,
        generation: Int
    ) async {
        var elapsed = start
        while elapsed < lateReleaseWindow {
            try? await Task.sleep(for: .seconds(step))
            elapsed += step
            guard self.generation == generation else { return }
            guard reference.object == nil else { continue }

            let issues = TraceEngine.shared.issues
            issues.withdraw(key: key)
            issues.report(
                .memoryLeak,
                severity: .info,
                title: "Slow release: \(name)",
                message: "\(name) from \"\(screen)\" was released about \(Int(elapsed.rounded())) s after the "
                    + "screen closed. This is not a leak, but something held it longer than expected, such as "
                    + "an in-flight request, a delayed closure or a long animation.",
                screen: screen,
                key: "slow|\(key)"
            )
            return
        }
    }
}

// MARK: - UIKit

@MainActor
enum ViewControllerLeakTracking {
    private static var isInstalled = false

    static func install() {
        guard !isInstalled else { return }
        isInstalled = true

        // Covers pop, dismiss and removal from a custom container.
        Swizzler.swizzleInstanceMethod(
            of: UIViewController.self,
            original: #selector(UIViewController.viewDidDisappear(_:)),
            replacement: #selector(UIViewController.trace_viewDidDisappear(_:))
        )

        // The calls below remove controllers that are not on screen, so those
        // controllers never receive viewDidDisappear and need their own hooks.
        Swizzler.swizzleInstanceMethod(
            of: UINavigationController.self,
            original: #selector(UINavigationController.popToRootViewController(animated:)),
            replacement: #selector(UINavigationController.trace_popToRootViewController(animated:))
        )
        Swizzler.swizzleInstanceMethod(
            of: UINavigationController.self,
            original: #selector(UINavigationController.popToViewController(_:animated:)),
            replacement: #selector(UINavigationController.trace_popToViewController(_:animated:))
        )
        Swizzler.swizzleInstanceMethod(
            of: UINavigationController.self,
            original: #selector(UINavigationController.setViewControllers(_:animated:)),
            replacement: #selector(UINavigationController.trace_setViewControllers(_:animated:))
        )
        Swizzler.swizzleInstanceMethod(
            of: UIWindow.self,
            original: #selector(setter: UIWindow.rootViewController),
            replacement: #selector(UIWindow.trace_setRootViewController(_:))
        )
    }

    private static var isEnabled: Bool {
        let engine = TraceEngine.shared
        return engine.isRunning && engine.configuration.detectsViewControllerLeaks
    }

    /// Only the controller that is itself leaving (popped, dismissed or
    /// removed from its parent) starts a check. Its children are reached
    /// through it, which also covers children that were not visible, such
    /// as the lower screens of a dismissed navigation stack or unselected
    /// tabs of a dismissed tab bar controller.
    static func viewControllerDidDisappear(_ controller: UIViewController) {
        guard isEnabled, controller.isMovingFromParent || controller.isBeingDismissed else { return }
        checkTree(controller, owner: nil)
    }

    /// Called by the hooks that remove controllers without showing them.
    static func controllersRemoved(_ controllers: [UIViewController]) {
        guard isEnabled else { return }
        controllers.forEach { checkTree($0, owner: nil) }
    }

    /// Schedules a check for `controller`, its root view and every child
    /// controller below it. Each object is linked to the nearest checked
    /// controller above it, so a leaking parent is reported once instead of
    /// once per child and view.
    private static func checkTree(_ controller: UIViewController, owner: WeakRef?) {
        guard !(controller is TraceDashboardController) else { return }

        var childOwner = owner
        if isAppDefined(controller) {
            let engine = TraceEngine.shared
            let name = TypeName.of(controller)
            let screen = controller.navigationItem.title ?? controller.title ?? engine.screens.current
            let reference = WeakRef(controller)

            engine.leaks.expectDeallocation(of: reference, name: name, screen: screen, owner: owner)
            if let view = controller.viewIfLoaded {
                engine.leaks.expectDeallocation(
                    of: WeakRef(view),
                    name: "\(TypeName.of(view)) (view of \(name))",
                    screen: screen,
                    owner: reference
                )
            }
            childOwner = reference
        }

        for child in controller.children {
            checkTree(child, owner: childOwner)
        }
    }

    /// `true` for classes compiled into the app, its embedded frameworks and
    /// its packages. Classes from Apple's system frameworks are skipped:
    /// they manage their own lifetime and some are cached on purpose, which
    /// would produce noise.
    ///
    /// The image path is used instead of `Bundle(for:) == Bundle.main`,
    /// which misses controllers that live in feature modules or dynamic
    /// frameworks.
    private static func isAppDefined(_ controller: UIViewController) -> Bool {
        guard let image = class_getImageName(type(of: controller)) else { return false }
        let path = String(cString: image)
        return !path.contains("/System/Library/") && !path.contains("/usr/lib/")
    }
}

extension UIViewController {
    /// After swizzling, calling this method runs the original `viewDidDisappear`.
    @objc dynamic func trace_viewDidDisappear(_ animated: Bool) {
        trace_viewDidDisappear(animated)
        ViewControllerLeakTracking.viewControllerDidDisappear(self)
    }
}

extension UINavigationController {
    // After swizzling, each method calls itself to reach the original.

    @objc dynamic func trace_popToRootViewController(animated: Bool) -> [UIViewController]? {
        let removed = trace_popToRootViewController(animated: animated)
        ViewControllerLeakTracking.controllersRemoved(removed ?? [])
        return removed
    }

    @objc dynamic func trace_popToViewController(_ controller: UIViewController, animated: Bool) -> [UIViewController]? {
        let removed = trace_popToViewController(controller, animated: animated)
        ViewControllerLeakTracking.controllersRemoved(removed ?? [])
        return removed
    }

    @objc dynamic func trace_setViewControllers(_ controllers: [UIViewController], animated: Bool) {
        let previous = viewControllers
        trace_setViewControllers(controllers, animated: animated)
        let removed = previous.filter { old in !controllers.contains { $0 === old } }
        ViewControllerLeakTracking.controllersRemoved(removed)
    }
}

extension UIWindow {
    /// Replacing the root (for example login to main) releases the whole
    /// previous hierarchy without any of it being popped or dismissed.
    @objc dynamic func trace_setRootViewController(_ controller: UIViewController?) {
        let previous = rootViewController
        trace_setRootViewController(controller)
        guard !(self is TraceBubbleWindow), let previous, previous !== controller else { return }
        ViewControllerLeakTracking.controllersRemoved([previous])
    }
}
