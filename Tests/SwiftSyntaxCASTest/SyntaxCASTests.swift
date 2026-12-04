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

final class RenameFirstIdentifier: SyntaxRewriter {
  var renamed = false

  override func visit(_ token: TokenSyntax) -> TokenSyntax {
    guard !renamed, case .identifier = token.tokenKind else { return token }
    renamed = true
    return token.with(\.tokenKind, .identifier("renamed"))
  }
}

final class SyntaxCASTests: XCTestCase {
  /// The swift-syntax sources, as test input: `SWIFTSYNTAX_SOURCES`, or the
  /// `Sources` directory of the working directory, which `swift test` sets to
  /// the package root. (`#filePath` can't be used: compilation caching may
  /// remap it.)
  static let sourcesDirectory = URL(
    fileURLWithPath: ProcessInfo.processInfo.environment["SWIFTSYNTAX_SOURCES"]
      ?? FileManager.default.currentDirectoryPath + "/Sources"
  )

  static func swiftFiles(in directory: String) throws -> [URL] {
    let root = sourcesDirectory.appendingPathComponent(directory)
    let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!
    return files.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
      .sorted { $0.path < $1.path }
  }

  func testRoundTripsSwiftSyntaxSources() throws {
    let cas = SyntaxCAS(store: .inMemory())
    for file in try Self.swiftFiles(in: "SwiftParser") {
      let source = try String(contentsOf: file, encoding: .utf8)
      let tree = Parser.parse(source: source)
      let id = try cas.store(tree)

      let loaded = try SyntaxCAS(store: cas.store).load(id, as: SourceFileSyntax.self)
      XCTAssertEqual(loaded.description, source, file.lastPathComponent)
      // Storing what was loaded gives back the same ID: the green trees are equal.
      XCTAssertEqual(try SyntaxCAS(store: cas.store).store(loaded), id, file.lastPathComponent)
    }
  }

  func testInvalidSourceRoundTrips() throws {
    let source = """
      func f( {
        let x = 0x  "unterminated
      }}} #if
      """
    let tree = Parser.parse(source: source)
    XCTAssertTrue(tree.hasError)
    let cas = SyntaxCAS(store: .inMemory())
    let id = try cas.store(tree)
    let loaded = try SyntaxCAS(store: cas.store).load(id, as: SourceFileSyntax.self)
    XCTAssertEqual(loaded.description, source)
    XCTAssertEqual(loaded.hasError, true)
    XCTAssertEqual(try SyntaxCAS(store: cas.store).store(loaded), id)
  }

  func testEqualSubtreesAreOneObject() throws {
    let cas = SyntaxCAS(store: .inMemory())
    let first = try cas.store(Parser.parse(source: "func a() {\n  return x\n}\n"))
    let second = try cas.store(Parser.parse(source: "func b() {\n  return x\n}\n"))
    let shared = try cas.objectIDs(of: first).intersection(cas.objectIDs(of: second))
    // `return x` is the same statement in both, wherever it is in the file.
    XCTAssertEqual(shared.count, 1)
  }

  func testEditsCreateFewObjects() throws {
    let source = try String(
      contentsOf: Self.sourcesDirectory.appendingPathComponent("SwiftParser/Parser.swift"),
      encoding: .utf8
    )
    let tree = Parser.parse(source: source)
    let cas = SyntaxCAS(store: .inMemory())
    let original = try cas.store(tree)
    let before = cas.statistics.storedObjects

    // Rename the first identifier in the file. The rewriter reuses every
    // node the edit doesn't touch, as an editor would.
    let edited = RenameFirstIdentifier(viewMode: .sourceAccurate).rewrite(tree)
    XCTAssertNotEqual(edited.description, tree.description)
    let editedID = try cas.store(edited)

    XCTAssertNotEqual(editedID, original)
    // Only the objects on the path to the edit are new.
    let newObjects = cas.statistics.storedObjects - before
    XCTAssertLessThanOrEqual(newObjects, 6)
    let all = try cas.objectIDs(of: original)
    let changed = try cas.objectIDs(of: editedID).subtracting(all)
    XCTAssertEqual(changed.count, newObjects)
    XCTAssertGreaterThan(all.count, 100)
  }

  func testSubtreeIDs() throws {
    let cas = SyntaxCAS(store: .inMemory())
    let first = Parser.parse(source: "struct A {\n  func f() {}\n  func g() {}\n}\n")
    let second = Parser.parse(source: "struct B {\n  func f() {}\n  func h() {}\n}\n")
    try cas.store(first)
    try cas.store(second)
    func members(_ file: SourceFileSyntax) -> [MemberBlockItemSyntax] {
      Array(file.statements.first!.item.cast(StructDeclSyntax.self).memberBlock.members)
    }
    let f1 = try XCTUnwrap(cas.id(of: members(first)[0]))
    let f2 = try XCTUnwrap(cas.id(of: members(second)[0]))
    XCTAssertEqual(f1, f2)  // The same function, in another type and file.
    XCTAssertNotEqual(cas.id(of: members(first)[1]), cas.id(of: members(second)[1]))
    XCTAssertNil(cas.id(of: members(first)[0].decl))  // Not an object: inline in its item.
  }

  func testIgnoringTrivia() throws {
    let cas = SyntaxCAS(store: .inMemory(), policy: .ignoringTrivia)
    let a = try cas.store(Parser.parse(source: "func f(x: Int) { return x }  // A\n"))
    let b = try cas.store(Parser.parse(source: "/// Docs.\nfunc f(x:Int){\n  return x\n}\n"))
    let c = try cas.store(Parser.parse(source: "func f(y: Int) { return y }\n"))
    XCTAssertEqual(a, b)
    XCTAssertNotEqual(a, c)
    XCTAssertEqual(try cas.load(a).description, "funcf(x:Int){returnx}")
    // Exact IDs see the difference.
    let exact = SyntaxCAS(store: cas.store)
    XCTAssertNotEqual(
      try exact.store(Parser.parse(source: "func f() {}\n")),
      try exact.store(Parser.parse(source: "func f() { }\n"))
    )
  }

  func testPersistence() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SyntaxCASTests-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = "struct S {\n  var x: Int // a comment\n  /// Docs.\n  func f() -> Int { x * 2 }\n}\n"
    let id: CASID
    do {
      id = try SyntaxCAS(store: .onDisk(path: directory.path)).store(Parser.parse(source: source))
    }
    let loaded = try SyntaxCAS(store: .onDisk(path: directory.path)).load(id, as: SourceFileSyntax.self)
    XCTAssertEqual(loaded.description, source)
  }

  func testPolicyIsPartOfTheID() throws {
    let tree = Parser.parse(source: "let x = 1\nlet y = 2\n")
    let store = CASStore.inMemory()
    let byItem = try SyntaxCAS(store: store).store(tree)
    let whole = try SyntaxCAS(store: store, policy: SyntaxCASPolicy(objectKinds: [])).store(tree)
    XCTAssertNotEqual(byItem, whole)
    XCTAssertEqual(try SyntaxCAS(store: store).objectIDs(of: whole).count, 1)
    // A tree stored with another policy doesn't validate under this one.
    XCTAssertThrowsError(try SyntaxCAS(store: store).load(whole))
    XCTAssertEqual(
      try SyntaxCAS(store: store, policy: SyntaxCASPolicy(objectKinds: [])).load(whole).description,
      tree.description
    )
  }

  func testMalformedObjectsAreRejected() throws {
    let store = CASStore.inMemory()
    let cas = SyntaxCAS(store: store)
    let id = try cas.store(Parser.parse(source: "let x = 1\n"))
    let object = try XCTUnwrap(try store.load(XCTUnwrap(store.ref(for: id))))
    var data = object.data
    data.append(0)  // A trailing byte.
    let refs = (0..<object.refCount).map { object.ref(at: $0) }
    let forged = store.id(of: try store.store(data: data, refs: refs))
    XCTAssertThrowsError(try SyntaxCAS(store: store).load(forged)) { error in
      guard case CASKitError.malformed = error else { return XCTFail("\(error)") }
    }
    // An object that isn't a syntax tree.
    let other = store.id(of: try store.store(data: Array("not syntax".utf8)))
    XCTAssertThrowsError(try SyntaxCAS(store: store).load(other))
  }
}
#endif
