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

  public init(objectKinds: Set<SyntaxKind>, ignoresTrivia: Bool = false) {
    self.objectKinds = objectKinds
    self.ignoresTrivia = ignoresTrivia
  }

  /// Source files, and each statement, declaration, or member at block level:
  /// the granularity at which code is usually cached and changed.
  public static let `default` = SyntaxCASPolicy(objectKinds: [.sourceFile, .codeBlockItem, .memberBlockItem])

  /// The default object kinds, ignoring trivia: IDs of syntactic structure.
  public static let ignoringTrivia = SyntaxCASPolicy(
    objectKinds: SyntaxCASPolicy.default.objectKinds,
    ignoresTrivia: true
  )
}

/// Stores syntax trees in a content-addressable store, and loads them back.
///
/// ```swift
/// let cas = SyntaxCAS(store: try .onDisk(path: path))
/// let id = try cas.store(Parser.parse(source: source))   // the tree's cache key
/// let tree = try cas.load(id, as: SourceFileSyntax.self)
/// ```
///
/// Green nodes (`RawSyntax`) are stored, not red ones: positions and parents
/// aren't part of the encoding, so equal subtrees anywhere get the same ID.
/// Storing remembers the object of every node it stores, and loading the node
/// of every object it loads, so storing an edited tree only encodes the nodes
/// the edit created, and loading shares the nodes of equal subtrees.
///
/// A `SyntaxCAS` isn't thread-safe; use one per thread, on a shared store.
public final class SyntaxCAS {
  /// The store trees are kept in.
  public let store: CASStore
  /// Which nodes are objects of their own.
  public let policy: SyntaxCASPolicy

  /// What storing and loading did, for measuring.
  public struct Statistics: Sendable {
    /// Objects encoded and stored (an object already in the store counts too).
    public var storedObjects = 0
    /// Bytes of data of the objects stored.
    public var storedBytes = 0
    /// Objects decoded.
    public var loadedObjects = 0
  }

  public private(set) var statistics = Statistics()

  /// The object of each node stored, by node identity. Valid while the nodes'
  /// arenas are alive, which `storedArenas` ensures.
  private var objects: [RawSyntax.ID: ObjectRef] = [:]
  private var storedArenas: [RetainedRawSyntaxArena] = []
  /// The node of each object loaded, and the arenas they live in.
  private var nodes: [ObjectRef: RawSyntax] = [:]
  private var loadedArenas: [RawSyntaxArena] = []

  /// `policy.objectKinds`, by kind index.
  fileprivate let isObjectKind: [Bool]

  private var schemaRef: ObjectRef?
  private var verifiedSchemas: Set<ObjectRef> = []
  private let schemaBytes: [UInt8]

  public init(store: CASStore = .current, policy: SyntaxCASPolicy = .default) {
    self.store = store
    self.policy = policy
    self.schemaBytes = Self.schemaBytes(policy)
    self.isObjectKind = allSyntaxKinds.map { policy.objectKinds.contains($0) }
  }

  // MARK: Storing

  /// Stores `node` and everything in it, and returns the ID of its object.
  ///
  /// The root is stored as an object whatever its kind.
  @discardableResult
  public func store(_ node: some SyntaxProtocol) throws(CASKitError) -> CASID {
    storedArenas.append(node.raw.arena)
    var encoder = Encoder(cas: self, checkOverflow: node.hasMaximumNestingLevelOverflow)
    return store.id(of: try encoder.object(node.raw))
  }

  private struct Encoder {
    let cas: SyntaxCAS
    /// Whether any node may have overflowed the parser's nesting limit, so
    /// the flag must be looked up per node. Normally false.
    let checkOverflow: Bool

    mutating func object(_ raw: RawSyntax) throws(CASKitError) -> ObjectRef {
      if let ref = cas.objects[raw.id] {
        return ref
      }
      var data: [UInt8] = []
      var refs = [try cas.schema()]
      try node(raw, &data, &refs, isRoot: true)
      let ref: ObjectRef
      do {
        ref = try cas.store.store(data: data, refs: refs)
      } catch {
        throw .cas(error)
      }
      cas.objects[raw.id] = ref
      cas.statistics.storedObjects += 1
      cas.statistics.storedBytes += data.count
      return ref
    }

    mutating func node(
      _ raw: RawSyntax,
      _ data: inout [UInt8],
      _ refs: inout [ObjectRef],
      isRoot: Bool
    ) throws(CASKitError) {
      if !isRoot, cas.isObjectKind[SyntaxCAS.index(of: raw.kind)] {
        data.append(Tag.ref)
        refs.append(try object(raw))
        return
      }
      if let token = raw.tokenView {
        let kind = token.rawKind
        let text = token.rawText
        let leading = cas.policy.ignoresTrivia ? [] : token.leadingRawTriviaPieces
        let trailing = cas.policy.ignoresTrivia ? [] : token.trailingRawTriviaPieces
        let diagnostic = token.tokenDiagnostic
        let isDefaultText = kind.defaultText.map { $0 == text } ?? false
        var tag = Tag.token
        if token.presence == .missing { tag |= Tag.missing }
        if diagnostic != nil { tag |= Tag.hasDiagnostic }
        if isDefaultText { tag |= Tag.defaultText }
        if !leading.isEmpty { tag |= Tag.hasLeadingTrivia }
        if !trailing.isEmpty { tag |= Tag.hasTrailingTrivia }
        data.append(tag)
        data.append(kind.rawValue)
        if !isDefaultText { appendText(text, &data) }
        if !leading.isEmpty { appendTrivia(leading, &data) }
        if !trailing.isEmpty { appendTrivia(trailing, &data) }
        if let diagnostic {
          appendVarint(SyntaxCAS.diagnosticKindIndex[diagnostic.kind]!, &data)
          appendVarint(Int(diagnostic.byteOffset), &data)
        }
        return
      }
      let children = raw.layoutView!.children
      data.append(Tag.layout | (checkOverflow && ownsNestingOverflow(raw) ? Tag.overflow : 0))
      appendVarint(SyntaxCAS.index(of: raw.kind), &data)
      appendVarint(children.count, &data)
      // A bitmap of the slots that hold a child, then the children.
      let bitmap = data.count
      data.append(contentsOf: repeatElement(0, count: (children.count + 7) / 8))
      for (slot, child) in children.enumerated() where child != nil {
        data[bitmap + slot / 8] |= 1 << UInt8(slot % 8)
      }
      for child in children {
        if let child {
          try node(child, &data, &refs, isRoot: false)
        }
      }
    }

    /// Whether the parser gave up nesting at `raw` itself, rather than in one
    /// of its children: the flag `RawSyntax.makeLayout` takes.
    func ownsNestingOverflow(_ raw: RawSyntax) -> Bool {
      func overflows(_ raw: RawSyntax) -> Bool {
        Syntax(raw: raw, rawNodeArena: raw.arena).hasMaximumNestingLevelOverflow
      }
      guard overflows(raw) else { return false }
      return !raw.layoutView!.children.contains { $0.map(overflows) ?? false }
    }
  }

  /// The ID of the object `node` was stored as, by this `SyntaxCAS`: for a
  /// node the policy stores as an object (or the root), once a tree
  /// containing it was stored. `nil` otherwise.
  ///
  /// This is how to get the ID of a subtree, such as a function:
  ///
  /// ```swift
  /// try cas.store(file)
  /// let id = cas.id(of: memberBlockItem)
  /// ```
  public func id(of node: some SyntaxProtocol) -> CASID? {
    objects[node.raw.id].map { store.id(of: $0) }
  }

  // MARK: Loading

  /// Loads the tree stored with ID `id`.
  ///
  /// Every object is validated: its schema must be this policy's, and its
  /// encoding canonical, so that equal trees keep equal IDs.
  public func load(_ id: CASID) throws(CASKitError) -> Syntax {
    guard id.schema == store.hashSchema else {
      throw .hashSchemaMismatch(id: id, store: store.hashSchema)
    }
    guard let ref = store.ref(for: id) else {
      throw .objectNotFound(id)
    }
    let arena = RawSyntaxArena()
    loadedArenas.append(arena)
    let raw = try node(ofObject: ref, arena: arena)
    return Syntax(raw: raw, rawNodeArena: raw.arena)
  }

  /// Loads the tree stored with ID `id`, which must be a `Node`.
  public func load<Node: SyntaxProtocol>(_ id: CASID, as type: Node.Type) throws(CASKitError) -> Node {
    let syntax = try load(id)
    guard let node = syntax.as(Node.self) else {
      throw .typeMismatch(expected: "\(Node.self)", found: "\(syntax.kind)", path: "root")
    }
    return node
  }

  private func node(ofObject ref: ObjectRef, arena: RawSyntaxArena) throws(CASKitError) -> RawSyntax {
    if let raw = nodes[ref] {
      return raw
    }
    let object: CASObject?
    do {
      object = try store.load(ref)
    } catch {
      throw .cas(error)
    }
    guard let object else {
      throw .contentMissing(store.id(of: ref))
    }
    let path = "\(store.id(of: ref))"
    guard object.refCount >= 1 else {
      throw .malformed("object has no schema", path: path)
    }
    try checkSchema(object.ref(at: 0), path: path)
    var decoder = Decoder(cas: self, object: object, arena: arena, path: path)
    let raw = try decoder.node(isRoot: true)
    guard decoder.offset == object.dataCount, decoder.nextRef == object.refCount else {
      throw .malformed("trailing bytes or refs", path: path)
    }
    nodes[ref] = raw
    statistics.loadedObjects += 1
    return raw
  }

  private struct Decoder {
    let cas: SyntaxCAS
    let object: CASObject
    let arena: RawSyntaxArena
    let path: String
    var offset = 0
    var nextRef = 1
    /// The object's data, copied into the arena once: texts are slices of it.
    /// (Interning each text separately costs time proportional to the
    /// arena's size, per text.)
    let interned: UnsafePointer<UInt8>?

    init(cas: SyntaxCAS, object: CASObject, arena: RawSyntaxArena, path: String) {
      self.cas = cas
      self.object = object
      self.arena = arena
      self.path = path
      let data = object.unsafeData
      if data.isEmpty {
        interned = nil
      } else {
        let buffer = arena.allocateTextBuffer(count: data.count)
        _ = buffer.initialize(from: data)
        interned = UnsafePointer(buffer.baseAddress)
      }
    }

    func malformed(_ reason: String) -> CASKitError {
      .malformed(reason, path: path)
    }

    mutating func byte() throws(CASKitError) -> UInt8 {
      guard offset < object.dataCount else {
        throw malformed("unexpected end of data")
      }
      defer { offset += 1 }
      return object.unsafeData[offset]
    }

    mutating func varint() throws(CASKitError) -> Int {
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
          guard byte != 0 || shift == 0 else {
            throw malformed("varint is not minimal")
          }
          return value
        }
        shift += 7
      }
    }

    mutating func text() throws(CASKitError) -> SyntaxText {
      let count = try varint()
      guard count <= object.dataCount - offset else {
        throw malformed("text is out of bounds")
      }
      defer { offset += count }
      return count == 0 ? SyntaxText() : SyntaxText(baseAddress: interned! + offset, count: count)
    }

    mutating func trivia() throws(CASKitError) -> [RawTriviaPiece] {
      let count = try varint()
      guard count > 0, count <= object.dataCount - offset else {
        throw malformed("trivia count \(count) is empty or out of bounds")
      }
      var pieces: [RawTriviaPiece] = []
      pieces.reserveCapacity(count)
      for _ in 0..<count {
        pieces.append(try triviaPiece())
      }
      return pieces
    }

    mutating func triviaPiece() throws(CASKitError) -> RawTriviaPiece {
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

    mutating func node(isRoot: Bool) throws(CASKitError) -> RawSyntax {
      let tag = try byte()
      switch tag & Tag.kindMask {
      case Tag.ref where !isRoot && tag == Tag.ref:
        guard nextRef < object.refCount else {
          throw malformed("more ref slots than refs")
        }
        let raw = try cas.node(ofObject: object.ref(at: nextRef), arena: arena)
        nextRef += 1
        guard cas.isObjectKind[SyntaxCAS.index(of: raw.kind)] else {
          throw malformed("a \(raw.kind) is stored as an object, but the policy encodes it inline")
        }
        return raw

      case Tag.token where tag & ~Tag.tokenFlags == Tag.token:
        guard let kind = RawTokenKind(rawValue: try byte()) else {
          throw malformed("unknown token kind")
        }
        guard isRoot || !cas.isObjectKind[0] else {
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
          if kind.defaultText != nil, !text.isEmpty {
            throw malformed("text of a \(kind) token isn't its default text, or isn't omitted")
          }
        }
        if cas.policy.ignoresTrivia, tag & (Tag.hasLeadingTrivia | Tag.hasTrailingTrivia) != 0 {
          throw malformed("a token has trivia, but the policy ignores trivia")
        }
        let leading = tag & Tag.hasLeadingTrivia != 0 ? try trivia() : []
        let trailing = tag & Tag.hasTrailingTrivia != 0 ? try trivia() : []
        var diagnostic: TokenDiagnostic?
        if tag & Tag.hasDiagnostic != 0 {
          let kindIndex = try varint()
          guard kindIndex < allTokenDiagnosticKinds.count else {
            throw malformed("unknown token diagnostic kind")
          }
          let byteOffset = try varint()
          guard byteOffset <= Int(UInt16.max) else {
            throw malformed("token diagnostic offset is out of range")
          }
          diagnostic = TokenDiagnostic(allTokenDiagnosticKinds[kindIndex], byteOffset: UInt16(byteOffset))
        }
        return RawSyntax.makeMaterializedToken(
          kind: kind,
          text: text,
          leadingTriviaPieceCount: leading.count,
          trailingTriviaPieceCount: trailing.count,
          presence: tag & Tag.missing != 0 ? .missing : .present,
          tokenDiagnostic: diagnostic,
          arena: arena,
          initializingLeadingTriviaWith: { _ = $0.initialize(from: leading) },
          initializingTrailingTriviaWith: { _ = $0.initialize(from: trailing) }
        )

      case Tag.layout where tag & ~Tag.overflow == Tag.layout:
        let kindIndex = try varint()
        guard kindIndex > 0, kindIndex < allSyntaxKinds.count else {
          throw malformed("unknown syntax kind")
        }
        let kind = allSyntaxKinds[kindIndex]
        guard isRoot || !cas.isObjectKind[kindIndex] else {
          throw malformed("a \(kind) is encoded inline, but the policy stores it as an object")
        }
        let count = try varint()
        let bitmapSize = (count + 7) / 8
        guard bitmapSize <= object.dataCount - offset else {
          throw malformed("layout child count is out of bounds")
        }
        let bitmap = offset
        offset += bitmapSize
        if count % 8 != 0, object.unsafeData[bitmap + bitmapSize - 1] >> UInt8(count % 8) != 0 {
          throw malformed("layout bitmap has bits past its slots")
        }
        var children: [RawSyntax?] = []
        children.reserveCapacity(count)
        for slot in 0..<count {
          if object.unsafeData[bitmap + slot / 8] & (1 << UInt8(slot % 8)) != 0 {
            children.append(try node(isRoot: false))
          } else {
            children.append(nil)
          }
        }
        return RawSyntax.makeLayout(
          kind: kind,
          uninitializedCount: count,
          isMaximumNestingLevelOverflow: tag & Tag.overflow != 0,
          arena: arena,
          initializingWith: { _ = $0.initialize(from: children) }
        )

      default:
        throw malformed("unexpected tag \(tag)")
      }
    }
  }

  // MARK: Comparing

  /// The IDs of the objects of the tree with ID `id`: the root, and the
  /// objects it references, transitively.
  ///
  /// Two trees share exactly the subtrees whose objects they have in common.
  public func objectIDs(of id: CASID) throws(CASKitError) -> Set<CASID> {
    guard let root = store.ref(for: id) else {
      throw .objectNotFound(id)
    }
    var seen: Set<ObjectRef> = [root]
    var pending = [root]
    var ids: Set<CASID> = []
    while let ref = pending.popLast() {
      ids.insert(store.id(of: ref))
      let object: CASObject?
      do {
        object = try store.load(ref)
      } catch {
        throw .cas(error)
      }
      guard let object else {
        throw .contentMissing(store.id(of: ref))
      }
      for index in 1..<max(object.refCount, 1) where seen.insert(object.ref(at: index)).inserted {
        pending.append(object.ref(at: index))
      }
    }
    return ids
  }

  // MARK: Schema

  /// The schema object: what the encoding's numbers mean in this version of
  /// SwiftSyntax, and which kinds the policy stores as objects.
  private static func schemaBytes(_ policy: SyntaxCASPolicy) -> [UInt8] {
    let tokenKinds = (0...UInt8.max).compactMap { RawTokenKind(rawValue: $0) }.map { "\($0)" }
    let text = """
      swiftsyntax.cas.v2
      syntax-kinds \(allSyntaxKinds.map { "\($0)" }.joined(separator: ","))
      token-kinds \(tokenKinds.joined(separator: ","))
      token-diagnostic-kinds \(allTokenDiagnosticKinds.map { "\($0)" }.joined(separator: ","))
      object-kinds \(policy.objectKinds.map { "\($0)" }.sorted().joined(separator: ","))
      trivia \(policy.ignoresTrivia ? "ignored" : "included")

      """
    return Array(text.utf8)
  }

  private func schema() throws(CASKitError) -> ObjectRef {
    if let schemaRef {
      return schemaRef
    }
    do {
      let ref = try store.store(data: schemaBytes)
      schemaRef = ref
      verifiedSchemas.insert(ref)
      return ref
    } catch {
      throw .cas(error)
    }
  }

  private func checkSchema(_ ref: ObjectRef, path: String) throws(CASKitError) {
    if verifiedSchemas.contains(ref) {
      return
    }
    let object: CASObject?
    do {
      object = try store.load(ref)
    } catch {
      throw .cas(error)
    }
    guard let object, object.unsafeData.elementsEqual(schemaBytes) else {
      throw .typeMismatch(
        expected: "a syntax tree stored by this version of SwiftSyntaxCAS, with this policy",
        found: "an object with another schema",
        path: path
      )
    }
    verifiedSchemas.insert(ref)
  }

  // MARK: Encoding helpers

  /// The first byte of an encoded node: its kind in the low 2 bits, flags in
  /// the others.
  fileprivate enum Tag {
    static let kindMask: UInt8 = 0b11
    static let layout: UInt8 = 1
    static let token: UInt8 = 2
    static let ref: UInt8 = 3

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

  /// The index of `kind` in `allSyntaxKinds`. An enum's tag is its case's
  /// index in declaration order, which is the table's order; that is checked
  /// once, and a dictionary is used if it ever doesn't hold.
  fileprivate static func index(of kind: SyntaxKind) -> Int {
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

  fileprivate static let diagnosticKindIndex: [TokenDiagnostic.Kind: Int] = Dictionary(
    uniqueKeysWithValues: allTokenDiagnosticKinds.enumerated().map { ($1, $0) }
  )
}

private func appendVarint(_ value: Int, _ data: inout [UInt8]) {
  var value = UInt(value)
  while value >= 0x80 {
    data.append(UInt8(value & 0x7F) | 0x80)
    value >>= 7
  }
  data.append(UInt8(value))
}

private func appendText(_ text: SyntaxText, _ data: inout [UInt8]) {
  appendVarint(text.count, &data)
  if let base = text.baseAddress {
    data.append(contentsOf: UnsafeBufferPointer(start: base, count: text.count))
  }
}

private func appendTrivia(_ pieces: [RawTriviaPiece], _ data: inout [UInt8]) {
  appendVarint(pieces.count, &data)
  for piece in pieces {
    switch piece {
    case .backslashes(let count): data.append(0); appendVarint(count, &data)
    case .blockComment(let text): data.append(1); appendText(text, &data)
    case .carriageReturns(let count): data.append(2); appendVarint(count, &data)
    case .carriageReturnLineFeeds(let count): data.append(3); appendVarint(count, &data)
    case .docBlockComment(let text): data.append(4); appendText(text, &data)
    case .docLineComment(let text): data.append(5); appendText(text, &data)
    case .formfeeds(let count): data.append(6); appendVarint(count, &data)
    case .lineComment(let text): data.append(7); appendText(text, &data)
    case .newlines(let count): data.append(8); appendVarint(count, &data)
    case .pounds(let count): data.append(9); appendVarint(count, &data)
    case .spaces(let count): data.append(10); appendVarint(count, &data)
    case .tabs(let count): data.append(11); appendVarint(count, &data)
    case .unexpectedText(let text): data.append(12); appendText(text, &data)
    case .verticalTabs(let count): data.append(13); appendVarint(count, &data)
    }
  }
}
#endif
