import ScreenLookMacChrome
import SwiftUI
import XdiveClient

/// One calm line in the Invite popover offering ethös rooms (and showing every auth state clearly).
struct EthosInviteLine: View {
    @ObservedObject var auth: EthosAuthController
    let hostActor: String
    var staticSnapshot: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            Rectangle()
                .fill(P.hairline)
                .frame(height: 0.75)

            switch auth.state {
            case .signedOut:
                MenuCardLines {
                    ScreenLookMenuRow(
                        label: "Share anywhere",
                        subtitle: "Sign in with ethös",
                        symbol: auth.state.symbol
                    ) {
                        Task { await auth.signIn(hostActor: hostActor) }
                    }
                }

            case .waitingForBrowser:
                HStack(spacing: Theme.Space.s8) {
                    if staticSnapshot {
                        Image(systemName: "safari")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(P.hold)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(auth.state.inviteLine)
                        .font(T.caption)
                        .foregroundStyle(P.ink)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    ScreenLookTactileButton(title: "Cancel", variant: .subtle) {
                        auth.cancelSignIn()
                    }
                }
                .padding(.vertical, 2)

            case .member:
                HStack(spacing: Theme.Space.s8) {
                    Circle()
                        .fill(P.landed)
                        .frame(width: 7, height: 7)
                    Text(auth.state.inviteLine)
                        .font(T.caption)
                        .foregroundStyle(P.ink2)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    ScreenLookTactileButton(title: "Sign out", variant: .subtle) {
                        auth.signOut()
                    }
                }
                .padding(.vertical, 2)

            case .notAMember, .tooMany:
                HStack(alignment: .top, spacing: Theme.Space.s8) {
                    Image(systemName: auth.state.symbol)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(P.ink2)
                        .padding(.top, 1)
                    Text(auth.state.inviteLine)
                        .font(T.caption)
                        .foregroundStyle(P.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)

            case .offline, .browserClosed, .sessionExpired:
                VStack(alignment: .leading, spacing: Theme.Space.s8) {
                    HStack(alignment: .top, spacing: Theme.Space.s8) {
                        Image(systemName: auth.state.symbol)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(P.hold)
                            .padding(.top, 1)
                        Text(auth.state.inviteLine)
                            .font(T.caption)
                            .foregroundStyle(P.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let actionTitle = auth.state.actionTitle {
                        MenuCardLines {
                            ScreenLookMenuRow(label: actionTitle, symbol: auth.state == .sessionExpired ? "globe" : "arrow.clockwise") {
                                Task { await auth.signIn(hostActor: hostActor) }
                            }
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
    }
}

/// Settings > Sharing > ethös row, sharing the exact same `EthosAuthController` and calm states.
struct EthosMembershipRow: View {
    @ObservedObject var auth: EthosAuthController
    let hostActor: String
    var staticSnapshot: Bool = false

    private var dotColor: Color? {
        switch auth.state {
        case .member:
            return P.landed
        case .waitingForBrowser, .offline, .browserClosed, .sessionExpired, .tooMany:
            return P.hold
        case .signedOut, .notAMember:
            return nil
        }
    }

    var body: some View {
        SettingsRow(
            title: "ethös",
            subtitle: auth.state.settingsSubtitle,
            leading: dotColor.map { color in
                AnyView(Circle().fill(color).frame(width: 8, height: 8))
            }
        ) {
            HStack(spacing: ScreenLookControlMetrics.gap) {
                switch auth.state {
                case .signedOut, .sessionExpired:
                    ScreenLookTactileButton(title: "Sign in", symbol: "globe", variant: .secondary) {
                        Task { await auth.signIn(hostActor: hostActor) }
                    }
                case .waitingForBrowser:
                    ScreenLookTactileButton(title: "Cancel", variant: .subtle, isBusy: !staticSnapshot) {
                        auth.cancelSignIn()
                    }
                case .member:
                    ScreenLookTactileButton(title: "Sign out", variant: .secondary) {
                        auth.signOut()
                    }
                case .offline, .browserClosed:
                    ScreenLookTactileButton(title: "Try again", symbol: "arrow.clockwise", variant: .secondary) {
                        Task { await auth.signIn(hostActor: hostActor) }
                    }
                case .notAMember:
                    if auth.hasSavedCredentials {
                        ScreenLookTactileButton(title: "Sign out", variant: .subtle) {
                            auth.signOut()
                        }
                    } else {
                        ScreenLookTactileButton(title: "Sign in", symbol: "globe", variant: .secondary) {
                            Task { await auth.signIn(hostActor: hostActor) }
                        }
                    }
                case .tooMany:
                    ScreenLookTactileButton(title: "Sign out", variant: .subtle) {
                        auth.signOut()
                    }
                }
            }
        }
    }
}
