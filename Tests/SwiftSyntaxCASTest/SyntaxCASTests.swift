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
@_spi(Testing) import SwiftSyntaxCAS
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

  func testTextKeysReuseObjects() throws {
    let store = CASStore.inMemory()
    let source = "struct S {\n  func f() -> Int { 1 }\n  func g() {}\n}\n\nlet x = 1\n"
    let first = SyntaxCAS(store: store, textKeyMinimumLength: 0)
    let firstTree = Parser.parse(source: source)
    let id = try first.store(firstTree, source: source)

    // Another process parses the same text: the whole file is one lookup.
    let second = SyntaxCAS(store: store, textKeyMinimumLength: 0)
    let secondTree = Parser.parse(source: source)
    XCTAssertEqual(try second.store(secondTree, source: source), id)
    XCTAssertEqual(second.statistics.storedObjects, 0)
    XCTAssertEqual(second.statistics.reusedObjects, 1)
    // Subtrees it skipped still have IDs, resolved through the file's object.
    let member = secondTree.statements.first!.item.cast(StructDeclSyntax.self).memberBlock.members.first!
    let firstMember = firstTree.statements.first!.item.cast(StructDeclSyntax.self).memberBlock.members.first!
    XCTAssertEqual(second.id(of: member), first.id(of: firstMember))

    // An edit: only what changed is encoded, and the IDs are the full ones.
    let edited = source.replacingOccurrences(of: "{ 1 }", with: "{ 2 }")
    let third = SyntaxCAS(store: store, textKeyMinimumLength: 0)
    let editedTree = Parser.parse(source: edited)
    let editedID = try third.store(editedTree, source: edited)
    XCTAssertGreaterThan(third.statistics.reusedObjects, 0)
    XCTAssertLessThanOrEqual(third.statistics.storedObjects, 4)
    XCTAssertEqual(editedID, try SyntaxCAS(store: .inMemory()).store(Parser.parse(source: edited)))
    XCTAssertEqual(third.statistics.textKeyConflicts, 0)

    // By default, only the root and objects of 512 bytes or more are keyed:
    // the members here are encoded again, the file isn't.
    let fourth = SyntaxCAS(store: store)
    try fourth.store(Parser.parse(source: edited), source: edited)
    XCTAssertEqual(fourth.statistics.reusedObjects, 1)
    XCTAssertEqual(fourth.statistics.storedObjects, 0)
  }

  func testInterfaceIDs() throws {
    let cas = SyntaxCAS(store: .inMemory())
    func store(_ source: String) throws -> (file: CASID, type: CASID, member: CASID) {
      let tree = Parser.parse(source: source)
      try cas.store(tree, source: source)
      let type = tree.statements.first!
      let member = type.item.cast(StructDeclSyntax.self).memberBlock.members.first!
      return (
        try XCTUnwrap(cas.interfaceID(of: tree)), try XCTUnwrap(cas.interfaceID(of: type)),
        try XCTUnwrap(cas.interfaceID(of: member))
      )
    }
    let original = try store("struct S {\n  func f() -> Int { 1 }\n}\n")
    // Bodies, comments, and whitespace aren't part of the interface.
    let body = try store("struct S {\n  func f() -> Int {\n    // Two.\n    2\n  }\n}\n")
    XCTAssertEqual(body.member, original.member)
    XCTAssertEqual(body.type, original.type)
    XCTAssertEqual(body.file, original.file)
    // Signatures are, and so is every container of a changed interface.
    let signature = try store("struct S {\n  func f() -> Int8 { 1 }\n}\n")
    XCTAssertNotEqual(signature.member, original.member)
    XCTAssertNotEqual(signature.type, original.type)

    // Computed properties: the getter is a body; an initializer isn't.
    XCTAssertEqual(
      try store("struct S {\n  var x: Int { 1 }\n}\n").member,
      try store("struct S {\n  var x: Int { 2 }\n}\n").member
    )
    XCTAssertNotEqual(
      try store("struct S {\n  var x = 1\n}\n").member,
      try store("struct S {\n  var x = 2\n}\n").member
    )

    // Another SyntaxCAS on the store finds the cached interface IDs.
    let source = "struct S {\n  func f() -> Int { 1 }\n}\n"
    let tree = Parser.parse(source: source)
    let other = SyntaxCAS(store: cas.store)
    try other.store(tree, source: source)
    let member = tree.statements.first!.item.cast(StructDeclSyntax.self).memberBlock.members.first!
    XCTAssertEqual(try other.interfaceID(of: member), original.member)
  }

  func testKindTables() throws {
    XCTAssertEqual(SyntaxCAS.kindTableProblems(), [])
    // Kinds are stored as stable numbers, so the schema doesn't list them,
    // and IDs don't change with versions of SwiftSyntax that add kinds.
    let store = CASStore.inMemory()
    let id = try SyntaxCAS(store: store).store(Parser.parse(source: "let x = 1\n"))
    let object = try XCTUnwrap(try store.load(XCTUnwrap(store.ref(for: id))))
    let schema = try XCTUnwrap(try store.load(object.ref(at: 0)))
    let text = String(decoding: schema.data, as: UTF8.self)
    XCTAssertTrue(text.hasPrefix("swiftsyntax.cas.v3\n"))
    XCTAssertFalse(text.contains("functionDecl"))
  }

  /// IDs are part of the format: this one must only change with a new format
  /// version (`swiftsyntax.cas.vN` in the schema), never by accident.
  func testGoldenID() throws {
    let id = try SyntaxCAS(store: .inMemory()).store(Parser.parse(source: "func f(x: Int) -> Int { x + 1 }\n"))
    XCTAssertEqual(id.description, Self.goldenID)
  }

  static let goldenID = "llvmcas://98f6b2e534cd69a2c08a03d775d948c0e00976f13170aa29dd29cb06b60a76f4"

  func testDeclarationsPolicy() throws {
    let store = CASStore.inMemory()
    let cas = SyntaxCAS(store: store, policy: .declarations)
    for file in try Self.swiftFiles(in: "SwiftParser").prefix(20) {
      let source = try String(contentsOf: file, encoding: .utf8)
      let id = try cas.store(Parser.parse(source: source), source: source)
      let loaded = try SyntaxCAS(store: store, policy: .declarations).load(id)
      XCTAssertEqual(loaded.description, source, file.lastPathComponent)
    }

    let source = "struct S {\n  func f() -> Int {\n    let x = 1\n    return x\n  }\n}\n"
    let tree = Parser.parse(source: source)
    try cas.store(tree, source: source)
    let member = tree.statements.first!.item.cast(StructDeclSyntax.self).memberBlock.members.first!
    let function = member.decl.cast(FunctionDeclSyntax.self)
    let body = try XCTUnwrap(function.body)
    // Members and bodies are objects; statements inside bodies aren't.
    XCTAssertNotNil(cas.id(of: member))
    XCTAssertNotNil(cas.id(of: body))
    XCTAssertNil(cas.id(of: body.statements.first!))

    // Editing a body stores a new body, member, type, and file, and keeps the
    // interface.
    let edited = source.replacingOccurrences(of: "let x = 1", with: "let x = 2")
    let editedTree = Parser.parse(source: edited)
    let before = cas.statistics.storedObjects
    try cas.store(editedTree, source: edited)
    XCTAssertLessThanOrEqual(cas.statistics.storedObjects - before, 4)
    let editedMember = editedTree.statements.first!.item.cast(StructDeclSyntax.self).memberBlock.members.first!
    XCTAssertNotEqual(cas.id(of: editedMember), cas.id(of: member))
    XCTAssertEqual(try cas.interfaceID(of: editedMember), try cas.interfaceID(of: member))
    XCTAssertEqual(
      try SyntaxCAS(store: store, policy: .declarations).load(XCTUnwrap(cas.id(of: editedTree))).description,
      edited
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

  func testPolicyFromSchema() throws {
    for policy in [SyntaxCASPolicy.default, .declarations, .ignoringTrivia] {
      XCTAssertEqual(SyntaxCASPolicy(schema: policy.schema), policy)
    }
    var schema = SyntaxCASPolicy.default.schema
    schema.append(UInt8(ascii: "\n"))
    XCTAssertNil(SyntaxCASPolicy(schema: schema))
    XCTAssertNil(SyntaxCASPolicy(schema: Array("swiftsyntax.cas.v2\n".utf8)))
  }

  /// Objects copied out of a CAS into a dictionary: the loader needs no
  /// CASKit store.
  struct DictionarySource: SyntaxObjectSource {
    final class Object: SyntaxObject {
      let unsafeData: UnsafeRawBufferPointer
      let refs: [CASID]
      init(data: [UInt8], refs: [CASID]) {
        let copy = UnsafeMutableRawBufferPointer.allocate(byteCount: data.count, alignment: 1)
        copy.copyMemory(from: UnsafeRawBufferPointer(start: data, count: data.count))
        self.unsafeData = UnsafeRawBufferPointer(copy)
        self.refs = refs
      }
      deinit { unsafeData.deallocate() }
      var refCount: Int { refs.count }
      func ref(at index: Int) -> CASID { refs[index] }
    }
    struct Failure: Error {
      let message: String
    }
    var objects: [CASID: Object] = [:]

    init(copying root: CASID, from store: CASStore) throws {
      var pending = [root]
      while let id = pending.popLast() {
        guard objects[id] == nil, let ref = store.ref(for: id), let object = try store.load(ref) else { continue }
        let refs = object.refs.map { store.id(of: $0) }
        objects[id] = Object(data: object.data, refs: refs)
        pending.append(contentsOf: refs)
      }
    }

    func object(_ ref: CASID) throws(Failure) -> Object {
      guard let object = objects[ref] else { throw Failure(message: "missing \(ref)") }
      return object
    }
    func malformed(_ reason: String, at ref: CASID) -> Failure { Failure(message: reason) }
    func schemaMismatch(at ref: CASID) -> Failure { Failure(message: "schema") }
  }

  func testLoaderReadsAnySource() throws {
    let source = try String(contentsOf: Self.swiftFiles(in: "SwiftParser")[0], encoding: .utf8)
    for policy in [SyntaxCASPolicy.default, .declarations] {
      let cas = SyntaxCAS(store: .inMemory(), policy: policy)
      let id = try cas.store(Parser.parse(source: source))
      let objects = try DictionarySource(copying: id, from: cas.store)
      // The policy is read from the root's schema.
      let loader = try SyntaxTreeLoader(source: objects, policyOf: id)
      XCTAssertEqual(loader.policy, policy)
      let tree = try loader.load(id)
      XCTAssertEqual(tree.description, source)
      XCTAssertEqual(loader.loadedObjects, try cas.objectIDs(of: id).count)
      // Equal trees: storing the loaded one gives the same ID.
      XCTAssertEqual(try SyntaxCAS(store: cas.store, policy: policy).store(tree), id)
      // Trusting the encoding gives the same tree.
      let trusted = try SyntaxTreeLoader(source: objects, policyOf: id, validates: false).load(id)
      XCTAssertEqual(try SyntaxCAS(store: cas.store, policy: policy).store(trusted), id)
    }
  }

  /// Stores objects in a CASKit store, as a ``SyntaxObjectSink``.
  struct StoreSink: SyntaxObjectSink {
    let store: CASStore
    func store(data: [UInt8], refs: [ObjectRef]) throws(CASError) -> ObjectRef {
      try store.store(data: data, refs: refs)
    }
  }

  func testStorerStoresAsSyntaxCASDoes() throws {
    for file in try Self.swiftFiles(in: "SwiftParser").prefix(8) {
      let source = try String(contentsOf: file, encoding: .utf8)
      let tree = Parser.parse(source: source)
      for policy in [SyntaxCASPolicy.default, .declarations, .ignoringTrivia] {
        let cas = SyntaxCAS(store: .inMemory(), policy: policy)
        let id = try cas.store(tree, source: source)
        let storer = SyntaxTreeStorer(sink: StoreSink(store: cas.store), policy: policy)
        // The same objects, so the same ID.
        XCTAssertEqual(cas.store.id(of: try storer.store(tree)), id, file.lastPathComponent)
      }
      // And it loads back.
      let storer = SyntaxTreeStorer(sink: StoreSink(store: .inMemory()))
      let ref = try storer.store(tree)
      let loaded = try SyntaxCAS(store: storer.sink.store).load(storer.sink.store.id(of: ref))
      XCTAssertEqual(loaded.description, source)
    }
  }

  func testTrustingLoadSkipsCanonicalChecks() throws {
    let cas = SyntaxCAS(store: .inMemory())
    let id = try cas.store(Parser.parse(source: "let x = 1\n"))
    var objects = try DictionarySource(copying: id, from: cas.store)
    // The root's encoding, with its first varint (the kind) not minimal:
    // the same tree, but not the canonical encoding of it.
    let root = objects.objects[id]!
    var data = Array(root.unsafeData)
    // After the tag byte: the kind's last byte gets a continuation, then a
    // zero group.
    var last = 1
    while data[last] & 0x80 != 0 { last += 1 }
    data[last] |= 0x80
    data.insert(0x00, at: last + 1)
    objects.objects[id] = DictionarySource.Object(data: data, refs: root.refs)
    XCTAssertThrowsError(try SyntaxTreeLoader(source: objects, policyOf: id).load(id))
    let tree = try SyntaxTreeLoader(source: objects, policyOf: id, validates: false).load(id)
    XCTAssertEqual(tree.description, "let x = 1\n")
  }
}
#endif
