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

@_spi(Compiler) @_spi(ExperimentalLanguageFeatures) @_spi(RawSyntax) import SwiftSyntax

/// Which syntax nodes are stored as CAS objects of their own.
///
/// Every other node is encoded inline in the object of its closest ancestor
/// that is one. Objects are the units of sharing and change: two equal
/// subtrees that are objects are stored once, have the same ID, and an edit
/// rewrites only the objects on the path to it.
///
/// The policy is part of the encoding, so it is recorded in the schema
/// object: trees stored with different policies have different IDs.
public struct SyntaxCASPolicy: Sendable, Hashable {
  /// The kinds of the nodes stored as objects.
  public var objectKinds: Set<SyntaxKind>

  /// Whether to leave trivia (whitespace and comments) out of the encoding.
  ///
  /// IDs then change only when tokens do: reformatting or editing comments
  /// keeps every ID. Trees load without trivia, so they don't round-trip.
  public var ignoresTrivia: Bool

  /// Whether each body (of a function, initializer, deinitializer, or
  /// accessor, or a computed property's getter) is an object of its own,
  /// so that it has an ID, and changing it rewrites only it.
  public var bodiesAreObjects: Bool

  /// Whether nodes inside bodies can be objects. If not, a body is encoded
  /// whole, in its own object or its declaration's: cheaper to store, but
  /// equal statements in different bodies aren't shared.
  public var objectsInBodies: Bool

  public init(
    objectKinds: Set<SyntaxKind>,
    ignoresTrivia: Bool = false,
    bodiesAreObjects: Bool = false,
    objectsInBodies: Bool = true
  ) {
    self.objectKinds = objectKinds
    self.ignoresTrivia = ignoresTrivia
    self.bodiesAreObjects = bodiesAreObjects
    self.objectsInBodies = objectsInBodies
  }

  /// Source files, and each statement, declaration, or member at block level:
  /// the granularity at which code is usually cached and changed.
  public static let `default` = SyntaxCASPolicy(objectKinds: [.sourceFile, .codeBlockItem, .memberBlockItem])

  /// Objects at the granularity of declarations: files, their top-level
  /// items, members, and each body as a whole. Cheaper than the default for
  /// a cache of declarations, which doesn't use objects inside bodies.
  public static let declarations = SyntaxCASPolicy(
    objectKinds: SyntaxCASPolicy.default.objectKinds,
    bodiesAreObjects: true,
    objectsInBodies: false
  )

  /// The default object kinds, ignoring trivia: IDs of syntactic structure.
  public static let ignoringTrivia = SyntaxCASPolicy(
    objectKinds: SyntaxCASPolicy.default.objectKinds,
    ignoresTrivia: true
  )

  /// The data of the schema object, every object's first reference: the
  /// format, and the policy. Kinds are stored as stable numbers
  /// (KindNumbers.txt), so the schema doesn't depend on the version of
  /// SwiftSyntax, and neither do the IDs of trees whose kinds it didn't
  /// change.
  public var schema: [UInt8] {
    let text = """
      swiftsyntax.cas.v3
      object-kinds \(objectKinds.map { syntaxKindNames[SyntaxEncoding.index(of: $0)] }.sorted().joined(separator: ","))
      trivia \(ignoresTrivia ? "ignored" : "included")
      bodies \(bodiesAreObjects ? "objects" : "inline")
      objects-in-bodies \(objectsInBodies ? "yes" : "no")

      """
    return Array(text.utf8)
  }

  /// The policy whose schema object's data is `schema`, or `nil` if it isn't
  /// the schema of a policy this version of SwiftSyntaxCAS reads.
  public init?(schema: some Collection<UInt8>) {
    let lines = String(decoding: schema, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
    guard lines.count == 6, lines[0] == "swiftsyntax.cas.v3", lines[5].isEmpty,
      let kinds = lines[1].stripping(prefix: "object-kinds "),
      let trivia = lines[2].stripping(prefix: "trivia "), trivia == "ignored" || trivia == "included",
      let bodies = lines[3].stripping(prefix: "bodies "), bodies == "objects" || bodies == "inline",
      let inBodies = lines[4].stripping(prefix: "objects-in-bodies "), inBodies == "yes" || inBodies == "no"
    else {
      return nil
    }
    var objectKinds: Set<SyntaxKind> = []
    for name in kinds.split(separator: ",") {
      guard let kind = SyntaxEncoding.syntaxKindsByName[String(name)] else { return nil }
      objectKinds.insert(kind)
    }
    self.init(
      objectKinds: objectKinds,
      ignoresTrivia: trivia == "ignored",
      bodiesAreObjects: bodies == "objects",
      objectsInBodies: inBodies == "yes"
    )
    // Canonical: the schema this policy writes, byte for byte.
    guard self.schema.elementsEqual(schema) else { return nil }
  }
}

private extension Substring {
  func stripping(prefix: String) -> Substring? {
    hasPrefix(prefix) ? dropFirst(prefix.count) : nil
  }
}

// MARK: Reading trees from any store

/// A stored object of a syntax tree: its data, and the objects it refers to.
/// The first reference is always the schema object.
public protocol SyntaxObject {
  associatedtype Ref: Hashable
  /// The object's data, valid while the loader decodes it.
  var unsafeData: UnsafeRawBufferPointer { get }
  /// The number of objects the object refers to.
  var refCount: Int { get }
  /// The reference at `index`.
  func ref(at index: Int) -> Ref
}

/// Where a ``SyntaxTreeLoader`` reads objects from: a CAS, or anything that
/// stores objects (data and references) under a reference.
public protocol SyntaxObjectSource {
  associatedtype Object: SyntaxObject
  associatedtype Failure: Error

  /// The object `ref`.
  func object(_ ref: Object.Ref) throws(Failure) -> Object

  /// The error for the object `ref`, which isn't a valid encoding of a tree.
  func malformed(_ reason: String, at ref: Object.Ref) -> Failure

  /// The error for the object `ref`, whose schema isn't the loader's.
  func schemaMismatch(at ref: Object.Ref) -> Failure
}

/// Loads syntax trees, stored as `SyntaxCAS` stores them, from any
/// ``SyntaxObjectSource``.
///
/// Every object is checked to be safe to decode: its data in bounds, its
/// kinds known, its schema this policy's. Validating loads (the default)
/// also check that the encoding is canonical and follows the policy, so
/// that equal trees keep equal IDs, which a store needs; a client that
/// trusts its objects to be what SwiftSyntaxCAS stored, and only reads
/// them, can skip that. The node of every object loaded is kept, so loading
/// another tree shares the nodes of the objects the trees have in common.
///
/// A `SyntaxTreeLoader` isn't thread-safe.
public final class SyntaxTreeLoader<Source: SyntaxObjectSource> {
  public typealias Ref = Source.Object.Ref

  /// Where objects are read from.
  public let source: Source
  /// The policy the trees were stored with.
  public let policy: SyntaxCASPolicy
  /// Whether encodings are checked to be canonical, and to follow the policy.
  public let validates: Bool
  /// The number of objects decoded.
  public private(set) var loadedObjects = 0

  /// `policy.objectKinds`, by kind index.
  private let isObjectKind: [Bool]
  private let schema: [UInt8]
  private var verifiedSchemas: Set<Ref> = []
  /// The node of each object loaded, and the arenas they live in.
  private var nodes: [Ref: RawSyntax] = [:]
  private var arenas: [RawSyntaxArena] = []

  /// A loader of the trees stored with `policy`.
  public init(source: Source, policy: SyntaxCASPolicy, validates: Bool = true) {
    self.source = source
    self.policy = policy
    self.validates = validates
    self.isObjectKind = allSyntaxKinds.map { policy.objectKinds.contains($0) }
    self.schema = policy.schema
  }

  /// A loader of the trees stored with the policy of the object `ref`, which
  /// its schema object records.
  public convenience init(source: Source, policyOf ref: Ref, validates: Bool = true) throws(Source.Failure) {
    let object = try source.object(ref)
    guard object.refCount >= 1 else {
      throw source.malformed("object has no schema", at: ref)
    }
    let schemaRef = object.ref(at: 0)
    guard let policy = SyntaxCASPolicy(schema: try source.object(schemaRef).unsafeData) else {
      throw source.schemaMismatch(at: ref)
    }
    self.init(source: source, policy: policy, validates: validates)
    verifiedSchemas.insert(schemaRef)
  }

  /// Loads the tree whose root is the object `ref`.
  public func load(_ ref: Ref) throws(Source.Failure) -> Syntax {
    let arena = RawSyntaxArena()
    arenas.append(arena)
    let raw = try node(ofObject: ref, arena: arena)
    return Syntax(raw: raw, rawNodeArena: raw.arena)
  }

  /// Records that `ref` is this policy's schema object, as `SyntaxCAS` does
  /// for the schema it stores.
  func schemaIsVerified(_ ref: Ref) {
    verifiedSchemas.insert(ref)
  }

  fileprivate func node(
    ofObject ref: Ref,
    arena: RawSyntaxArena,
    parent: SyntaxKind? = nil,
    insideBody: Bool = false
  ) throws(Source.Failure) -> RawSyntax {
    if let raw = nodes[ref] {
      return raw
    }
    let object = try source.object(ref)
    guard object.refCount >= 1 else {
      throw source.malformed("object has no schema", at: ref)
    }
    try checkSchema(object.ref(at: 0), of: ref)
    // The decoder isn't generic, so that it runs specialized in any client:
    // it gets the nodes of the object's references from here, by index.
    var childFailure: Source.Failure?
    var decoder = ObjectDecoder(
      data: object.unsafeData,
      refCount: object.refCount,
      arena: arena,
      policy: policy,
      isObjectKind: isObjectKind,
      validates: validates
    ) { index, parent, insideBody in
      do throws(Source.Failure) {
        return try self.node(ofObject: object.ref(at: index), arena: arena, parent: parent, insideBody: insideBody)
      } catch {
        childFailure = error
        return nil
      }
    }
    let raw: RawSyntax
    do throws(ObjectDecoder.Failure) {
      raw = try decoder.node(isRoot: true, parent: parent, insideBody: insideBody)
      guard !validates || (decoder.offset == object.unsafeData.count && decoder.nextRef == object.refCount) else {
        throw .malformed("trailing bytes or refs")
      }
    } catch {
      switch error {
      case .malformed(let reason): throw source.malformed(reason, at: ref)
      case .reference: throw childFailure!
      }
    }
    nodes[ref] = raw
    loadedObjects += 1
    return raw
  }

  private func checkSchema(_ schemaRef: Ref, of ref: Ref) throws(Source.Failure) {
    if verifiedSchemas.contains(schemaRef) {
      return
    }
    guard try source.object(schemaRef).unsafeData.elementsEqual(schema) else {
      throw source.schemaMismatch(at: ref)
    }
    verifiedSchemas.insert(schemaRef)
  }
}

/// Decodes one object's data into nodes. The nodes of the objects it refers
/// to come from `resolve`, by the reference's index.
private struct ObjectDecoder {
  typealias Tag = SyntaxEncoding.Tag

  enum Failure: Error {
    /// The object isn't a valid encoding.
    case malformed(String)
    /// Loading a referenced object failed; `resolve` recorded why.
    case reference
  }

  let data: UnsafeRawBufferPointer
  let refCount: Int
  let arena: RawSyntaxArena
  let policy: SyntaxCASPolicy
  let isObjectKind: [Bool]
  /// Whether to check that the encoding is canonical and follows the policy.
  let validates: Bool
  /// The node of the reference at an index, as a child of a parent kind,
  /// inside a body or not; `nil` if it can't be loaded.
  let resolve: (Int, SyntaxKind?, Bool) -> RawSyntax?
  var offset = 0
  var nextRef = 1
  /// The trivia of the token being decoded, and the children of the layouts
  /// being decoded (each layout's above its parent's), reused to avoid
  /// allocating arrays for every node.
  var triviaScratch: [RawTriviaPiece] = []
  var childStack: [RawSyntax?] = []
  /// The object's data, copied into the arena once: texts are slices of it.
  /// (Interning each text separately costs time proportional to the
  /// arena's size, per text.)
  let interned: UnsafePointer<UInt8>?

  init(
    data: UnsafeRawBufferPointer,
    refCount: Int,
    arena: RawSyntaxArena,
    policy: SyntaxCASPolicy,
    isObjectKind: [Bool],
    validates: Bool,
    resolve: @escaping (Int, SyntaxKind?, Bool) -> RawSyntax?
  ) {
    self.data = data
    self.refCount = refCount
    self.arena = arena
    self.policy = policy
    self.isObjectKind = isObjectKind
    self.validates = validates
    self.resolve = resolve
    if data.isEmpty {
      interned = nil
    } else {
      let buffer = arena.allocateTextBuffer(count: data.count)
      _ = buffer.initialize(from: data)
      interned = UnsafePointer(buffer.baseAddress)
    }
  }

  func malformed(_ reason: String) -> Failure {
    .malformed(reason)
  }

  func isObject(_ kind: SyntaxKind, parent: SyntaxKind?, insideBody: Bool) -> Bool {
    SyntaxEncoding.isObject(kind, parent: parent, insideBody: insideBody, policy: policy, isObjectKind: isObjectKind)
  }

  mutating func byte() throws(Failure) -> UInt8 {
    guard offset < data.count else {
      throw malformed("unexpected end of data")
    }
    defer { offset += 1 }
    return data[offset]
  }

  mutating func varint() throws(Failure) -> Int {
    var value = 0
    var shift = 0
    while true {
      let byte = try byte()
      guard shift < 63 else {
        throw malformed("varint is too long")
      }
      value |= Int(byte & 0x7F) << shift
      if byte & 0x80 == 0 {
        // Canonical: no trailing zero groups.
        guard byte != 0 || shift == 0 || !validates else {
          throw malformed("varint is not minimal")
        }
        return value
      }
      shift += 7
    }
  }

  mutating func text() throws(Failure) -> SyntaxText {
    let count = try varint()
    guard count <= data.count - offset else {
      throw malformed("text is out of bounds")
    }
    defer { offset += count }
    return count == 0 ? SyntaxText() : SyntaxText(baseAddress: interned! + offset, count: count)
  }

  /// Decodes trivia onto `triviaScratch`; returns the number of pieces.
  mutating func trivia() throws(Failure) -> Int {
    let count = try varint()
    guard count > 0, count <= data.count - offset else {
      throw malformed("trivia count \(count) is empty or out of bounds")
    }
    for _ in 0..<count {
      triviaScratch.append(try triviaPiece())
    }
    return count
  }

  mutating func triviaPiece() throws(Failure) -> RawTriviaPiece {
    switch try byte() {
    case 0: return .backslashes(try varint())
    case 1: return .blockComment(try text())
    case 2: return .carriageReturns(try varint())
    case 3: return .carriageReturnLineFeeds(try varint())
    case 4: return .docBlockComment(try text())
    case 5: return .docLineComment(try text())
    case 6: return .formfeeds(try varint())
    case 7: return .lineComment(try text())
    case 8: return .newlines(try varint())
    case 9: return .pounds(try varint())
    case 10: return .spaces(try varint())
    case 11: return .tabs(try varint())
    case 12: return .unexpectedText(try text())
    case 13: return .verticalTabs(try varint())
    case let kind: throw malformed("unknown trivia kind \(kind)")
    }
  }

  mutating func node(isRoot: Bool, parent: SyntaxKind?, insideBody: Bool) throws(Failure) -> RawSyntax {
    let tag = try byte()
    switch tag & Tag.kindMask {
    case Tag.ref where !isRoot && tag == Tag.ref:
      guard nextRef < refCount else {
        throw malformed("more ref slots than refs")
      }
      guard let raw = resolve(nextRef, parent, insideBody) else {
        throw .reference
      }
      nextRef += 1
      guard !validates || isObject(raw.kind, parent: parent, insideBody: insideBody) else {
        throw malformed("a \(raw.kind) is stored as an object, but the policy encodes it inline")
      }
      return raw

    case Tag.token where tag & ~Tag.tokenFlags == Tag.token:
      let tokenNumber = try varint()
      guard tokenNumber < tokenKindsByNumber.count, let kind = tokenKindsByNumber[tokenNumber] else {
        throw malformed("token kind \(tokenNumber) isn't known to this version of SwiftSyntax")
      }
      guard isRoot || !validates || !isObject(.token, parent: parent, insideBody: insideBody) else {
        throw malformed("a token is encoded inline, but the policy stores it as an object")
      }
      let text: SyntaxText
      if tag & Tag.defaultText != 0 {
        guard let defaultText = kind.defaultText else {
          throw malformed("a \(kind) token has no default text")
        }
        text = defaultText
      } else {
        text = try self.text()
        // Canonical: default text is always omitted, and other text is only
        // allowed for kinds without one (or empty, for missing tokens).
        if validates, kind.defaultText != nil, !text.isEmpty {
          throw malformed("text of a \(kind) token isn't its default text, or isn't omitted")
        }
      }
      if validates, policy.ignoresTrivia, tag & (Tag.hasLeadingTrivia | Tag.hasTrailingTrivia) != 0 {
        throw malformed("a token has trivia, but the policy ignores trivia")
      }
      triviaScratch.removeAll(keepingCapacity: true)
      let leadingCount = tag & Tag.hasLeadingTrivia != 0 ? try trivia() : 0
      let trailingCount = tag & Tag.hasTrailingTrivia != 0 ? try trivia() : 0
      var diagnostic: TokenDiagnostic?
      if tag & Tag.hasDiagnostic != 0 {
        let diagnosticNumber = try varint()
        guard diagnosticNumber < tokenDiagnosticKindsByNumber.count,
          let diagnosticKind = tokenDiagnosticKindsByNumber[diagnosticNumber]
        else {
          throw malformed("token diagnostic kind \(diagnosticNumber) isn't known to this version of SwiftSyntax")
        }
        let byteOffset = try varint()
        guard byteOffset <= Int(UInt16.max) else {
          throw malformed("token diagnostic offset is out of range")
        }
        diagnostic = TokenDiagnostic(diagnosticKind, byteOffset: UInt16(byteOffset))
      }
      return RawSyntax.makeMaterializedToken(
        kind: kind,
        text: text,
        leadingTriviaPieceCount: leadingCount,
        trailingTriviaPieceCount: trailingCount,
        presence: tag & Tag.missing != 0 ? .missing : .present,
        tokenDiagnostic: diagnostic,
        arena: arena,
        initializingLeadingTriviaWith: { _ = $0.initialize(from: triviaScratch[..<leadingCount]) },
        initializingTrailingTriviaWith: { _ = $0.initialize(from: triviaScratch[leadingCount...]) }
      )

    case Tag.layout where tag & ~Tag.overflow == Tag.layout:
      let kindNumber = try varint()
      guard kindNumber < syntaxKindsByNumber.count, let kind = syntaxKindsByNumber[kindNumber], kind != .token else {
        throw malformed(
          "syntax kind \(kindNumber) isn't known to this version of SwiftSyntax, or has another layout in it"
        )
      }
      guard isRoot || !validates || !isObject(kind, parent: parent, insideBody: insideBody) else {
        throw malformed("a \(kind) is encoded inline, but the policy stores it as an object")
      }
      let count = try varint()
      let bitmapSize = (count + 7) / 8
      guard bitmapSize <= data.count - offset else {
        throw malformed("layout child count is out of bounds")
      }
      let bitmap = offset
      offset += bitmapSize
      if validates, count % 8 != 0, data[bitmap + bitmapSize - 1] >> UInt8(count % 8) != 0 {
        throw malformed("layout bitmap has bits past its slots")
      }
      // Only the policy checks need to know whether a node is in a body.
      let childrenInsideBody =
        validates && SyntaxEncoding.childrenInsideBody(kind, parent: parent, insideBody: insideBody)
      let base = childStack.count
      for slot in 0..<count {
        if data[bitmap + slot / 8] & (1 << UInt8(slot % 8)) != 0 {
          let child = try node(isRoot: false, parent: kind, insideBody: childrenInsideBody)
          childStack.append(child)
        } else {
          childStack.append(nil)
        }
      }
      defer { childStack.removeSubrange(base...) }
      return RawSyntax.makeLayout(
        kind: kind,
        uninitializedCount: count,
        isMaximumNestingLevelOverflow: tag & Tag.overflow != 0,
        arena: arena,
        initializingWith: { _ = $0.initialize(from: childStack[base...]) }
      )

    default:
      throw malformed("unexpected tag \(tag)")
    }
  }
}

// MARK: The encoding

/// What storing and loading share: the tag byte, and which nodes are
/// objects.
enum SyntaxEncoding {
  /// The first byte of an encoded node: its kind in the low 2 bits, flags in
  /// the others.
  enum Tag {
    static let kindMask: UInt8 = 0b11
    static let layout: UInt8 = 1
    static let token: UInt8 = 2
    static let ref: UInt8 = 3
    /// In interface encodings only: a body, left out.
    static let body: UInt8 = ref | (1 << 2)

    // Layout flags.
    static let overflow: UInt8 = 1 << 2

    // Token flags.
    static let missing: UInt8 = 1 << 2
    static let hasDiagnostic: UInt8 = 1 << 3
    static let defaultText: UInt8 = 1 << 4
    static let hasLeadingTrivia: UInt8 = 1 << 5
    static let hasTrailingTrivia: UInt8 = 1 << 6
    static let tokenFlags: UInt8 = missing | hasDiagnostic | defaultText | hasLeadingTrivia | hasTrailingTrivia
  }

  /// Whether a node of `kind`, child of a `parent`, inside a body or not, is
  /// stored as an object. Everything that walks objects decides with this.
  static func isObject(
    _ kind: SyntaxKind,
    parent: SyntaxKind?,
    insideBody: Bool,
    policy: SyntaxCASPolicy,
    isObjectKind: [Bool]
  ) -> Bool {
    if insideBody && !policy.objectsInBodies {
      return false
    }
    if isBody(kind, in: parent) {
      return policy.bodiesAreObjects
    }
    return isObjectKind[index(of: kind)]
  }

  /// Bodies: of functions, initializers, deinitializers, and accessors, and
  /// the implicit getter of a computed property or subscript.
  static func isBody(_ kind: SyntaxKind, in parent: SyntaxKind?) -> Bool {
    switch (kind, parent) {
    case (.codeBlock, .functionDecl), (.codeBlock, .initializerDecl), (.codeBlock, .deinitializerDecl),
      (.codeBlock, .accessorDecl), (.codeBlockItemList, .accessorBlock):
      return true
    default:
      return false
    }
  }

  /// Whether the children of a node of `kind`, child of `parent`, are inside
  /// a body.
  static func childrenInsideBody(_ kind: SyntaxKind, parent: SyntaxKind?, insideBody: Bool) -> Bool {
    insideBody || isBody(kind, in: parent)
  }

  /// The index of `kind` in `allSyntaxKinds`. An enum's tag is its case's
  /// index in declaration order, which is the table's order; that is checked
  /// once, and a dictionary is used if it ever doesn't hold.
  static func index(of kind: SyntaxKind) -> Int {
    if tagsAreIndices {
      return Int(unsafeBitCast(kind, to: UInt16.self))
    }
    return syntaxKindIndex[kind]!
  }

  private static let tagsAreIndices: Bool =
    MemoryLayout<SyntaxKind>.size == 2
    && allSyntaxKinds.enumerated().allSatisfy { Int(unsafeBitCast($1, to: UInt16.self)) == $0 }

  private static let syntaxKindIndex: [SyntaxKind: Int] = Dictionary(
    uniqueKeysWithValues: allSyntaxKinds.enumerated().map { ($1, $0) }
  )

  /// Each kind by its name in a schema.
  static let syntaxKindsByName: [String: SyntaxKind] = Dictionary(
    uniqueKeysWithValues: zip(syntaxKindNames, allSyntaxKinds).map { ($0, $1) }
  )

  static let diagnosticKindIndex: [TokenDiagnostic.Kind: Int] = Dictionary(
    uniqueKeysWithValues: allTokenDiagnosticKinds.enumerated().map { ($1, $0) }
  )
}
