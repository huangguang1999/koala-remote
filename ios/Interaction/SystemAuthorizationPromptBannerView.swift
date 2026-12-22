import SwiftUI
import UIKit
import KoalaShared

/// The banner about a macOS authorization prompt (protocol 10). The Mac is waiting for a password in a
/// dialog that is often on a display the phone does not show; the button switches to that display, and after
/// the prompt closed it offers to switch back. Shown over the stream next to the Mac status banners, in
/// view-only mode too.
struct SystemAuthorizationPromptBannerView: View {
    @ObservedObject var session: KoalaSessionClient
    let banner: SystemAuthorizationPromptBanner

    private var isReturnOffer: Bool {
        if case .returnToPreviousSource = banner.action { return true }
        return false
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isReturnOffer ? "checkmark.shield" : "lock.shield")
                .font(DesignSystem.Typography.bodySemibold)
                .foregroundStyle(isReturnOffer ? DesignSystem.Colors.success : DesignSystem.Colors.warning)
                .accessibilityHidden(true)

            Text(banner.message)
                .font(DesignSystem.Typography.captionMedium)
                .foregroundStyle(DesignSystem.Colors.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let actionTitle = banner.actionTitle {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    performAction()
                } label: {
                    Text(actionTitle)
                }
                .buttonStyle(KoalaPrimaryButtonStyle(compact: true))
                .disabled(session.isDisplaySourceSwitching)
                .accessibilityIdentifier("systemAuthorizationPrompt_action")
            }

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.easeInOut(duration: 0.18)) {
                    session.dismissSystemAuthorizationPromptBanner()
                }
            } label: {
                Image(systemName: "xmark")
                    .font(DesignSystem.Typography.captionMedium)
                    .foregroundStyle(DesignSystem.Colors.secondaryText)
                    .frame(width: 24, height: 24)
                    .background(DesignSystem.Colors.subtleFill)
                    .clipShape(RoundedRectangle(cornerRadius: DesignSystem.Radius.tag, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("关闭授权框提示"))
            .accessibilityIdentifier("systemAuthorizationPrompt_close")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .koalaFloatingSurface(cornerRadius: DesignSystem.Radius.card)
        .accessibilityIdentifier("systemAuthorizationPrompt_banner")
    }

    private func performAction() {
        switch banner.action {
        case .showPrompt:
            session.showSystemAuthorizationPromptDisplay()
        case .returnToPreviousSource:
            session.returnToDisplaySourceBeforeSystemAuthorizationPrompt()
        case .none:
            break
        }
    }
}
