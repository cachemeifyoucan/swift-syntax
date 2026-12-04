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
/// ID, and so their cache entries. Run it from the package root, in a release
/// build:
///
///     swift build -c release --build-tests --traits CAS
///     SWIFTSYNTAX_CAS_HISTORY=200 xcrun xctest -XCTest SwiftSyntaxCASTest.SyntaxCASHistoryEvaluation \
///       .build/out/Products/Release/SwiftSyntaxCASTest.xctest
final class SyntaxCASHistoryEvaluation: XCTestCase {
  struct Totals {
    var commits = 0
    var files = 0
    var declarations = 0
    var leaves = 0
    var unchanged = 0
    var unchangedLeaves = 0
    var unchangedIgnoringTrivia = 0
    var unchangedLeavesIgnoringTrivia = 0
    /// Declarations whose interface (trivia and bodies left out) is unchanged.
    var unchangedInterfaces = 0
    var unchangedLeafInterfaces = 0
    var oldDeclarations = 0
    var newObjects = 0
    var newObjectBytes = 0
    var parseTime = 0.0
    var idTime = 0.0
    var sourceBytes = 0
  }

  func testEvaluateOnHistory() throws {
    guard let count = ProcessInfo.processInfo.environment["SWIFTSYNTAX_CAS_HISTORY"].flatMap(Int.init) else {
      throw XCTSkip("set SWIFTSYNTAX_CAS_HISTORY to a number of commits")
    }
    let exactStore = CASStore.inMemory()
    let ignoringTriviaStore = CASStore.inMemory()
    // Generated files are rewritten wholesale by CodeGeneration changes, so
    // they are reported apart from hand-written ones.
    var byKind = ["hand-written": Totals(), "generated": Totals()]
    var commits = 0

    for commit in try git("log", "--first-parent", "--format=%H", "-n", "\(count)", "main") {
      let files = try git("diff", "--name-only", "--diff-filter=M", "\(commit)^", commit, "--", "Sources/*.swift")
      commits += 1
      for path in files {
        let old = try git("show", "\(commit)^:\(path)").joined(separator: "\n")
        let new = try git("show", "\(commit):\(path)").joined(separator: "\n")
        let kind = path.contains("/generated/") ? "generated" : "hand-written"
        try evaluate(old: old, new: new, exactStore, ignoringTriviaStore, &byKind[kind]!)
        byKind[kind]!.files += 1
      }
    }
    print("\n## SwiftSyntaxCAS as a declaration cache: swift-syntax's last \(commits) commits")
    for kind in ["hand-written", "generated"] {
      report(kind, byKind[kind]!)
    }
  }

  private func report(_ kind: String, _ totals: Totals) {

    func percent(_ part: Int, _ whole: Int) -> String {
      String(format: "%.1f%%", 100 * Double(part) / Double(max(whole, 1)))
    }
    let containers = totals.declarations - totals.leaves
    let unchangedContainers = totals.unchanged - totals.unchangedLeaves
    let unchangedContainersIgnoringTrivia = totals.unchangedIgnoringTrivia - totals.unchangedLeavesIgnoringTrivia
    print(
      """

      ### \(kind.capitalized) files

      \(totals.files) modified files, \(totals.declarations) declarations in their new versions \
      (\(totals.leaves) leaves, \(containers) types and extensions containing others).

      | Declarations keeping their ID | Exact | Ignoring trivia | Interface |
      |---|---|---|---|
      | All | \(percent(totals.unchanged, totals.declarations)) | \(percent(totals.unchangedIgnoringTrivia, totals.declarations)) | \(percent(totals.unchangedInterfaces, totals.declarations)) |
      | Leaves (functions, properties, ...) | \(percent(totals.unchangedLeaves, totals.leaves)) | \(percent(totals.unchangedLeavesIgnoringTrivia, totals.leaves)) | \(percent(totals.unchangedLeafInterfaces, totals.leaves)) |
      | Containers (types, extensions) | \(percent(unchangedContainers, containers)) | \(percent(unchangedContainersIgnoringTrivia, containers)) | \(percent(totals.unchangedInterfaces - totals.unchangedLeafInterfaces, containers)) |

      - Of the changed declarations (exact), \(percent(totals.unchangedInterfaces - totals.unchanged, totals.declarations - totals.unchanged)) \
      changed only in bodies, trivia, or both: their interface is the same.

      - Changed declarations: \(totals.declarations - totals.unchanged) exact, \
      \(totals.declarations - totals.unchangedIgnoringTrivia) ignoring trivia: \
      \(percent(totals.unchangedIgnoringTrivia - totals.unchanged, totals.declarations - totals.unchanged)) \
      of the exact changes are formatting or comments only.
      - New objects per modified file: \(String(format: "%.1f", Double(totals.newObjects) / Double(max(totals.files, 1)))), \
      \(String(format: "%.1f KiB", Double(totals.newObjectBytes) / Double(max(totals.files, 1)) / 1024)) of data.
      - Cost of the IDs of a freshly parsed file: \(String(format: "%.2f", totals.idTime / totals.parseTime))× \
      its parse time (\(String(format: "%.1f", totals.parseTime * 1000)) ms parsing, \
      \(String(format: "%.1f", totals.idTime * 1000)) ms encoding and hashing \
      \(String(format: "%.1f", Double(totals.sourceBytes) / 1024 / 1024)) MiB).

      """
    )
  }

  private func evaluate(
    old: String,
    new: String,
    _ exactStore: CASStore,
    _ ignoringTriviaStore: CASStore,
    _ totals: inout Totals
  ) throws {
    let oldTree = Parser.parse(source: old)
    let start = DispatchTime.now().uptimeNanoseconds
    let newTree = Parser.parse(source: new)
    let parsed = DispatchTime.now().uptimeNanoseconds
    // A fresh SyntaxCAS has nothing memoized: this is the cost of the IDs of
    // a file parsed from scratch, as in a new compiler process.
    let exact = SyntaxCAS(store: exactStore)
    try exact.store(newTree)
    let hashed = DispatchTime.now().uptimeNanoseconds
    totals.parseTime += Double(parsed - start) / 1e9
    totals.idTime += Double(hashed - parsed) / 1e9
    totals.sourceBytes += new.utf8.count

    try exact.store(oldTree)
    let ignoringTrivia = SyntaxCAS(store: ignoringTriviaStore, policy: .ignoringTrivia)
    try ignoringTrivia.store(oldTree)
    try ignoringTrivia.store(newTree)

    // Interfaces: the same trees with every body emptied, ignoring trivia.
    let interfaces = SyntaxCAS(store: ignoringTriviaStore, policy: .ignoringTrivia)
    let oldInterface = BodyRemover(viewMode: .all).rewrite(oldTree).cast(SourceFileSyntax.self)
    let newInterface = BodyRemover(viewMode: .all).rewrite(newTree).cast(SourceFileSyntax.self)
    try interfaces.store(oldInterface)
    try interfaces.store(newInterface)
    let oldInterfaces = Set(DeclarationCollector.collect(oldInterface).map { interfaces.id(of: $0.node)! })
    let newInterfaceUnits = DeclarationCollector.collect(newInterface)

    let oldUnits = DeclarationCollector.collect(oldTree)
    let newUnits = DeclarationCollector.collect(newTree)
    precondition(newInterfaceUnits.count == newUnits.count)
    let oldExact = Set(oldUnits.map { exact.id(of: $0.node)! })
    let oldIgnoringTrivia = Set(oldUnits.map { ignoringTrivia.id(of: $0.node)! })
    totals.oldDeclarations += oldUnits.count
    for (unit, interfaceUnit) in zip(newUnits, newInterfaceUnits) {
      if oldInterfaces.contains(interfaces.id(of: interfaceUnit.node)!) {
        totals.unchangedInterfaces += 1
        if unit.isLeaf { totals.unchangedLeafInterfaces += 1 }
      }
      totals.declarations += 1
      if unit.isLeaf { totals.leaves += 1 }
      if oldExact.contains(exact.id(of: unit.node)!) {
        totals.unchanged += 1
        if unit.isLeaf { totals.unchangedLeaves += 1 }
      }
      if oldIgnoringTrivia.contains(ignoringTrivia.id(of: unit.node)!) {
        totals.unchangedIgnoringTrivia += 1
        if unit.isLeaf { totals.unchangedLeavesIgnoringTrivia += 1 }
      }
    }

    // What the edit adds to a shared cache.
    let added = try exact.objectIDs(of: exact.id(of: newTree)!).subtracting(exact.objectIDs(of: exact.id(of: oldTree)!))
    totals.newObjects += added.count
    for id in added {
      totals.newObjectBytes += try XCTUnwrap(try exactStore.load(XCTUnwrap(exactStore.ref(for: id)))).dataCount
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

/// Empties every body: what a declaration looks like to others.
final class BodyRemover: SyntaxRewriter {
  override func visit(_ node: CodeBlockSyntax) -> CodeBlockSyntax {
    node.with(\.statements, [])
  }

  override func visit(_ node: AccessorBlockSyntax) -> AccessorBlockSyntax {
    guard case .getter = node.accessors else { return super.visit(node) }
    return node.with(\.accessors, .getter([]))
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
