import SwiftUI
import UIKit
import Combine
import KoalaShared

/// Tracks software keyboard overlap height without allowing SwiftUI to push or shrink the Mac video canvas.
@MainActor
public final class SoftwareKeyboardFrameObserver: ObservableObject {
    @Published public private(set) var overlappingHeight: CGFloat = 0
    private var cancellables = Set<AnyCancellable>()

    public init() {
        let willChange = NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)
        let willHide = NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)

        willChange
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                guard let self = self,
                      let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else {
                    return
                }
                let screenHeight = UIScreen.main.bounds.height
                let overlap = max(0, screenHeight - endFrame.minY)
                withAnimation(.easeOut(duration: 0.2)) {
                    self.overlappingHeight = overlap
                }
            }
            .store(in: &cancellables)

        willHide
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    self?.overlappingHeight = 0
                }
            }
            .store(in: &cancellables)
    }
}

/// Hosts `RemoteHardwareAndIMETextView` inside a dedicated `UIViewController` whose
/// `editingInteractionConfiguration` is `.none`, preventing iOS system three-finger editing
/// gestures (undo/redo swipe and copy/paste pinch) and their HUD banners from hijacking
/// three-finger desktop swipes while the floating keyboard is presented.
public final class FloatingKeyboardResponderViewController: UIViewController {
    public let textView: RemoteHardwareAndIMETextView

    public override var editingInteractionConfiguration: UIEditingInteractionConfiguration {
        .none
    }

    public init(textView: RemoteHardwareAndIMETextView) {
        self.textView = textView
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadView() {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
        container.backgroundColor = .clear
        textView.frame = container.bounds
        textView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(textView)
        view = container
    }
}

/// Hidden `UITextView` responder that:
/// 1. Raises a dark translucent iOS software keyboard floating over the canvas without pushing it up.
/// 2. Filters Chinese Pinyin `markedTextRange` so ONLY confirmed committed text (and system dictation) is sent.
/// 3. Captures external hardware keyboard shortcuts (`⌘W`, `⌘Q`, `⌘C`, `⌘V`, arrows, Esc, Tab, etc.) with priority over iOS.
/// 4. Disables iOS system three-finger editing interactions (`.none`) so desktop swipes never trigger Undo/Redo HUDs.
public struct FloatingKeyboardResponderRepresentable: UIViewControllerRepresentable {
    @ObservedObject public var session: KoalaSessionClient
    @Binding public var isKeyboardPresented: Bool
    @Binding public var modifierState: OneShotModifierBarState

    public init(
        session: KoalaSessionClient,
        isKeyboardPresented: Binding<Bool>,
        modifierState: Binding<OneShotModifierBarState>
    ) {
        self.session = session
        self._isKeyboardPresented = isKeyboardPresented
        self._modifierState = modifierState
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(
            session: session,
            isKeyboardPresented: $isKeyboardPresented,
            modifierState: $modifierState
        )
    }

    public func makeUIViewController(context: Context) -> FloatingKeyboardResponderViewController {
        let textView = RemoteHardwareAndIMETextView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
        textView.coordinator = context.coordinator
        textView.delegate = context.coordinator
        textView.backgroundColor = .clear
        textView.textColor = .clear
        textView.tintColor = .clear
        textView.keyboardAppearance = .dark
        textView.autocorrectionType = .no
        textView.autocapitalizationType = .none
        textView.spellCheckingType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.returnKeyType = .default
        textView.text = CommittedTextIMETracker.sentinelString
        context.coordinator.attachTextView(textView)
        return FloatingKeyboardResponderViewController(textView: textView)
    }

    public func updateUIViewController(_ uiViewController: FloatingKeyboardResponderViewController, context: Context) {
        context.coordinator.bindSessionIfNeeded(session)
        context.coordinator.isKeyboardPresented = $isKeyboardPresented
        context.coordinator.modifierState = $modifierState

        let textView = uiViewController.textView
        context.coordinator.attachTextView(textView)
        if isKeyboardPresented && !session.isViewOnlyModeEnabled && !textView.isFirstResponder {
            DispatchQueue.main.async {
                if self.isKeyboardPresented && !self.session.isViewOnlyModeEnabled && !textView.isFirstResponder {
                    textView.becomeFirstResponder()
                }
            }
        } else if (!isKeyboardPresented || session.isViewOnlyModeEnabled) && textView.isFirstResponder {
            DispatchQueue.main.async {
                if (!self.isKeyboardPresented || self.session.isViewOnlyModeEnabled) && textView.isFirstResponder {
                    textView.resignFirstResponder()
                }
            }
        }
    }

    @MainActor
    public final class Coordinator: NSObject, UITextViewDelegate {
        var session: KoalaSessionClient
        var isKeyboardPresented: Binding<Bool>
        var modifierState: Binding<OneShotModifierBarState>
        private weak var observedSession: KoalaSessionClient?
        private weak var attachedTextView: RemoteHardwareAndIMETextView?
        private let imeTracker = CommittedTextIMETracker()
        private var isResettingSentinel = false
        private var isInMarkedComposition = false

        init(
            session: KoalaSessionClient,
            isKeyboardPresented: Binding<Bool>,
            modifierState: Binding<OneShotModifierBarState>
        ) {
            self.session = session
            self.isKeyboardPresented = isKeyboardPresented
            self.modifierState = modifierState
            super.init()
            bindSessionIfNeeded(session)
        }

        func bindSessionIfNeeded(_ newSession: KoalaSessionClient) {
            self.session = newSession
            guard observedSession !== newSession else { return }
            observedSession = newSession
            newSession.registerViewOnlyModeObserver(owner: self) { [weak self] isViewOnly in
                self?.handleViewOnlyModeChanged(isViewOnly)
            }
        }

        func attachTextView(_ textView: RemoteHardwareAndIMETextView) {
            attachedTextView = textView
        }

        internal func handleViewOnlyModeChanged(_ isViewOnly: Bool) {
            guard isViewOnly else { return }
            isInMarkedComposition = false
            modifierState.wrappedValue = OneShotModifierBarState()
            if isKeyboardPresented.wrappedValue {
                isKeyboardPresented.wrappedValue = false
            }
            if let textView = attachedTextView {
                resetTextViewToSentinel(textView, cancelMarkedComposition: true)
                if textView.isFirstResponder {
                    textView.resignFirstResponder()
                }
            }
        }

        public func textViewDidBeginEditing(_ textView: UITextView) {
            isInMarkedComposition = false
            if session.isViewOnlyModeEnabled {
                isKeyboardPresented.wrappedValue = false
                resetTextViewToSentinel(textView, cancelMarkedComposition: true)
                textView.resignFirstResponder()
                return
            }
            if !isKeyboardPresented.wrappedValue {
                isKeyboardPresented.wrappedValue = true
            }
        }

        public func textViewDidEndEditing(_ textView: UITextView) {
            isInMarkedComposition = false
            if isKeyboardPresented.wrappedValue {
                isKeyboardPresented.wrappedValue = false
            }
        }

        public func textViewDidChange(_ textView: UITextView) {
            guard !isResettingSentinel else { return }
            if session.isViewOnlyModeEnabled {
                isInMarkedComposition = false
                resetTextViewToSentinel(textView, cancelMarkedComposition: textView.markedTextRange != nil)
                return
            }
            let hasMarked = (textView.markedTextRange != nil)
            let currentText = textView.text ?? ""

            var localModifierCopy = modifierState.wrappedValue
            var didConsumeModifiers = false
            let (action, shouldReset) = imeTracker.processTextChange(
                currentText: currentText,
                hasMarkedText: hasMarked,
                armedModifiers: localModifierCopy.armedModifiers,
                wasInMarkedComposition: isInMarkedComposition,
                consumeArmedModifiers: {
                    didConsumeModifiers = true
                    return localModifierCopy.consumeArmedModifiers()
                }
            )
            if didConsumeModifiers {
                modifierState.wrappedValue = localModifierCopy
            }

            let shouldCancelMarkedComposition = hasMarked && shouldReset
            isInMarkedComposition = shouldReset ? false : hasMarked

            Task { @MainActor in
                switch action {
                case .ignoreMarkedComposition, .noAction:
                    break
                case .backspace:
                    let mods = self.consumeArmedModifiersOnMain()
                    self.session.sendSpecialKey(.deleteBackspace, modifiers: mods)
                case .returnKey(let preceding):
                    if let preceding = preceding, !preceding.isEmpty {
                        self.session.sendCommittedText(preceding)
                    }
                    let mods = self.consumeArmedModifiersOnMain()
                    self.session.sendSpecialKey(.returnKey, modifiers: mods)
                case .modifiedCharacter(let char, let mods):
                    self.session.sendModifiedCharacter(char, modifiers: mods)
                case .committedText(let committed):
                    self.session.sendCommittedText(committed)
                }
            }

            if shouldReset {
                resetTextViewToSentinel(
                    textView,
                    cancelMarkedComposition: shouldCancelMarkedComposition
                )
            }
        }

        private func resetTextViewToSentinel(_ textView: UITextView, cancelMarkedComposition: Bool) {
            let sentinel = CommittedTextIMETracker.sentinelString
            let endSelection = NSRange(location: (sentinel as NSString).length, length: 0)

            isResettingSentinel = true
            if cancelMarkedComposition {
                textView.unmarkText()
            }
            textView.text = sentinel
            textView.selectedRange = endSelection
            isResettingSentinel = false

            guard cancelMarkedComposition else { return }
            // Flush out-of-process iOS Pinyin candidate buffer on the next runloop turn after UIKeyboardImpl
            // exits its current setMarkedText transaction, without dismissing or flickering the keyboard.
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self = self, let textView = textView else { return }
                let currentText = textView.text ?? ""
                guard textView.markedTextRange != nil || currentText == sentinel else { return }
                self.isResettingSentinel = true
                textView.inputDelegate?.selectionWillChange(textView)
                textView.inputDelegate?.textWillChange(textView)
                textView.unmarkText()
                textView.text = sentinel
                textView.selectedRange = endSelection
                textView.inputDelegate?.textDidChange(textView)
                textView.inputDelegate?.selectionDidChange(textView)
                self.isResettingSentinel = false
            }
        }

        @MainActor
        func consumeArmedModifiersOnMain() -> InputModifierFlags {
            var copy = modifierState.wrappedValue
            let consumed = copy.consumeArmedModifiers()
            if copy != modifierState.wrappedValue {
                modifierState.wrappedValue = copy
            }
            return consumed
        }

        @MainActor
        func forwardHardwareKeyCommand(input: String, modifierFlags: UIKeyModifierFlags) {
            guard !session.isViewOnlyModeEnabled else {
                modifierState.wrappedValue = OneShotModifierBarState()
                return
            }
            let mappedMods = Self.mapUIKitModifiers(modifierFlags).union(consumeArmedModifiersOnMain())

            switch input {
            case UIKeyCommand.inputEscape:
                session.sendSpecialKey(.escape, modifiers: mappedMods)
            case "\t":
                session.sendSpecialKey(.tab, modifiers: mappedMods)
            case "\r":
                session.sendSpecialKey(.returnKey, modifiers: mappedMods)
            case UIKeyCommand.inputDelete:
                session.sendSpecialKey(.deleteBackspace, modifiers: mappedMods)
            case UIKeyCommand.inputLeftArrow:
                session.sendSpecialKey(.leftArrow, modifiers: mappedMods)
            case UIKeyCommand.inputRightArrow:
                session.sendSpecialKey(.rightArrow, modifiers: mappedMods)
            case UIKeyCommand.inputUpArrow:
                session.sendSpecialKey(.upArrow, modifiers: mappedMods)
            case UIKeyCommand.inputDownArrow:
                session.sendSpecialKey(.downArrow, modifiers: mappedMods)
            default:
                if Self.shouldUseAtomicClipboardPaste(input: input, modifiers: mappedMods) {
                    session.pasteClipboardToMac()
                } else if input.lowercased() == "v" && mappedMods.contains(.command) {
                    session.syncLocalClipboardToMacIfNeeded(force: true)
                    session.sendModifiedCharacter(input.lowercased(), modifiers: mappedMods)
                } else {
                    session.sendModifiedCharacter(input.lowercased(), modifiers: mappedMods)
                }
            }
        }

        static func shouldUseAtomicClipboardPaste(
            input: String,
            modifiers: InputModifierFlags
        ) -> Bool {
            input.lowercased() == "v" && modifiers == [.command]
        }

        static func mapUIKitModifiers(_ flags: UIKeyModifierFlags) -> InputModifierFlags {
            var out: InputModifierFlags = []
            if flags.contains(.shift) { out.insert(.shift) }
            if flags.contains(.control) { out.insert(.control) }
            if flags.contains(.alternate) { out.insert(.option) }
            if flags.contains(.command) { out.insert(.command) }
            return out
        }
    }
}

public final class RemoteHardwareAndIMETextView: UITextView {
    weak var coordinator: FloatingKeyboardResponderRepresentable.Coordinator?

    public override var canBecomeFirstResponder: Bool {
        !(coordinator?.session.isViewOnlyModeEnabled ?? false)
    }

    public override var editingInteractionConfiguration: UIEditingInteractionConfiguration {
        .none
    }

    public override var keyCommands: [UIKeyCommand]? {
        if coordinator?.session.isViewOnlyModeEnabled == true {
            return nil
        }
        var commands: [UIKeyCommand] = []

        // Priority interception of system shortcuts (⌘W, ⌘Q, ⌘C, ⌘V, ⌘Z, ⌘Tab, etc.) so iOS never steals them
        let letterShortcuts = [
            "a", "b", "c", "d", "e", "f", "g", "h", "i", "k", "l", "m",
            "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z",
            ",", ".", "/", "[", "]", "-", "=", " ", "`", "1", "2", "3", "4", "5"
        ]
        let modCombos: [UIKeyModifierFlags] = [
            [.command],
            [.command, .shift],
            [.command, .alternate],
            [.control],
            [.control, .shift]
        ]

        for mods in modCombos {
            for key in letterShortcuts {
                let cmd = UIKeyCommand(input: key, modifierFlags: mods, action: #selector(handleInterceptedKeyCommand(_:)))
                cmd.wantsPriorityOverSystemBehavior = true
                commands.append(cmd)
            }
        }

        let specialInputs = [
            UIKeyCommand.inputEscape,
            "\t",
            UIKeyCommand.inputLeftArrow,
            UIKeyCommand.inputRightArrow,
            UIKeyCommand.inputUpArrow,
            UIKeyCommand.inputDownArrow
        ]
        let specialMods: [UIKeyModifierFlags] = [
            [],
            [.shift],
            [.command],
            [.alternate],
            [.control],
            [.command, .shift],
            [.alternate, .shift]
        ]
        for mods in specialMods {
            for special in specialInputs {
                let cmd = UIKeyCommand(input: special, modifierFlags: mods, action: #selector(handleInterceptedKeyCommand(_:)))
                cmd.wantsPriorityOverSystemBehavior = true
                commands.append(cmd)
            }
        }
        return commands
    }

    @objc private func handleInterceptedKeyCommand(_ command: UIKeyCommand) {
        guard let input = command.input else { return }
        let mods = command.modifierFlags
        Task { @MainActor [weak self] in
            self?.coordinator?.forwardHardwareKeyCommand(input: input, modifierFlags: mods)
        }
    }

    public override func deleteBackward() {
        if coordinator?.session.isViewOnlyModeEnabled == true {
            text = CommittedTextIMETracker.sentinelString
            return
        }
        if markedTextRange != nil {
            super.deleteBackward()
            return
        }
        Task { @MainActor [weak self] in
            guard let coord = self?.coordinator else { return }
            let mods = coord.consumeArmedModifiersOnMain()
            coord.session.sendSpecialKey(.deleteBackspace, modifiers: mods)
        }
        text = CommittedTextIMETracker.sentinelString
    }
}

/// Pure layout metrics for positioning `FloatingMacShortcutBarView` and toast banners
/// inside a bottom-aligned container that respects container safe areas while ignoring keyboard safe areas.
public struct FloatingShortcutBarBottomLayout: Equatable, Sendable {
    /// Bottom padding applied above the container's bottom safe area (`max(0, overlappingHeight - bottomSafeAreaInset)`).
    public let bottomSpacing: CGFloat
    /// Extra background extension below the shortcut bar into the bottom safe area (`max(0, bottomSafeAreaInset - overlappingHeight)`),
    /// keeping buttons above the Home indicator while extending the bar surface to the physical screen bottom
    /// when no software keyboard covers the bottom safe area.
    public let safeAreaBackgroundExtension: CGFloat

    public init(bottomSpacing: CGFloat, safeAreaBackgroundExtension: CGFloat) {
        self.bottomSpacing = bottomSpacing
        self.safeAreaBackgroundExtension = safeAreaBackgroundExtension
    }

    /// Computes bottom spacing above the container's bottom safe area so the shortcut bar sits flush
    /// against the software keyboard (or candidate bar) without double-counting the Home indicator inset.
    public static func bottomSpacing(
        overlappingHeight: CGFloat,
        bottomSafeAreaInset: CGFloat
    ) -> CGFloat {
        let clampedOverlap = max(0, overlappingHeight)
        let clampedSafeArea = max(0, bottomSafeAreaInset)
        return max(0, clampedOverlap - clampedSafeArea)
    }

    /// Computes both the shortcut bar's bottom spacing above the safe area and any downward background fill
    /// required to cover the Home indicator region when only an external hardware keyboard is active.
    public static func compute(
        overlappingHeight: CGFloat,
        bottomSafeAreaInset: CGFloat
    ) -> FloatingShortcutBarBottomLayout {
        let clampedOverlap = max(0, overlappingHeight)
        let clampedSafeArea = max(0, bottomSafeAreaInset)
        return FloatingShortcutBarBottomLayout(
            bottomSpacing: max(0, clampedOverlap - clampedSafeArea),
            safeAreaBackgroundExtension: max(0, clampedSafeArea - clampedOverlap)
        )
    }

    /// Computes bottom spacing above the container's bottom safe area for transient toast banners
    /// without double-counting the bottom safe area.
    public static func toastBottomSpacing(
        overlappingHeight: CGFloat,
        bottomSafeAreaInset: CGFloat,
        isShortcutBarVisible: Bool
    ) -> CGFloat {
        guard isShortcutBarVisible else {
            return 28
        }
        return bottomSpacing(
            overlappingHeight: overlappingHeight,
            bottomSafeAreaInset: bottomSafeAreaInset
        ) + 52
    }
}

/// Translucent floating Mac key bar docked right above the iOS software keyboard.
public struct FloatingMacShortcutBarView: View {
    @ObservedObject public var session: KoalaSessionClient
    @Binding public var modifierState: OneShotModifierBarState
    @Binding public var isKeyboardPresented: Bool
    public var safeAreaBackgroundExtension: CGFloat
    public var onOpenAppStack: () -> Void

    public init(
        session: KoalaSessionClient,
        modifierState: Binding<OneShotModifierBarState>,
        isKeyboardPresented: Binding<Bool>,
        safeAreaBackgroundExtension: CGFloat = 0,
        onOpenAppStack: @escaping () -> Void
    ) {
        self.session = session
        self._modifierState = modifierState
        self._isKeyboardPresented = isKeyboardPresented
        self.safeAreaBackgroundExtension = max(0, safeAreaBackgroundExtension)
        self.onOpenAppStack = onOpenAppStack
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                actionKeyButton("esc") {
                    sendSpecial(.escape)
                }
                actionKeyButton("tab") {
                    sendSpecial(.tab)
                }

                modifierToggleButton("⌃", flag: .control)
                modifierToggleButton("⌥", flag: .option)
                modifierToggleButton("⇧", flag: .shift)
                modifierToggleButton("⌘", flag: .command)

                Divider()
                    .frame(height: 20)
                    .overlay(DesignSystem.Colors.border)

                iconKeyButton("arrow.left", accessibilityLabel: "左方向键") { sendSpecial(.leftArrow) }
                iconKeyButton("arrow.down", accessibilityLabel: "下方向键") { sendSpecial(.downArrow) }
                iconKeyButton("arrow.up", accessibilityLabel: "上方向键") { sendSpecial(.upArrow) }
                iconKeyButton("arrow.right", accessibilityLabel: "右方向键") { sendSpecial(.rightArrow) }

                Divider()
                    .frame(height: 20)
                    .overlay(DesignSystem.Colors.border)

                actionKeyButton(String(localized: "撤销")) {
                    session.sendModifiedCharacter("z", modifiers: [.command])
                }
                actionKeyButton(String(localized: "复制")) {
                    session.sendModifiedCharacter("c", modifiers: [.command])
                }
                actionKeyButton(String(localized: "粘贴")) {
                    session.pasteClipboardToMac()
                }
                iconKeyButton("square.stack.3d.up", accessibilityLabel: "Mac 应用栈与窗口") {
                    onOpenAppStack()
                }
                iconKeyButton("keyboard.chevron.compact.down", accessibilityLabel: "收起键盘") {
                    isKeyboardPresented = false
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(alignment: .top) {
            GeometryReader { proxy in
                ZStack {
                    Rectangle().fill(.ultraThinMaterial)
                    DesignSystem.Colors.floatingSurface
                }
                .frame(width: proxy.size.width, height: proxy.size.height + safeAreaBackgroundExtension)
            }
            .ignoresSafeArea(.container, edges: .horizontal)
        }
        .overlay(alignment: .top) {
            KoalaDivider()
                .ignoresSafeArea(.container, edges: .horizontal)
        }
        .environment(\.colorScheme, .dark)
    }

    private func sendSpecial(_ key: SpecialKey) {
        let mods = modifierState.consumeArmedModifiers()
        session.sendSpecialKey(key, modifiers: mods)
    }

    private func modifierToggleButton(_ title: String, flag: InputModifierFlags) -> some View {
        let armed = modifierState.isArmed(flag)
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            modifierState.toggle(flag)
        } label: {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(armed ? DesignSystem.Colors.accentForeground : DesignSystem.Colors.primaryText)
                .frame(minWidth: 34, minHeight: 32)
                .background(armed ? DesignSystem.Colors.accent : DesignSystem.Colors.subtleFill)
                .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous)
                        .strokeBorder(
                            armed ? DesignSystem.Colors.accent : DesignSystem.Colors.border,
                            lineWidth: DesignSystem.Border.width
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private func actionKeyButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Text(title)
                .font(DesignSystem.Typography.segmented)
                .foregroundStyle(DesignSystem.Colors.primaryText)
                .padding(.horizontal, 10)
                .frame(minHeight: 32)
                .background(DesignSystem.Colors.subtleFill)
                .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous)
                        .strokeBorder(DesignSystem.Colors.border, lineWidth: DesignSystem.Border.width)
                )
        }
        .buttonStyle(.plain)
    }

    private func iconKeyButton(
        _ systemName: String,
        accessibilityLabel: LocalizedStringResource,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(DesignSystem.Colors.primaryText)
                .frame(minWidth: 34, minHeight: 32)
                .background(DesignSystem.Colors.subtleFill)
                .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignSystem.Radius.control, style: .continuous)
                        .strokeBorder(DesignSystem.Colors.border, lineWidth: DesignSystem.Border.width)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(accessibilityLabel))
    }
}
