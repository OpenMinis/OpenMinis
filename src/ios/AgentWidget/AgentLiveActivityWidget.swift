import ActivityKit
import SwiftUI
import WidgetKit

@available(iOSApplicationExtension 16.2, *)
struct AgentLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AgentActivityAttributes.self) { context in
            AgentLockScreenView(
                attributes: context.attributes,
                state: context.state,
                isStale: context.isStale
            )
            .modifier(LockScreenGlass())
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 3) {
                        Image(systemName: "sparkles")
                            .font(.caption2)
                        Text(context.state.soulName.isEmpty ? "Minis" : context.state.soulName)
                            .font(.caption.bold())
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.15), in: Capsule())
                    .padding(.leading, 8)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if context.state.allCompleted {
                        // [T-la-final-state] The shared outcome's glyph and
                        // tint: a failed / stopped / paused run is not green.
                        let outcome = context.state.sharedEndOutcome ?? .completed
                        HStack(spacing: 3) {
                            Image(systemName: outcome.symbolName)
                                .font(.caption)
                                .foregroundStyle(outcomeColor(outcome))
                            Text("\(context.state.sessions.count)")
                                .font(.caption.bold())
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(outcomeColor(outcome).opacity(0.18), in: Capsule())
                        .padding(.trailing, 8)
                    } else {
                        HStack(spacing: 3) {
                            Text("\(context.state.activeSessionCount)")
                                .font(.caption.bold())
                                .contentTransition(.numericText())
                            Text(context.state.activeSessionCount == 1 ? "session" : "sessions")
                                .font(.caption.bold())
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.15), in: Capsule())
                        .padding(.trailing, 8)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if let session = context.state.currentSession {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 0) {
                                Image(systemName: "bubble.left.fill")
                                    .font(.caption)
                                    .foregroundStyle(.blue)
                                    .padding(.trailing, 5)
                                Text(session.title)
                                    .font(.callout.bold())
                                    .lineLimit(1)
                                    // [T-la-row-width] Laid out before the Spacer,
                                    // so it takes all the free width before it truncates.
                                    .layoutPriority(1)
                                if context.state.activeSessionCount > 1 {
                                    Text("\(context.state.carouselIndex + 1)/\(context.state.activeSessionCount)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                        .fixedSize()
                                        .padding(.leading, 4)
                                }
                                Spacer(minLength: 6)
                                // [T-ios-live-activity-soft-finish] Hide the
                                // running timer once the task is completed — the
                                // soft-finished state is a resting view, so the
                                // .timer must stop ticking (it kept counting up
                                // even after "Completed" showed). Matches the Lock
                                // Screen view's guard.
                                if !session.isCompleted, session.showsRunClock {
                                    Text("00:00")
                                        .font(.caption2.monospacedDigit())
                                        .fixedSize()
                                        .hidden()
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .overlay {
                                            RunClock(session: session, startDate: context.attributes.startDate)
                                        }
                                        .background(.white.opacity(0.12), in: Capsule())
                                } else if let finishedAt = context.state.finishedAt {
                                    // [T-ios-live-activity-privacy-duration]
                                    // Resting state: static total run time in
                                    // the slot the live timer occupied.
                                    Text(totalRunTime(from: context.attributes.startDate, to: finishedAt))
                                        .font(.caption2.monospacedDigit())
                                        .fixedSize()
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.white.opacity(0.12), in: Capsule())
                                }
                            }
                            if session.isCompleted {
                                HStack(alignment: .top, spacing: 5) {
                                    Image(systemName: session.endKind.symbolName)
                                        .font(.caption)
                                        .foregroundStyle(outcomeColor(session.endKind))
                                    if let line = finishedLine(session) {
                                        Text(line)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .layoutPriority(1)
                                    }
                                    Spacer()
                                    // [T-ios-live-activity-privacy-mode] Loop count is
                                    // agent activity metadata — hidden in Privacy Mode.
                                    if !context.state.privacyMode {
                                        Text("Loop \(session.loopIteration)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.tertiary)
                                            .fixedSize()
                                    }
                                }
                            } else {
                                HStack(spacing: 5) {
                                    Image(systemName: session.toolIcon)
                                        .font(.caption)
                                        .foregroundStyle(session.isScheduledWait ? .orange : .blue)
                                        .id(session.toolIcon)
                                        .transition(.opacity.animation(.easeInOut(duration: 0.35)))
                                    Text(session.toolStatus)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.85)
                                        .layoutPriority(1)
                                        .contentTransition(.interpolate)
                                    Spacer()
                                    if !context.state.privacyMode, !session.isScheduledWait {
                                        Text("Loop \(session.loopIteration)")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.tertiary)
                                            .fixedSize()
                                    }
                                }
                            }
                            if context.isStale, !context.state.allCompleted {
                                StaleNotice()
                            }
                        }
                        .padding(.leading, 8)
                        .padding(.trailing, 8)
                        .padding(.top, 4)
                    }
                }
            } compactLeading: {
                HStack(spacing: 3) {
                    Image(systemName: "list.bullet.circle")
                        .font(.callout)
                    Text("\(context.state.activeSessionCount)")
                        .font(.callout.bold())
                        .contentTransition(.numericText())
                }
            } compactTrailing: {
                CompactTrailingView(state: context.state)
            } minimal: {
                MinimalIconView(state: context.state)
            }
        }
    }
}

// MARK: - Audio Toggle Pill (T-ios-live-activity-audio-toggle)

/// Small capsule matching the Agent-identity pill's styling, showing the current
/// play/pause state of the app's audio narration. On iOS 17+ it's an interactive
/// `Button(intent:)` that toggles playback without opening the app; on iOS 16.x
/// (no `Button(intent:)` in Live Activities) it degrades to a status-only glyph.
@available(iOSApplicationExtension 16.2, *)
struct AudioTogglePill: View {
    /// [T-la-mute-sync] The app's read-aloud mute: the button toggles it.
    let isMuted: Bool
    /// [T-la-glass] The Lock Screen card passes its scheme-aware colours; the
    /// Dynamic Island keeps the white-on-black defaults.
    var glyphColor: Color = .white
    var fill: Color = .white.opacity(0.15)

    private var glyph: some View {
        // Speaker glyphs, not the generic transport play/pause pair: this control
        // governs SPEECH (read-aloud), and a speaker reads as "voice" where
        // play/pause reads as "media player". State-indicating (what IS happening),
        // matching the in-app capsule's speaker button — wave = not muted,
        // slash = muted.
        Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            .font(.caption2.bold())
            .foregroundStyle(glyphColor)
            // The two speaker glyphs have different intrinsic widths (the wave
            // variant is wider), so a fixed 16pt box would clip one of them and
            // make the capsule jump on toggle. Give it room and center.
            .frame(width: 20, height: 16)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(fill, in: Capsule())
            // Swap the glyph with a fade so the icon flips smoothly when the
            // toggle intent lands. `.id` forces the transition per state.
            .id(isMuted)
            .transition(.opacity.animation(.easeInOut(duration: 0.2)))
    }

    var body: some View {
        if #available(iOSApplicationExtension 17.0, *) {
            Button(intent: AudioTogglePlaybackIntent()) {
                glyph
            }
            .buttonStyle(.plain)
        } else {
            glyph
        }
    }
}

// MARK: - Lock Screen View

@available(iOSApplicationExtension 16.2, *)
struct AgentLockScreenView: View {
    let attributes: AgentActivityAttributes
    let state: AgentActivityAttributes.ContentState
    /// [T-la-stale] The running state's staleDate passed with no newer push:
    /// the app is likely suspended and the card may no longer be current.
    var isStale: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    /// [T-la-glass] Matches the tint `LockScreenGlass` picks: light text on the
    /// dark glass, dark text on the light glass.
    private var onDarkGlass: Bool { colorScheme == .dark || isLuminanceReduced }
    /// Secondary text is solid-ish rather than `.secondary` (~60%): over a
    /// see-through card that dimmed further against busy wallpaper.
    private var secondaryText: Color { onDarkGlass ? .white.opacity(0.75) : .black.opacity(0.7) }
    private var capsuleFill: Color { onDarkGlass ? .white.opacity(0.15) : .black.opacity(0.08) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                HStack(spacing: 3) {
                    Image(systemName: "sparkles")
                        .font(.caption2)
                    Text(state.soulName.isEmpty ? "Minis" : state.soulName)
                        .font(.caption.bold())
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(capsuleFill, in: Capsule())
                // [T-ios-live-activity-audio-toggle] Audio play/pause control on
                // the Lock Screen too, beside the identity capsule.
                if state.isAudioLoaded {
                    AudioTogglePill(isMuted: state.isAudioMuted,
                                    glyphColor: onDarkGlass ? .white : .black,
                                    fill: capsuleFill)
                }
                Spacer()
                // [T-ios-live-activity-status-summary] Text-only progress.
                //
                // The green checkmark that used to sit here duplicated the one
                // already drawn on each completed task row below (see
                // `session.isCompleted` further down) — same glyph, same
                // colour, ~40pt apart. The row icon is the one that carries
                // per-task meaning, so this badge drops the icon and keeps only
                // the count, which is the thing the row cannot show.
                //
                // The capsule tint still distinguishes the two states, so
                // removing the glyph costs no information.
                if state.allCompleted {
                    // [T-la-final-state] "Stopped" / "Paused" / "Failed" when
                    // every session ended that way; a mix stays "N done".
                    let outcome = state.sharedEndOutcome ?? .completed
                    Text(outcome == .completed ? doneSummary(state.sessions.count) : outcomeLabel(outcome))
                        .font(.caption.bold())
                        .contentTransition(.numericText())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(outcomeColor(outcome).opacity(0.18), in: Capsule())
                } else {
                    Text(doingSummary(state.activeSessionCount))
                        .font(.caption.bold())
                        .contentTransition(.numericText())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(capsuleFill, in: Capsule())
                }
            }

            if let session = state.currentSession {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Image(systemName: "bubble.left.fill")
                            .font(.caption)
                            .foregroundStyle(.blue)
                        Text(session.title)
                            .font(.subheadline.bold())
                            .lineLimit(1)
                            // [T-la-row-width] See the status line below.
                            .layoutPriority(1)
                        if state.activeSessionCount > 1 {
                            Text("\(state.carouselIndex + 1)/\(state.activeSessionCount)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(secondaryText)
                                .fixedSize()
                        }
                        Spacer(minLength: 6)
                        if !session.isCompleted, session.showsRunClock {
                            Text("00:00")
                                .font(.caption2.monospacedDigit())
                                // [T-la-row-width] The title has layout priority;
                                // the capsule keeps its size.
                                .fixedSize()
                                .hidden()
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .overlay {
                                    RunClock(session: session, startDate: attributes.startDate,
                                             secondaryStyle: AnyShapeStyle(secondaryText))
                                }
                                .background(capsuleFill, in: Capsule())
                        } else if let finishedAt = state.finishedAt {
                            // [T-ios-live-activity-privacy-duration] Static
                            // total run time in the resting state.
                            Text(totalRunTime(from: attributes.startDate, to: finishedAt))
                                .font(.caption2.monospacedDigit())
                                .fixedSize()
                                .foregroundStyle(secondaryText)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(capsuleFill, in: Capsule())
                        }
                    }
                    if session.isCompleted {
                        HStack(alignment: .top, spacing: 5) {
                            Image(systemName: session.endKind.symbolName)
                                .font(.caption)
                                .foregroundStyle(outcomeColor(session.endKind))
                            if let line = finishedLine(session) {
                                Text(line)
                                    .font(.caption)
                                    .foregroundStyle(secondaryText)
                                    .lineLimit(1)
                            }
                        }
                    } else {
                        HStack(spacing: 5) {
                            Image(systemName: session.toolIcon)
                                .font(.caption)
                                .foregroundStyle(session.isScheduledWait ? .orange : .blue)
                                .id(session.toolIcon)
                                .transition(.opacity.animation(.easeInOut(duration: 0.35)))
                            Text(session.toolStatus)
                                .font(.caption)
                                .foregroundStyle(secondaryText)
                                .lineLimit(1)
                                // [T-la-row-width] A lineLimit(1) Text and a Spacer of
                                // equal priority split the free width, so "Next run ·
                                // 14/20" was cut to "Next run · 14/…" beside an empty
                                // half row. Priority 1 lays the text out first; it
                                // shrinks a little, then truncates, only when the row
                                // is really full.
                                .minimumScaleFactor(0.85)
                                .layoutPriority(1)
                                .contentTransition(.interpolate)
                            Spacer()
                            // [T-ios-live-activity-privacy-mode] Hide loop count.
                            // [T-live-activity-scheduled] A waiting card has no loop.
                            if !state.privacyMode, !session.isScheduledWait {
                                Text("Loop \(session.loopIteration)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(secondaryText)
                                    .fixedSize()
                            }
                        }
                    }
                }
            }
            if isStale, !state.allCompleted {
                StaleNotice()
            }
        }
        .padding()
    }
}

// MARK: - Lock Screen glass

/// [T-la-glass] A translucent `activityBackgroundTint` makes the system draw the
/// Lock Screen card as frosted glass over the wallpaper (iOS 26+ adds a rim);
/// `nil` is an opaque black / white slab. Do not add `.glassEffect` or a
/// material here: inside a Live Activity `.glassEffect` blanks the content.
/// Light Mode gets a milky tint with dark text, so text never sits white on a
/// light card. Always-On renders as Dark Mode and dims, so it takes a deeper
/// tint. The Dynamic Island background cannot be tinted and is unaffected.
@available(iOSApplicationExtension 16.2, *)
private struct LockScreenGlass: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    func body(content: Content) -> some View {
        let dark = colorScheme == .dark || isLuminanceReduced
        content
            .activityBackgroundTint(dark
                ? Color.black.opacity(isLuminanceReduced ? 0.45 : 0.25)
                : Color.white.opacity(0.6))
            // The system "End" button under the card follows the text colour.
            .activitySystemActionForegroundColor(dark ? .white : .black)
    }
}

// MARK: - Minimal Icon (multi-Activity collapsed state)

/// When several Live Activities collapse into per-app minimal dots, this is the
/// single icon iOS shows for ours. It alternates each refresh between the
/// most-recently-invoked tool's icon and the session-count badge, so the user
/// gets both "what's running right now" and "how many tasks" over time.
@available(iOSApplicationExtension 16.2, *)
struct MinimalIconView: View {
    let state: AgentActivityAttributes.ContentState

    var body: some View {
        if state.minimalShowsTool && !state.latestToolIcon.isEmpty {
            Image(systemName: state.latestToolIcon)
                .font(.caption)
                .foregroundStyle(.blue)
                .id(state.latestToolIcon)
                .transition(.opacity.animation(.easeInOut(duration: 0.35)))
        } else {
            ZStack {
                Image(systemName: "list.bullet.circle")
                    .font(.caption)
                Text("\(state.activeSessionCount)")
                    .font(.system(size: 7, weight: .bold).monospacedDigit())
                    .offset(x: 6, y: -6)
            }
        }
    }
}

// MARK: - Compact Trailing

@available(iOSApplicationExtension 16.2, *)
struct CompactTrailingView: View {
    let state: AgentActivityAttributes.ContentState

    var body: some View {
        let icon = state.currentSession?.toolIcon ?? "ellipsis.circle"
        let finished = state.currentSession.map { $0.isCompleted ? $0.endKind : nil } ?? nil
        Image(systemName: icon)
            .font(.body)
            .foregroundStyle(finished.map(outcomeColor) ?? .blue)
            .id(icon)
            .transition(.opacity.animation(.easeInOut(duration: 0.35)))
    }
}

// MARK: - Duration formatting

/// [T-ios-live-activity-privacy-duration] Static "total run time" string for
/// the completed resting state (e.g. "3m 12s", "1h 5m"). System formatter →
/// localized unit abbreviations without any catalog dependency.
/// [T-live-activity-scheduled] The time capsule on a card: how long the task
/// has run, or, on a card waiting for its next scheduled run, the countdown to
/// it. Both are system-rendered timers, so the activity needs no per-second
/// update.
@available(iOSApplicationExtension 16.2, *)
struct RunClock: View {
    let session: LiveSessionSnapshot
    let startDate: Date
    /// [T-la-glass] The Lock Screen card's secondary colour; the Dynamic Island
    /// keeps the hierarchical default.
    var secondaryStyle: AnyShapeStyle = AnyShapeStyle(.secondary)

    var body: some View {
        if session.isScheduledWait, let next = session.nextRunAt {
            Text(timerInterval: Date()...max(next, Date()), countsDown: true)
                .font(.caption2.monospacedDigit())
                .multilineTextAlignment(.center)
                .foregroundStyle(.orange)
        } else {
            Text(startDate, style: .timer)
                .font(.caption2.monospacedDigit())
                .multilineTextAlignment(.center)
                .foregroundStyle(secondaryStyle)
        }
    }
}

extension LiveSessionSnapshot {
    /// A card waiting on another task's completion has no time to show.
    var showsRunClock: Bool { !(isScheduledWait && nextRunAt == nil) }
}

@available(iOSApplicationExtension 16.2, *)
func totalRunTime(from start: Date, to end: Date) -> String {
    let formatter = DateComponentsFormatter()
    let interval = end.timeIntervalSince(start)
    formatter.allowedUnits = interval >= 3600 ? [.hour, .minute] : [.minute, .second]
    formatter.unitsStyle = .abbreviated
    return formatter.string(from: max(0, interval)) ?? ""
}

// MARK: - ContentState helpers

@available(iOS 16.2, *)
extension AgentActivityAttributes.ContentState {
    var currentSession: LiveSessionSnapshot? {
        guard !sessions.isEmpty else { return nil }
        let idx = carouselIndex % sessions.count
        return sessions[idx]
    }

    var distinctToolIcons: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for s in sessions {
            if seen.insert(s.toolIcon).inserted {
                result.append(s.toolIcon)
            }
        }
        return result
    }
}

// MARK: - Status summary text

// [T-ios-live-activity-status-summary] The Lock Screen badge's progress text.
//
// Whole-phrase keys, not "\(n) " + a separate word. English puts the count
// first ("2 doing") and Chinese puts it last ("进行中 2"), so a
// number-plus-noun concatenation cannot express both — the count has to be an
// argument inside the localized string, letting each locale place it.
//
// `String.LocalizedStringResource` (not `String(localized:)`) because this runs
// in the widget extension: it resolves against the extension's own bundle at
// render time, which is what lets a Live Activity follow the device language.
//
// Plurals are handled by the catalog's plural rules rather than a Swift
// ternary, so a locale with more than two forms (ru has three) is expressible
// without touching this code.

/// "1 done" / "3 done" — English; "已完成 1" — Chinese.
@available(iOS 16.2, *)
private func doneSummary(_ count: Int) -> String {
    String(localized: "live_activity.status.done",
           defaultValue: "\(count) done",
           comment: "Lock Screen Live Activity badge: how many agent tasks finished. The number may be placed wherever the language needs it.")
}

/// "1 doing" / "2 doing" — English; "进行中 2" — Chinese.
@available(iOS 16.2, *)
private func doingSummary(_ count: Int) -> String {
    String(localized: "live_activity.status.doing",
           defaultValue: "\(count) doing",
           comment: "Lock Screen Live Activity badge: how many agent tasks are still running. The number may be placed wherever the language needs it.")
}

// MARK: - Final state & staleness [T-la-final-state] [T-la-stale]

@available(iOS 16.2, *)
func outcomeColor(_ outcome: LiveSessionEndOutcome) -> Color {
    switch outcome {
    case .completed: return .green
    case .failed: return .red
    case .stopped, .paused: return .orange
    }
}

/// The text beside a finished row: the reply summary, or for a run that did not
/// complete (whose stored reply is not what happened) the outcome itself.
@available(iOS 16.2, *)
func finishedLine(_ session: LiveSessionSnapshot) -> String? {
    if !session.lastMessage.isEmpty { return session.lastMessage }
    return session.endKind == .completed ? nil : outcomeLabel(session.endKind)
}

@available(iOS 16.2, *)
func outcomeLabel(_ outcome: LiveSessionEndOutcome) -> String {
    switch outcome {
    case .completed:
        return String(localized: "live_activity.outcome.completed", defaultValue: "Completed",
                      comment: "Live Activity: an agent task finished normally.")
    case .failed:
        return String(localized: "live_activity.outcome.failed", defaultValue: "Failed",
                      comment: "Live Activity: an agent task ended with an error.")
    case .stopped:
        return String(localized: "live_activity.outcome.stopped", defaultValue: "Stopped",
                      comment: "Live Activity: the user stopped an agent task before it finished.")
    case .paused:
        return String(localized: "live_activity.outcome.paused", defaultValue: "Paused",
                      comment: "Live Activity: an agent task did not finish (e.g. background time ran out) and can be continued in the app.")
    }
}

/// Shown on a running card whose staleDate passed: the app has not updated it
/// for a while (usually suspended in the background), so it may be behind.
@available(iOS 16.2, *)
struct StaleNotice: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                .font(.caption2)
            Text(String(localized: "live_activity.stale",
                        defaultValue: "May be out of date. Open Minis to check.",
                        comment: "Live Activity: shown when the running task's card has not been updated for a while because the app was suspended in the background."))
                .font(.caption2)
                .lineLimit(1)
        }
        .foregroundStyle(.orange)
    }
}
