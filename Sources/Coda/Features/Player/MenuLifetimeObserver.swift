#if os(iOS)
import SwiftUI

/// Reports a SwiftUI Menu's presentation lifetime, so the lyrics page can
/// hold its bottom controls while a menu is open and re-arm the 3s
/// auto-hide after it closes.
///
/// SwiftUI Menu exposes no isPresented binding, and views embedded in Menu
/// content do not get reliable window/lifecycle callbacks:
/// - `onDisappear` never fires on Menu dismissal (1.0.2: the controls
///   stayed up forever after the first Menu).
/// - A UIViewRepresentable's `didMoveToWindow` never fires, because Menu
///   content is not hosted in a UIWindow (1.0.3: the controls hid WHILE
///   the Menu was still open, because the flag never became true — the
///   3s timer armed when the lyrics page appeared fired right through
///   the open Menu).
///
/// What DOES work:
/// - `onAppear` fires when the Menu is presented (the content appears).
/// - A `@StateObject` owned by the Menu content is deallocated when the
///   Menu is dismissed and its content tree is torn down, so `deinit`
///   is the close signal. The observer sits as a direct child of the
///   Menu (stable position), so probe updates that re-render the tier
///   rows do not recreate it and cannot fire a spurious close.
///
/// - onAppear: Menu opened.
/// - deinit: Menu dismissed (content torn down).
struct MenuLifetimeView: View {
    var onAppear: () -> Void
    var onDismiss: () -> Void

    @StateObject private var lifetime: MenuLifetimeObserver

    init(onAppear: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.onAppear = onAppear
        self.onDismiss = onDismiss
        _lifetime = StateObject(wrappedValue: MenuLifetimeObserver(onDismiss: onDismiss))
    }

    var body: some View {
        Color.clear
            .onAppear { onAppear() }
    }
}

final class MenuLifetimeObserver: ObservableObject {
    private let onDismiss: () -> Void

    init(onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
    }

    deinit {
        // The Menu content is being torn down (dismissed). Dismissal can
        // happen off the main actor, so hop to main before touching state.
        // The closure captures only the caller's binding (a struct), never
        // this observer, so there is no retain cycle and deinit does fire.
        let onDismiss = self.onDismiss
        DispatchQueue.main.async { onDismiss() }
    }
}
#endif
