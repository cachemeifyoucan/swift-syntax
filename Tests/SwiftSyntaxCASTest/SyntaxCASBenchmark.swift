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

/// Measures storing swift-syntax's own sources. Set `SWIFTSYNTAX_CAS_BENCHMARK`
/// to run it, in a release build:
///
///     swift build -c release --build-tests --traits CAS
///     SWIFTSYNTAX_CAS_BENCHMARK=1 xcrun xctest -XCTest SyntaxCASBenchmark \
///       .build/out/Products/Release/SwiftSyntaxCASTest.xctest
final class SyntaxCASBenchmark: XCTestCase {
  func testMeasureSwiftSyntaxSources() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["SWIFTSYNTAX_CAS_BENCHMARK"] != nil)
    let files = try SyntaxCASTests.swiftFiles(in: "")
    let sources = try files.map { try String(contentsOf: $0, encoding: .utf8) }
    let sourceBytes = sources.reduce(0) { $0 + $1.utf8.count }

    func time<T>(_ body: () throws -> T) rethrows -> (T, Double) {
      let start = DispatchTime.now().uptimeNanoseconds
      let result = try body()
      return (result, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
    }
    func ms(_ seconds: Double) -> String { String(format: "%.1f ms", seconds * 1000) }
    func mib(_ bytes: Int) -> String { String(format: "%.2f MiB", Double(bytes) / 1024 / 1024) }

    // Parse, then store everything in memory.
    let (trees, parseTime) = time { sources.map { Parser.parse(source: $0) } }
    let memory = CASStore.inMemory()
    let cas = SyntaxCAS(store: memory)
    let (ids, storeTime) = try time { try trees.map { try cas.store($0) } }
    let (_, restoreTime) = try time { try trees.map { try SyntaxCAS(store: memory).store($0) } }

    // What the store holds: unique objects across all files.
    var unique: Set<CASID> = []
    for id in ids { unique.formUnion(try cas.objectIDs(of: id)) }
    var uniqueBytes = 0
    var uniqueRefs = 0
    for id in unique {
      let object = try XCTUnwrap(try memory.load(XCTUnwrap(memory.ref(for: id))))
      uniqueBytes += object.dataCount
      uniqueRefs += object.refCount
    }
    var itemNodes = 0
    for tree in trees {
      itemNodes += ItemCounter(viewMode: .all).count(tree)
    }

    // Persist: export every tree to an on-disk store.
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SyntaxCASBenchmark-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let disk = try CASStore.onDisk(path: directory.path)
    let (_, exportTime) = try time {
      for id in ids { _ = try disk.importObject(XCTUnwrap(memory.ref(for: id)), from: memory) }
    }
    let diskSize = try disk.storageSize() ?? 0

    // Load everything back from a freshly opened store: decoding and
    // validating every object.
    let (loaded, loadTime) = try time { () -> [Syntax] in
      let reopened = SyntaxCAS(store: try CASStore.onDisk(path: directory.path))
      return try ids.map { try reopened.load($0) }
    }
    for (tree, source) in zip(loaded, sources) {
      XCTAssertEqual(tree.description, source)
    }

    // `SWIFTSYNTAX_CAS_PROFILE=load|store` loops one phase, for a profiler.
    if let phase = ProcessInfo.processInfo.environment["SWIFTSYNTAX_CAS_PROFILE"] {
      let end = DispatchTime.now().uptimeNanoseconds + 8_000_000_000
      while DispatchTime.now().uptimeNanoseconds < end {
        if phase == "load" {
          let reopened = SyntaxCAS(store: disk)
          for id in ids { _ = try reopened.load(id) }
        } else {
          let fresh = SyntaxCAS(store: memory)
          for tree in trees { _ = try fresh.store(tree) }
        }
      }
    }

    // Edit the largest file: rename its first identifier, store it again.
    let largest = sources.indices.max { sources[$0].utf8.count < sources[$1].utf8.count }!
    let edited = RenameFirstIdentifier(viewMode: .sourceAccurate).rewrite(trees[largest])
    let objectsBefore = cas.statistics.storedObjects
    let (_, editStoreTime) = try time { try cas.store(edited) }
    let editObjects = cas.statistics.storedObjects - objectsBefore
    let (_, reparseTime) = time { Parser.parse(source: edited.description) }

    // Text keys (`store(_:source:)`): a subtree is keyed by a hash of its text
    // first, so a build finds what it stored before without encoding it.
    // Each phase is a new SyntaxCAS, as a new build process is, over one
    // store, as a persistent cache is; every tree is freshly parsed.
    let keyed = CASStore.inMemory()
    let (_, keyedColdTime) = try time {
      let fresh = SyntaxCAS(store: keyed)
      for (tree, source) in zip(trees, sources) { _ = try fresh.store(tree, source: source) }
    }
    let reparsed = sources.map { Parser.parse(source: $0) }
    let (_, keyedWarmTime) = try time {
      let fresh = SyntaxCAS(store: keyed)
      for (tree, source) in zip(reparsed, sources) { _ = try fresh.store(tree, source: source) }
    }
    let editedSource = edited.description
    let editedTree = Parser.parse(source: editedSource)
    var withEdit = Array(zip(reparsed, sources))
    withEdit[largest] = (editedTree, editedSource)
    var editedFileTime = 0.0
    let (_, keyedEditTime) = try time {
      let fresh = SyntaxCAS(store: keyed)
      for (index, (tree, source)) in withEdit.enumerated() {
        if index == largest {
          (_, editedFileTime) = try time { try fresh.store(tree, source: source) }
        } else {
          _ = try fresh.store(tree, source: source)
        }
      }
    }

    print(
      """

      ## SwiftSyntaxCAS on swift-syntax's own sources

      Corpus: \(files.count) files, \(mib(sourceBytes)) of source

      | Operation | Time |
      |---|---|
      | Parse every file | \(ms(parseTime)) |
      | Store every tree (in memory) | \(ms(storeTime)) |
      | Store them again, new SyntaxCAS (all objects exist) | \(ms(restoreTime)) |
      | Export to an on-disk store | \(ms(exportTime)) |
      | Load every tree from disk, validated | \(ms(loadTime)) |
      | Rename one identifier in the largest file (\(mib(sources[largest].utf8.count))) and store it | \(ms(editStoreTime)), \(editObjects) new objects |
      | Re-parse that file instead | \(ms(reparseTime)) |

      With text keys: each a new SyntaxCAS over one store, freshly parsed trees
      (parsing not included):

      | Build | Time |
      |---|---|
      | Every file, empty cache (first build) | \(ms(keyedColdTime)) |
      | Every file, unchanged (all in the cache) | \(ms(keyedWarmTime)) |
      | Every file, the largest edited (one identifier renamed) | \(ms(keyedEditTime)) (the edited file: \(ms(editedFileTime))) |

      | Space | |
      |---|---|
      | Source | \(mib(sourceBytes)) |
      | Unique objects | \(unique.count) (\(itemNodes) item nodes in the trees) |
      | Object data | \(mib(uniqueBytes)), \(uniqueRefs) refs |
      | On disk (store's accounting) | \(mib(Int(diskSize))) |

      """
    )
  }
}

/// Counts the nodes the default policy stores as objects.
final class ItemCounter: SyntaxVisitor {
  var items = 0

  func count(_ node: some SyntaxProtocol) -> Int {
    items = 1
    walk(node)
    return items
  }

  override func visit(_ node: CodeBlockItemSyntax) -> SyntaxVisitorContinueKind {
    items += 1
    return .visitChildren
  }

  override func visit(_ node: MemberBlockItemSyntax) -> SyntaxVisitorContinueKind {
    items += 1
    return .visitChildren
  }
}
#endif
