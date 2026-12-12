//
//  UserAskBannerView.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  [FEAT-261030-08] The in-app ask banner, at the top of the window over
//  every screen: a user_ask waiting for an answer in a chat that is not on
//  screen. Tap opens the chat on its card, a long press opens the answer
//  panel (the notification's own actions: options, Other…, Allow / Cancel),
//  a swipe up or sideways puts it away. Rules: UserAskBannerQueue.
//

import SwiftUI

struct UserAskBannerHost: View {
    @ObservedObject private var center = UserAskBannerCenter.shared
    @ObservedObject private var asks = UserAskCenter.shared
    /// iPhone Duo's vertical bar: no status bar above the window, so the
    /// top safe area can be zero; keep the banner off the very edge.
    @State private var usesVerticalBar = false

    var body: some View {
        ZStack(alignment: .top) {
            if let item = center.state.current, let ask = asks.asks[item.requestId],
               ask.questions.indices.contains(item.questionIndex) {
                UserAskBannerCard(item: item, ask: ask, waiting: center.state.waitingCount,
                                  expanded: center.state.isExpanded)
                    // One identity per ask: the next question, the "+N" or a
                    // new arrival never rebuilds what the user is typing in.
                    .id(item.requestId)
                    .padding(.top, usesVerticalBar ? 8 : 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .animation(.easeInOut(duration: 0.3), value: center.state.current?.requestId)
        .background(VerticalBarProbe(usesVerticalBar: $usesVerticalBar))
        .onAppear { center.start() }
    }
}

private struct UserAskBannerCard: View {
    let item: UserAskBannerQueue.Item
    let ask: PendingAsk
    let waiting: Int
    let expanded: Bool

    @State private var text = ""
    @State private var drag: CGSize = .zero
    @FocusState private var textFocused: Bool
    private var center: UserAskBannerCenter { .shared }

    private var question: UserAskQuestion { ask.questions[item.questionIndex] }

    private var title: String {
        if question.type == .confirm {
            return question.risk == .high ? AppLocalized("Needs your approval · High risk") : AppLocalized("Needs your approval")
        }
        return AppLocalized("Needs your answer")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            summary
            if expanded { panel }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        // "+N" sits on the corner, outside the layout: a new arrival changes
        // no size and moves nothing under the user's finger.
        .overlay(alignment: .topTrailing) {
            if waiting > 0 {
                Text(verbatim: "+\(waiting)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor))
                    .offset(x: 4, y: -6)
                    .transition(.opacity)
                    .accessibilityLabel(String(format: AppLocalized("%lld more waiting"), Int64(waiting)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: waiting)
        .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
        .padding(.horizontal, 12)
        .frame(maxWidth: 520)
        .offset(x: drag.width, y: min(0, drag.height))
        .gesture(swipe)
        .onChange(of: item.questionIndex) { _ in text = "" }
    }

    private var summary: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: UserAskPendingIndex.glyph)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(question.type == .confirm && question.risk == .high ? Color.red : Color.accentColor)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(title).font(.subheadline.weight(.semibold))
                        .layoutPriority(1)
                    if let t = ask.sessionTitle, !t.isEmpty {
                        Text(verbatim: "· \(t)").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                Text(UserAskNotificationPlan.body(ask))
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .lineLimit(expanded ? 6 : 2)
            }
            Spacer(minLength: 0)
            if expanded {
                Button { center.collapse() } label: {
                    Image(systemName: "chevron.up").font(.footnote.weight(.semibold)).padding(6)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalized("Collapse"))
            }
        }
        .contentShape(Rectangle())
        // The long press first: with a plain onTapGesture beside it, a held
        // finger was taken as a tap and opened the chat.
        .gesture(
            LongPressGesture(minimumDuration: 0.35)
                .onEnded { _ in if !expanded { center.expand() } }
                .exclusively(before: TapGesture().onEnded { center.tap() })
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: Text(AppLocalized("Answer"))) { center.expand() }
        .accessibilityAction(named: Text(AppLocalized("Dismiss"))) { center.swipe() }
    }

    /// The notification's own actions for this question.
    @ViewBuilder private var panel: some View {
        let category = UserAskNotificationPlan.categoryId(for: ask, index: item.questionIndex)
        if category == UserAskNotificationPlan.confirmCategory {
            HStack(spacing: 8) {
                actionButton(AppLocalized("Cancel"), id: UserAskNotificationPlan.actionCancel, prominent: false)
                actionButton(AppLocalized("Allow"), id: UserAskNotificationPlan.actionAllow, prominent: true)
            }
        } else if let spec = UserAskNotificationPlan.dynamicCategory(for: ask, index: item.questionIndex,
                                                                    otherTitle: AppLocalized("Other…")) {
            VStack(spacing: 6) {
                ForEach(spec.actions.filter { $0.kind == .button }, id: \.id) { a in
                    actionButton(a.title, id: a.id, prominent: false)
                }
                HStack(spacing: 6) {
                    TextField(AppLocalized("Your answer"), text: $text)
                        .textFieldStyle(.roundedBorder)
                        .focused($textFocused)
                        .submitLabel(.send)
                        .onSubmit(sendText)
                    Button(AppLocalized("Send"), action: sendText)
                        .buttonStyle(.borderedProminent)
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        } else {
            // Multi-select and the like are answered on the card.
            actionButton(AppLocalized("Open App"), id: UserAskNotificationPlan.actionOpen, prominent: true)
        }
    }

    private func actionButton(_ title: String, id: String, prominent: Bool) -> some View {
        Button {
            if id == UserAskNotificationPlan.actionOpen { center.tap() } else { center.answer(action: id) }
        } label: {
            Text(title).font(.subheadline.weight(.medium)).lineLimit(2)
                .frame(maxWidth: .infinity).padding(.vertical, 8)
        }
        .buttonStyle(.bordered)
        // Cancel in the neutral colour; options and Allow in the accent, so
        // nothing looks disabled on the material.
        .tint(prominent || id.hasPrefix("opt:") ? .accentColor : .primary)
    }

    private func sendText() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        textFocused = false
        center.answer(action: UserAskNotificationPlan.actionOther, text: t)
    }

    /// Up or sideways past 40 pt puts it away; less springs back.
    private var swipe: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { v in drag = v.translation }
            .onEnded { v in
                let t = v.translation
                if t.height < -40 || abs(t.width) > 60 {
                    center.swipe()
                } else {
                    withAnimation(.spring(response: 0.25)) { drag = .zero }
                }
            }
    }
}

/// [FEAT-261030-08] Another top banner (the network alert, the sync toast)
/// steps aside while an ask banner is up, and is back once it ends: the ask
/// banner wins, the two never overlap.
struct UserAskBannerYield<Content: View>: View {
    @ObservedObject private var center = UserAskBannerCenter.shared
    @ViewBuilder var content: Content

    var body: some View {
        content
            .opacity(center.state.current == nil ? 1 : 0)
            .allowsHitTesting(center.state.current == nil)
            .animation(.easeInOut(duration: 0.2), value: center.state.current == nil)
    }
}
