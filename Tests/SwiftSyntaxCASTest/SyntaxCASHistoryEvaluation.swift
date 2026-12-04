//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2014 - 2026 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

#if CAS
import CASKit
import Foundation
import SwiftParser
@_spi(RawSyntax) import SwiftSyntax
import SwiftSyntaxCAS
import XCTest

/// Evaluates SwiftSyntaxCAS as a cache of declarations, on swift-syntax's own
/// history: for each of the last `SWIFTSYNTAX_CAS_HISTORY` first-parent
/// commits of `main`, how many declarations of each modified file keep their
/// ID, and so their cache entries, and what computing the IDs costs. Run it
/// from the package root, in a release build:
///
///     swift build -c release --build-tests --traits CAS
///     SWIFTSYNTAX_CAS_HISTORY=200 xcrun xctest -XCTest SwiftSyntaxCASTest.SyntaxCASHistoryEvaluation \
///       .build/out/Products/Release/SwiftSyntaxCASTest.xctest
final class SyntaxCASHistoryEvaluation: XCTestCase {
  struct Totals {
    var files = 0
    var declarations = 0
    var leaves = 0
    var unchanged = 0
    var unchangedLeaves = 0
    var unchangedIgnoringTrivia = 0
    var unchangedLeavesIgnoringTrivia = 0
    var unchangedInterfaces = 0
    var unchangedLeafInterfaces = 0
    var newObjects = 0
    /// Objects, and bytes of their data, in the new versions.
    var objects = 0
    var objectBytes = 0
    var newObjectBytes = 0
    var sourceBytes = 0
    /// Seconds spent parsing, and computing IDs: without text keys, with text
    /// keys and an empty cache, and with text keys and a cache holding the
    /// previous version of the file.
    var parseTime = 0.0
    var fullTime = 0.0
    var coldTime = 0.0
    var warmTime = 0.0
    /// Seconds computing the IDs of the old version again, with text keys: a
    /// file that didn't change since the last build.
    var unchangedTime = 0.0
    var unchangedParseTime = 0.0
    /// Declarations whose ID found by text keys was checked against a full
    /// encoding, and those that differed.
    var checked = 0
    var mismatches = 0
    var textKeyConflicts = 0
  }

  func testEvaluateOnHistory() throws {
    guard let count = ProcessInfo.processInfo.environment["SWIFTSYNTAX_CAS_HISTORY"].flatMap(Int.init) else {
      throw XCTSkip("set SWIFTSYNTAX_CAS_HISTORY to a number of commits")
    }
    // The shared cache, as a build system would have across builds.
    let cache = CASStore.inMemory()
    let ignoringTriviaStore = CASStore.inMemory()
    // Generated files are rewritten wholesale by CodeGeneration changes, so
    // they are reported apart from hand-written ones.
    var byKind = ["hand-written": Totals(), "generated": Totals()]
    var commits = 0

    // Oldest first, so the cache only ever holds earlier versions.
    for commit in try git("log", "--first-parent", "--format=%H", "-n", "\(count)", "main").reversed() {
      let files = try git("diff", "--name-only", "--diff-filter=M", "\(commit)^", commit, "--", "Sources/*.swift")
      commits += 1
      for path in files {
        let old = try git("show", "\(commit)^:\(path)").joined(separator: "\n")
        let new = try git("show", "\(commit):\(path)").joined(separator: "\n")
        let kind = path.contains("/generated/") ? "generated" : "hand-written"
        try evaluate(old: old, new: new, cache, ignoringTriviaStore, &byKind[kind]!)
        byKind[kind]!.files += 1
      }
    }
    print("\n## SwiftSyntaxCAS as a declaration cache: swift-syntax's last \(commits) commits")
    for kind in ["hand-written", "generated"] {
      report(kind, byKind[kind]!)
    }
  }

  /// `SWIFTSYNTAX_CAS_TEXT_KEY_MINIMUM`, or the default.
  /// `SWIFTSYNTAX_CAS_POLICY`: `default` or `declarations`.
  static let policy: SyntaxCASPolicy =
    ProcessInfo.processInfo.environment["SWIFTSYNTAX_CAS_POLICY"] == "declarations" ? .declarations : .default

  static let textKeyMinimumLength =
    ProcessInfo.processInfo.environment["SWIFTSYNTAX_CAS_TEXT_KEY_MINIMUM"].flatMap(Int.init) ?? 512

  private func report(_ kind: String, _ totals: Totals) {
    func percent(_ part: Int, _ whole: Int) -> String {
      String(format: "%.1f%%", 100 * Double(part) / Double(max(whole, 1)))
    }
    func times(_ seconds: Double) -> String {
      String(format: "%.2f×", seconds / totals.parseTime)
    }
    let containers = totals.declarations - totals.leaves
    print(
      """

      ### \(kind.capitalized) files

      \(totals.files) modified files, \(totals.declarations) declarations in their new versions \
      (\(totals.leaves) leaves, \(containers) types and extensions containing others).

      | Declarations keeping their ID | Exact | Ignoring trivia | Interface |
      |---|---|---|---|
      | All | \(percent(totals.unchanged, totals.declarations)) | \(percent(totals.unchangedIgnoringTrivia, totals.declarations)) | \(percent(totals.unchangedInterfaces, totals.declarations)) |
      | Leaves (functions, properties, ...) | \(percent(totals.unchangedLeaves, totals.leaves)) | \(percent(totals.unchangedLeavesIgnoringTrivia, totals.leaves)) | \(percent(totals.unchangedLeafInterfaces, totals.leaves)) |
      | Containers (types, extensions) | \(percent(totals.unchanged - totals.unchangedLeaves, containers)) | \(percent(totals.unchangedIgnoringTrivia - totals.unchangedLeavesIgnoringTrivia, containers)) | \(percent(totals.unchangedInterfaces - totals.unchangedLeafInterfaces, containers)) |

      | Cost of the IDs of a freshly parsed file | Multiple of its parse time |
      |---|---|
      | Without text keys | \(times(totals.fullTime)) |
      | With text keys, empty cache | \(times(totals.coldTime)) |
      | With text keys, cache holding the previous version | \(times(totals.warmTime)) |
      | With text keys, unchanged file | \(String(format: "%.3f×", totals.unchangedTime / totals.unchangedParseTime)) |

      - Of the changed declarations (exact), \(percent(totals.unchangedInterfaces - totals.unchanged, totals.declarations - totals.unchanged)) \
      keep their interface: the changes are in bodies or trivia.
      - \(percent(totals.unchangedIgnoringTrivia - totals.unchanged, totals.declarations - totals.unchanged)) \
      of the exact changes are formatting or comments only.
      - New objects per modified file: \(String(format: "%.1f", Double(totals.newObjects) / Double(max(totals.files, 1)))), \
      \(String(format: "%.1f KiB", Double(totals.newObjectBytes) / Double(max(totals.files, 1)) / 1024)) of data.
      - Objects per file: \(String(format: "%.0f", Double(totals.objects) / Double(max(totals.files, 1)))), \
      \(String(format: "%.1f", Double(totals.objectBytes) / Double(max(totals.sourceBytes, 1)))) bytes of data per byte of source.
      - Parsing took \(String(format: "%.1f", totals.parseTime * 1000)) ms for \
      \(String(format: "%.1f", Double(totals.sourceBytes) / 1024 / 1024)) MiB.
      - Text keys: \(totals.checked) declaration IDs checked against a full encoding, \(totals.mismatches) \
      different; \(totals.textKeyConflicts) key conflicts.

      """
    )
  }

  private func evaluate(
    old: String,
    new: String,
    _ cache: CASStore,
    _ ignoringTriviaStore: CASStore,
    _ totals: inout Totals
  ) throws {
    func time<T>(_ body: () throws -> T) rethrows -> (T, Double) {
      let start = DispatchTime.now().uptimeNanoseconds
      let result = try body()
      return (result, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
    }

    // The previous build stored the old version in the cache.
    let (oldTree, oldParseTime) = time { Parser.parse(source: old) }
    let previous = SyntaxCAS(store: cache, policy: Self.policy, textKeyMinimumLength: Self.textKeyMinimumLength)
    try previous.store(oldTree, source: old)

    let (newTree, parseTime) = time { Parser.parse(source: new) }
    totals.parseTime += parseTime
    totals.sourceBytes += new.utf8.count
    // This build: a new process, so nothing is memoized.
    totals.unchangedParseTime += oldParseTime
    totals.unchangedTime += try time {
      try SyntaxCAS(store: cache, policy: Self.policy, textKeyMinimumLength: Self.textKeyMinimumLength).store(
        oldTree,
        source: old
      )
    }.1
    let current = SyntaxCAS(store: cache, policy: Self.policy, textKeyMinimumLength: Self.textKeyMinimumLength)
    let (newID, warmTime) = try time { try current.store(newTree, source: new) }
    totals.warmTime += warmTime
    totals.textKeyConflicts += current.statistics.textKeyConflicts
    totals.coldTime += try time {
      try SyntaxCAS(store: .inMemory(), policy: Self.policy, textKeyMinimumLength: Self.textKeyMinimumLength).store(
        newTree,
        source: new
      )
    }.1
    let full = SyntaxCAS(store: .inMemory(), policy: Self.policy)
    totals.fullTime += try time { try full.store(newTree) }.1

    let ignoringTrivia = SyntaxCAS(store: ignoringTriviaStore, policy: .ignoringTrivia)
    try ignoringTrivia.store(oldTree)
    try ignoringTrivia.store(newTree)

    let oldUnits = DeclarationCollector.collect(oldTree)
    let newUnits = DeclarationCollector.collect(newTree)
    let oldExact = Set(oldUnits.map { previous.id(of: $0.node)! })
    let oldIgnoringTrivia = Set(oldUnits.map { ignoringTrivia.id(of: $0.node)! })
    let oldInterfaces = try Set(oldUnits.map { try previous.interfaceID(of: $0.node)! })
    for unit in newUnits {
      let id = try XCTUnwrap(current.id(of: unit.node))
      // IDs found by text keys must be those a full encoding gives.
      totals.checked += 1
      if id != full.id(of: unit.node) {
        totals.mismatches += 1
      }
      totals.declarations += 1
      if unit.isLeaf { totals.leaves += 1 }
      if oldExact.contains(id) {
        totals.unchanged += 1
        if unit.isLeaf { totals.unchangedLeaves += 1 }
      }
      if oldIgnoringTrivia.contains(ignoringTrivia.id(of: unit.node)!) {
        totals.unchangedIgnoringTrivia += 1
        if unit.isLeaf { totals.unchangedLeavesIgnoringTrivia += 1 }
      }
      if oldInterfaces.contains(try XCTUnwrap(current.interfaceID(of: unit.node))) {
        totals.unchangedInterfaces += 1
        if unit.isLeaf { totals.unchangedLeafInterfaces += 1 }
      }
    }
    XCTAssertEqual(newID, full.id(of: newTree))

    let objectIDs = try current.objectIDs(of: newID)
    totals.objects += objectIDs.count
    for id in objectIDs {
      totals.objectBytes += try XCTUnwrap(try cache.load(XCTUnwrap(cache.ref(for: id)))).dataCount
    }

    // What the edit adds to the shared cache.
    let oldID = try XCTUnwrap(previous.id(of: oldTree))
    let added = try current.objectIDs(of: newID).subtracting(current.objectIDs(of: oldID))
    totals.newObjects += added.count
    for id in added {
      totals.newObjectBytes += try XCTUnwrap(try cache.load(XCTUnwrap(cache.ref(for: id)))).dataCount
    }
  }

  /// Runs git in the working directory, which `swift test` and these
  /// instructions set to the package root.
  private func git(_ arguments: String...) throws -> [String] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git"] + arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw NSError(domain: "git", code: Int(process.terminationStatus))
    }
    var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
    if lines.last == "" { lines.removeLast() }
    return lines
  }
}

/// The declarations a cache would key: a file's top-level items, and every
/// member of a type or extension, outside of bodies.
final class DeclarationCollector: SyntaxVisitor {
  struct Unit {
    let node: Syntax
    /// Whether no other declaration is inside it.
    var isLeaf = true
  }

  private var units: [Unit] = []
  private var stack: [Int] = []

  static func collect(_ file: SourceFileSyntax) -> [Unit] {
    let collector = DeclarationCollector(viewMode: .sourceAccurate)
    for item in file.statements {
      collector.push(Syntax(item))
      collector.walk(item)
      collector.stack.removeLast()
    }
    return collector.units
  }

  private func push(_ node: Syntax) {
    if let parent = stack.last {
      units[parent].isLeaf = false
    }
    units.append(Unit(node: node))
    stack.append(units.count - 1)
  }

  override func visit(_ node: MemberBlockItemSyntax) -> SyntaxVisitorContinueKind {
    push(Syntax(node))
    return .visitChildren
  }

  override func visitPost(_ node: MemberBlockItemSyntax) {
    stack.removeLast()
  }

  // Declarations inside bodies (local types) aren't units of their own.
  override func visit(_ node: CodeBlockSyntax) -> SyntaxVisitorContinueKind {
    .skipChildren
  }

  override func visit(_ node: AccessorBlockSyntax) -> SyntaxVisitorContinueKind {
    if case .getter = node.accessors { return .skipChildren }
    return .visitChildren
  }
}
#endif
