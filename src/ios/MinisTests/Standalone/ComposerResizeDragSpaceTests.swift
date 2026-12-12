#!/usr/bin/env swift
// [FIX-261104-34] The composer resize handle follows the finger / pointer.
//
// Tester report 2026-11-03 (iPadOS and macOS): dragging the small bar above
// the input box does not track the finger and drops frames.
//
// Root cause: the handle is an overlay on the composer's top edge, and the
// composer grows upwards while it is dragged, so the handle moves with the
// drag. Its DragGesture used the default `.local` coordinate space, i.e. the
// handle's own moving frame. Each reported translation was finger travel minus
// the growth the previous event had already applied, so the composer stood
// still on every other event and moved at about half the finger's speed.
//
// Part 1 models that loop to show the stutter and that a fixed (global)
// space removes it. Part 2 pins the shipping source to the global space.
//
// Run: swift ComposerResizeDragSpaceTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) — expected true, got false")
    if !cond { failures += 1 }
}

/// Simulate a steady upward drag: the finger rises `step` points per event.
/// `handleMoves` = the space the translation is measured in moves with the
/// handle (the `.local` case). Returns the drag offset (composer growth)
/// after each event; layout applies each offset before the next event.
func simulate(events: Int, step: Double, handleMoves: Bool) -> [Double] {
    var offset = 0.0          // composerDragOffset (points the composer grew)
    var out: [Double] = []
    for i in 1...events {
        let finger = Double(i) * step
        // In the local space the handle has already moved up by `offset`.
        let translationUp = handleMoves ? finger - offset : finger
        offset = translationUp
        out.append(offset)
    }
    return out
}

print("▶️  1. model: a moving coordinate space feeds back")
do {
    let local = simulate(events: 8, step: 10, handleMoves: true)
    let global = simulate(events: 8, step: 10, handleMoves: false)
    print("     local : \(local.map { Int($0) })")
    print("     global: \(global.map { Int($0) })")
    let finger = (1...8).map { Double($0) * 10 }
    check("local space does not track the finger", local != finger)
    let stalls = zip(local.dropFirst(), local).filter { $0 == $1 }.count
    check("local space stalls on every other event of a steady drag", stalls == local.count / 2)
    check("…and ends at half the finger's travel", local.last == finger.last.map { $0 / 2 })
    check("global space tracks the finger exactly", global == finger)
}

print("▶️  2. the shipping handle measures in the global space")
do {
    let here = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let raw = (try? String(contentsOf: here.appendingPathComponent(
        "Views/Chat/AIChatView/AIChatView+ComposerControls.swift"), encoding: .utf8)) ?? ""
    guard !raw.isEmpty else {
        print("  ⏭  source not readable from \(#filePath)")
        exit(0)
    }
    let code = raw.components(separatedBy: "\n")
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
    guard let start = code.range(of: "private var composerResizeHandle: some View {"),
          let end = code.range(of: "private func toggleComposerHeight()", range: start.upperBound..<code.endIndex)
    else {
        check("composerResizeHandle found", false)
        exit(1)
    }
    let handle = String(code[start.upperBound..<end.lowerBound])
    check("the drag declares coordinateSpace: .global",
          handle.contains("DragGesture(minimumDistance: 2, coordinateSpace: .global)"))
    check("no DragGesture in the handle falls back to the local space",
          !handle.contains("DragGesture(minimumDistance: 2)"))
}

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)") }
exit(failures == 0 ? 0 : 1)
