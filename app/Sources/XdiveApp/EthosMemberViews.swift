import ScreenLookMacChrome
import SwiftUI
import XdiveClient

/// Shared action dispatch for every `EthosMemberState` across Invite, Settings > Sharing, and Membership card.
@MainActor
func runEthosStateAction(_ auth: EthosAuthController, hostActor: String? = nil) {
    switch auth.state {
    case .signedOut, .sessionExpired, .offline, .browserClosed, .tooMany:
        Task { await auth.signIn(hostActor: hostActor) }
    case .waitingForBrowser:
        auth.cancelSignIn()
    case .member:
        auth.signOut()
    case .notAMember:
        auth.openAboutEthos()
    }
}

/// One calm block in the Invite popover offering ethös rooms and showing every auth state clearly.
struct EthosInviteLine: View {
    @ObservedObject var auth: EthosAuthController
    let hostActor: String
    let usesOwnServer: Bool
    var staticSnapshot: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            Rectangle().fill(P.hairline).frame(height: 0.75)

            switch auth.state {
            case .signedOut:
                Button { runEthosStateAction(auth, hostActor: hostActor) } label: {
                    HStack(alignment: .top, spacing: Theme.Space.s8) {
                        Image(systemName: "globe")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(P.ink)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sign in with ethös")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(P.ink)
                            Text(auth.state.line(usesOwnServer: usesOwnServer))
                                .font(T.caption)
                                .foregroundStyle(P.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

            case .waitingForBrowser:
                HStack(spacing: Theme.Space.s8) {
                    if staticSnapshot {
                        Image(systemName: "safari").font(.system(size: 12, weight: .medium)).foregroundStyle(P.hold)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(auth.state.line(usesOwnServer: usesOwnServer)).font(T.caption).foregroundStyle(P.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    ScreenLookTactileButton(title: "Cancel", variant: .subtle) { auth.cancelSignIn() }
                }
                .padding(.vertical, 2)

            case .member:
                HStack(spacing: Theme.Space.s8) {
                    Circle().fill(P.landed).frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(auth.memberName.map { "ethös · \($0)" } ?? "ethös")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(P.ink)
                            .lineLimit(1)
                        Text(auth.state.line(usesOwnServer: usesOwnServer))
                            .font(T.caption)
                            .foregroundStyle(P.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    ScreenLookTactileButton(title: "Sign out", variant: .subtle) { auth.signOut() }
                }
                .padding(.vertical, 2)

            case .notAMember, .offline, .browserClosed, .sessionExpired, .tooMany:
                VStack(alignment: .leading, spacing: Theme.Space.s8) {
                    calmNote(symbol: auth.state.symbol, tint: auth.state == .notAMember ? P.ink2 : P.hold)
                    if auth.membership.isConfirmedMember {
                        ScreenLookTactileButton(title: "Sign out", variant: .subtle) { auth.signOut() }
                    }
                    if let actionTitle = auth.state.actionTitle {
                        MenuCardLines {
                            ScreenLookMenuRow(
                                label: actionTitle,
                                symbol: auth.state == .notAMember ? "arrow.up.right" : (auth.state == .sessionExpired ? "globe" : "arrow.clockwise")
                            ) { runEthosStateAction(auth, hostActor: hostActor) }
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private func calmNote(symbol: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.s8) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(tint).padding(.top, 1)
            Text(auth.state.line(usesOwnServer: usesOwnServer)).font(T.caption).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }
}

/// Settings > Sharing > ethös row, sharing the same `EthosAuthController` and action dispatch.
struct EthosMembershipRow: View {
    @ObservedObject var auth: EthosAuthController
    let hostActor: String
    let usesOwnServer: Bool
    var staticSnapshot: Bool = false

    private var title: String {
        if auth.membership.isConfirmedMember, let name = auth.memberName { return "ethös · \(name)" }
        return "ethös"
    }

    private var dotColor: Color? {
        switch auth.state {
        case .member: return P.landed
        case .waitingForBrowser, .offline, .browserClosed, .sessionExpired, .tooMany: return P.hold
        case .signedOut, .notAMember: return nil
        }
    }

    var body: some View {
        SettingsRow(
            title: title,
            subtitle: auth.state.line(usesOwnServer: usesOwnServer, settings: true),
            help: AnyView(SettingHelpButton(LiveShareHelp.membership)),
            leading: dotColor.map { c in AnyView(Circle().fill(c).frame(width: 8, height: 8)) }
        ) {
            if auth.membership.isConfirmedMember && !auth.state.isConfirmedMember {
                ScreenLookTactileButton(title: "Sign out", variant: .subtle) { auth.signOut() }
            }
            if let actionTitle = auth.state.actionTitle {
                let symbol: String? = switch auth.state {
                case .signedOut, .sessionExpired: "globe"
                case .offline, .browserClosed, .tooMany: "arrow.clockwise"
                case .notAMember: "arrow.up.right"
                default: nil
                }
                ScreenLookTactileButton(
                    title: actionTitle,
                    symbol: symbol,
                    variant: auth.state == .waitingForBrowser ? .subtle : .secondary,
                    isBusy: auth.state == .waitingForBrowser && !staticSnapshot
                ) { runEthosStateAction(auth, hostActor: hostActor) }
            }
        }
    }
}
