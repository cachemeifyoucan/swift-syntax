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
import Synchronization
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
    /// Objects found by their source text, without encoding them.
    public var reusedObjects = 0
    /// Objects whose source text was already cached with a different object.
    /// Nonzero means the text didn't determine the tree; see `store`.
    public var textKeyConflicts = 0
  }

  public private(set) var statistics = Statistics()

  /// The object of each node stored, by node identity. Valid while the nodes'
  /// arenas are alive, which `storedArenas` ensures.
  private var objects: [RawSyntax.ID: ObjectRef] = [:]
  private var storedArenas: [RetainedRawSyntaxArena] = []
  private var sourceTexts: [SourceText] = []
  /// The interface ID of each object computed.
  private var interfaces: [ObjectRef: CASID] = [:]
  /// The node of each object loaded, and the arenas they live in.
  private var nodes: [ObjectRef: RawSyntax] = [:]
  private var loadedArenas: [RawSyntaxArena] = []

  /// `policy.objectKinds`, by kind index.
  fileprivate let isObjectKind: [Bool]

  private var schemaRef: ObjectRef?
  private var verifiedSchemas: Set<ObjectRef> = []
  private let schemaBytes: [UInt8]
  /// The start of every text key and interface key, and the first ref of
  /// every interface: they depend on the format and the policy.
  private let textKeyPrefix: [UInt8]
  private let textKeyMinimumLength: Int
  private let interfaceKeyPrefix: [UInt8]
  fileprivate let interfaceSchema: CASID

  /// Creates a `SyntaxCAS` on `store`.
  ///
  /// - Parameter parserContext: Identifies the parser configuration the trees
  ///   are parsed with, such as the Swift version and experimental features,
  ///   if it isn't the default: objects found by their source text (see
  ///   `store(_:source:)`) are only reused for the same context.
  ///   - textKeyMinimumLength: The size, in bytes of source, from which
  ///     objects are keyed by their text. Keying a small object costs about
  ///     what encoding it does, so only the root and larger objects are keyed.
  public init(
    store: CASStore = .current,
    policy: SyntaxCASPolicy = .default,
    parserContext: String = "",
    textKeyMinimumLength: Int = 512
  ) {
    self.store = store
    self.policy = policy
    self.textKeyMinimumLength = textKeyMinimumLength
    let configuration = Configuration.for(policy, parserContext: parserContext)
    self.schemaBytes = configuration.schemaBytes
    self.isObjectKind = configuration.isObjectKind
    self.textKeyPrefix = configuration.textKeyPrefix
    self.interfaceKeyPrefix = configuration.interfaceKeyPrefix
    self.interfaceSchema = configuration.interfaceSchema
  }

  /// What a policy and parser context imply for the encoding, computed once
  /// per process: a `SyntaxCAS` per file, or per thread, then costs nothing.
  private struct Configuration: Sendable {
    let schemaBytes: [UInt8]
    let isObjectKind: [Bool]
    let textKeyPrefix: [UInt8]
    let interfaceKeyPrefix: [UInt8]
    let interfaceSchema: CASID

    private struct Key: Hashable {
      let policy: SyntaxCASPolicy
      let parserContext: String
    }

    private static let cache = Mutex<[Key: Configuration]>([:])

    static func `for`(_ policy: SyntaxCASPolicy, parserContext: String) -> Configuration {
      let key = Key(policy: policy, parserContext: parserContext)
      if let configuration = cache.withLock({ $0[key] }) {
        return configuration
      }
      let schemaBytes = SyntaxCAS.schemaBytes(policy)
      let interfaceKeyPrefix = Array("swiftsyntax.cas.interface.v1\n".utf8) + BLAKE3.hash(schemaBytes)
      let configuration = Configuration(
        schemaBytes: schemaBytes,
        isObjectKind: allSyntaxKinds.map { policy.objectKinds.contains($0) },
        textKeyPrefix: Array("swiftsyntax.cas.text.v1\n\(parserContext)\n".utf8) + BLAKE3.hash(schemaBytes),
        interfaceKeyPrefix: interfaceKeyPrefix,
        interfaceSchema: CASID(schema: .builtin, bytes: BLAKE3.hash(interfaceKeyPrefix))
      )
      cache.withLock { $0[key] = configuration }
      return configuration
    }
  }

  // MARK: Storing

  /// Stores `node` and everything in it, and returns the ID of its object.
  ///
  /// The root is stored as an object whatever its kind.
  ///
  /// Pass the tree's `source` text to skip encoding what is already stored:
  /// each object's source text is hashed, and the action cache maps that to
  /// the object's ID, so a subtree whose text was stored before costs a hash
  /// and a lookup. This relies on a node's tree being determined by its kind,
  /// its source text, and the kind of the token before it, for the parser
  /// configuration `parserContext` names. It is only used with builtin stores.
  @discardableResult
  public func store(_ node: some SyntaxProtocol, source: String? = nil) throws(CASKitError) -> CASID {
    storedArenas.append(node.raw.arena)
    var sourceText: SourceText?
    if let source, store.hashSchema == .builtin {
      sourceText = SourceText(source)
      precondition(sourceText!.bytes.count == node.totalLength.utf8Length, "source isn't the tree's text")
      sourceTexts.append(sourceText!)
    }
    var encoder = Encoder(cas: self, checkOverflow: node.hasMaximumNestingLevelOverflow, source: sourceText)
    return store.id(of: try encoder.object(node.raw))
  }

  /// A copy of a source text, alive while nodes may refer to it.
  private final class SourceText {
    let bytes: UnsafeMutableRawBufferPointer

    init(_ string: String) {
      var string = string
      bytes = string.withUTF8 { utf8 in
        let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: utf8.count, alignment: 1)
        bytes.copyMemory(from: UnsafeRawBufferPointer(utf8))
        return bytes
      }
    }

    deinit {
      bytes.deallocate()
    }
  }

  private struct Encoder {
    let cas: SyntaxCAS
    /// Whether any node may have overflowed the parser's nesting limit, so
    /// the flag must be looked up per node. Normally false.
    let checkOverflow: Bool
    /// The tree's text, to key objects by their text.
    let source: SourceText?
    /// Where the next node starts in `source`, and the kind of the token
    /// before it.
    var offset = 0
    var previousTokenKind: UInt8 = 0xFF

    mutating func object(
      _ raw: RawSyntax,
      isRoot: Bool = true,
      parent: SyntaxKind? = nil,
      insideBody: Bool = false
    ) throws(CASKitError) -> ObjectRef {
      if let ref = cas.objects[raw.id] {
        skip(raw)
        return ref
      }
      let key = isRoot || raw.byteLength >= cas.textKeyMinimumLength ? textKey(raw) : nil
      if let key, let ref = try cas.cachedObject(forKey: key) {
        cas.objects[raw.id] = ref
        cas.statistics.reusedObjects += 1
        skip(raw)
        return ref
      }
      var data: [UInt8] = []
      var refs = [try cas.schema()]
      try node(raw, &data, &refs, isRoot: true, parent: parent, insideBody: insideBody)
      let ref: ObjectRef
      do {
        ref = try cas.store.store(data: data, refs: refs)
      } catch {
        throw .cas(error)
      }
      cas.objects[raw.id] = ref
      cas.statistics.storedObjects += 1
      cas.statistics.storedBytes += data.count
      if let key {
        try cas.cacheObject(ref, forKey: key)
      }
      return ref
    }

    /// Moves past `raw` without encoding it.
    mutating func skip(_ raw: RawSyntax) {
      offset += Int(raw.byteLength)
      if let kind = lastTokenKind(raw) {
        previousTokenKind = kind
      }
    }

    func lastTokenKind(_ raw: RawSyntax) -> UInt8? {
      if let token = raw.tokenView {
        return token.rawKind.rawValue
      }
      for child in raw.layoutView!.children.reversed() {
        if let child, let kind = lastTokenKind(child) {
          return kind
        }
      }
      return nil
    }

    /// The action cache key of `raw`'s object by its source text, or `nil`
    /// without a source.
    func textKey(_ raw: RawSyntax) -> CASID? {
      guard let source else { return nil }
      let text = UnsafeRawBufferPointer(rebasing: source.bytes[offset..<(offset + Int(raw.byteLength))])
      var key = cas.textKeyPrefix
      appendVarint(syntaxKindNumbers[SyntaxCAS.index(of: raw.kind)], &key)
      key.append(previousTokenKind)
      key += BLAKE3.hash(text)
      return CASID(schema: .builtin, bytes: BLAKE3.hash(key))
    }

    mutating func node(
      _ raw: RawSyntax,
      _ data: inout [UInt8],
      _ refs: inout [ObjectRef],
      isRoot: Bool,
      parent: SyntaxKind?,
      insideBody: Bool
    ) throws(CASKitError) {
      if !isRoot, cas.isObject(raw.kind, parent: parent, insideBody: insideBody) {
        data.append(Tag.ref)
        refs.append(try object(raw, isRoot: false, parent: parent, insideBody: insideBody))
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
        appendVarint(tokenKindNumbers[Int(kind.rawValue)], &data)
        if !isDefaultText { appendText(text, &data) }
        if !leading.isEmpty { appendTrivia(leading, &data) }
        if !trailing.isEmpty { appendTrivia(trailing, &data) }
        if let diagnostic {
          appendVarint(tokenDiagnosticKindNumbers[SyntaxCAS.diagnosticKindIndex[diagnostic.kind]!], &data)
          appendVarint(Int(diagnostic.byteOffset), &data)
        }
        offset += Int(raw.byteLength)
        previousTokenKind = kind.rawValue
        return
      }
      let children = raw.layoutView!.children
      data.append(Tag.layout | (checkOverflow && ownsNestingOverflow(raw) ? Tag.overflow : 0))
      appendVarint(syntaxKindNumbers[SyntaxCAS.index(of: raw.kind)], &data)
      appendVarint(children.count, &data)
      // A bitmap of the slots that hold a child, then the children.
      let bitmap = data.count
      data.append(contentsOf: repeatElement(0, count: (children.count + 7) / 8))
      for (slot, child) in children.enumerated() where child != nil {
        data[bitmap + slot / 8] |= 1 << UInt8(slot % 8)
      }
      let childrenInsideBody = SyntaxCAS.childrenInsideBody(raw.kind, parent: parent, insideBody: insideBody)
      for child in children {
        if let child {
          try node(child, &data, &refs, isRoot: false, parent: raw.kind, insideBody: childrenInsideBody)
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

  private func cachedObject(forKey key: CASID) throws(CASKitError) -> ObjectRef? {
    let id: CASID?
    do {
      id = try store.cachedValue(forKey: key)
    } catch {
      throw .cas(error)
    }
    return id.flatMap { store.ref(for: $0) }
  }

  private func cacheObject(_ ref: ObjectRef, forKey key: CASID) throws(CASKitError) {
    do {
      try store.cacheValue(store.id(of: ref), forKey: key)
    } catch {
      // A key maps to one value forever. Another value means the text didn't
      // determine the tree: count it, and keep the object just stored.
      statistics.textKeyConflicts += 1
    }
  }

  /// The ID of the object `node` was stored as: for a node the policy stores
  /// as an object (or the root), once a tree containing it was stored. `nil`
  /// otherwise.
  ///
  /// This is how to get the ID of a subtree, such as a function:
  ///
  /// ```swift
  /// try cas.store(file, source: source)
  /// let id = cas.id(of: memberBlockItem)
  /// ```
  public func id(of node: some SyntaxProtocol) -> CASID? {
    objectRef(of: Syntax(node)).map { store.id(of: $0) }
  }

  /// The object of `node`, resolving it through the objects of its
  /// ancestors if storing skipped it (because its ancestor was stored before).
  private func objectRef(of node: Syntax) -> ObjectRef? {
    if let ref = objects[node.raw.id] {
      return ref
    }
    let context = Self.context(of: node)
    guard isObject(node.raw.kind, parent: context.parent, insideBody: context.insideBody), let parent = node.parent
    else {
      return nil
    }
    // The closest ancestor that is an object holds the node's ref.
    var ancestor = parent
    while objects[ancestor.raw.id] == nil {
      guard let next = ancestor.parent else { return nil }
      let ancestorContext = Self.context(of: ancestor)
      if isObject(ancestor.raw.kind, parent: ancestorContext.parent, insideBody: ancestorContext.insideBody) {
        guard objectRef(of: ancestor) != nil else { return nil }
        break
      }
      ancestor = next
    }
    let ancestorContext = Self.context(of: ancestor)
    resolveChildObjects(
      of: ancestor.raw,
      objects[ancestor.raw.id]!,
      parent: ancestorContext.parent,
      insideBody: ancestorContext.insideBody
    )
    return objects[node.raw.id]
  }

  /// Records the objects of the object nodes directly inside `raw`, whose
  /// object is `ref`: its refs are their objects, in encoding order.
  private func resolveChildObjects(of raw: RawSyntax, _ ref: ObjectRef, parent: SyntaxKind?, insideBody: Bool) {
    guard let object = try? store.load(ref) else { return }
    var next = 1
    func visit(_ raw: RawSyntax, isRoot: Bool, parent: SyntaxKind?, insideBody: Bool) {
      if !isRoot, isObject(raw.kind, parent: parent, insideBody: insideBody) {
        if next < object.refCount, objects[raw.id] == nil {
          objects[raw.id] = object.ref(at: next)
        }
        next += 1
        return
      }
      guard let layout = raw.layoutView else { return }
      let childrenInsideBody = SyntaxCAS.childrenInsideBody(raw.kind, parent: parent, insideBody: insideBody)
      for child in layout.children {
        if let child {
          visit(child, isRoot: false, parent: raw.kind, insideBody: childrenInsideBody)
        }
      }
    }
    visit(raw, isRoot: true, parent: parent, insideBody: insideBody)
  }

  // MARK: Interfaces

  /// The ID of `node`'s interface: what other declarations see of it.
  ///
  /// The interface leaves out trivia, and the bodies of functions,
  /// initializers, deinitializers, and accessors, and uses the interface IDs
  /// of the objects in the node in place of their contents. So editing a body,
  /// a comment, or whitespace keeps it; changing a signature, a property's
  /// type or initializer, or a member's interface changes it.
  ///
  /// Available for the same nodes as ``id(of:)``. Interface IDs are cached in
  /// the action cache by object ID, so they're computed once per object.
  public func interfaceID(of node: some SyntaxProtocol) throws(CASKitError) -> CASID? {
    guard let ref = objectRef(of: Syntax(node)) else { return nil }
    let context = Self.context(of: Syntax(node))
    return try interfaceID(node.raw, ref, parent: context.parent, insideBody: context.insideBody)
  }

  private func interfaceID(
    _ raw: RawSyntax,
    _ ref: ObjectRef,
    parent: SyntaxKind?,
    insideBody: Bool
  ) throws(CASKitError) -> CASID {
    if let id = interfaces[ref] {
      return id
    }
    let builtin = store.hashSchema == .builtin
    let key = CASID(schema: .builtin, bytes: BLAKE3.hash(interfaceKeyPrefix + store.id(of: ref).bytes))
    if builtin, let cached = try cachedValue(forKey: key) {
      interfaces[ref] = cached
      return cached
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
    var writer = InterfaceWriter(cas: self, object: object)
    try writer.node(raw, isRoot: true, parent: parent, insideBody: insideBody)
    let id = CASID.hashBuiltinObject(data: writer.data, refs: writer.refs)
    interfaces[ref] = id
    if builtin {
      do {
        try store.cacheValue(id, forKey: key)
      } catch {
        throw .cas(error)
      }
    }
    return id
  }

  private func cachedValue(forKey key: CASID) throws(CASKitError) -> CASID? {
    do {
      return try store.cachedValue(forKey: key)
    } catch {
      throw .cas(error)
    }
  }

  /// Writes the interface encoding of a node: its encoding without trivia,
  /// with bodies replaced by a tag, and with the interface IDs of its objects.
  private struct InterfaceWriter {
    let cas: SyntaxCAS
    let object: CASObject
    var nextRef = 1
    var data: [UInt8] = []
    var refs: [CASID]

    init(cas: SyntaxCAS, object: CASObject) {
      self.cas = cas
      self.object = object
      self.refs = [cas.interfaceSchema]
    }

    mutating func node(_ raw: RawSyntax, isRoot: Bool, parent: SyntaxKind?, insideBody: Bool) throws(CASKitError) {
      if !isRoot, SyntaxCAS.isBody(raw.kind, in: parent) {
        data.append(Tag.body)
        nextRef += objectCount(raw, parent: parent, insideBody: insideBody)
        return
      }
      if !isRoot, cas.isObject(raw.kind, parent: parent, insideBody: insideBody) {
        guard nextRef < object.refCount else {
          throw .malformed("object has fewer refs than its tree", path: "\(object.id)")
        }
        data.append(Tag.ref)
        refs.append(try cas.interfaceID(raw, object.ref(at: nextRef), parent: parent, insideBody: insideBody))
        nextRef += 1
        return
      }
      if let token = raw.tokenView {
        let kind = token.rawKind
        let text = token.rawText
        let isDefaultText = kind.defaultText.map { $0 == text } ?? false
        data.append(Tag.token | (token.presence == .missing ? Tag.missing : 0) | (isDefaultText ? Tag.defaultText : 0))
        appendVarint(tokenKindNumbers[Int(kind.rawValue)], &data)
        if !isDefaultText { appendText(text, &data) }
        return
      }
      let children = raw.layoutView!.children
      data.append(Tag.layout)
      appendVarint(syntaxKindNumbers[SyntaxCAS.index(of: raw.kind)], &data)
      appendVarint(children.count, &data)
      let bitmap = data.count
      data.append(contentsOf: repeatElement(0, count: (children.count + 7) / 8))
      for (slot, child) in children.enumerated() where child != nil {
        data[bitmap + slot / 8] |= 1 << UInt8(slot % 8)
      }
      let childrenInsideBody = SyntaxCAS.childrenInsideBody(raw.kind, parent: parent, insideBody: insideBody)
      for child in children {
        if let child {
          try node(child, isRoot: false, parent: raw.kind, insideBody: childrenInsideBody)
        }
      }
    }

    /// The number of objects in `raw` that aren't inside other objects: the
    /// refs it owns.
    func objectCount(_ raw: RawSyntax, parent: SyntaxKind?, insideBody: Bool) -> Int {
      if cas.isObject(raw.kind, parent: parent, insideBody: insideBody) {
        return 1
      }
      guard let layout = raw.layoutView else { return 0 }
      let childrenInsideBody = SyntaxCAS.childrenInsideBody(raw.kind, parent: parent, insideBody: insideBody)
      return layout.children.reduce(0) {
        $0 + ($1.map { objectCount($0, parent: raw.kind, insideBody: childrenInsideBody) } ?? 0)
      }
    }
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

  private func node(
    ofObject ref: ObjectRef,
    arena: RawSyntaxArena,
    parent: SyntaxKind? = nil,
    insideBody: Bool = false
  ) throws(CASKitError) -> RawSyntax {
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
    let raw = try decoder.node(isRoot: true, parent: parent, insideBody: insideBody)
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

    mutating func node(isRoot: Bool, parent: SyntaxKind?, insideBody: Bool) throws(CASKitError) -> RawSyntax {
      let tag = try byte()
      switch tag & Tag.kindMask {
      case Tag.ref where !isRoot && tag == Tag.ref:
        guard nextRef < object.refCount else {
          throw malformed("more ref slots than refs")
        }
        let raw = try cas.node(ofObject: object.ref(at: nextRef), arena: arena, parent: parent, insideBody: insideBody)
        nextRef += 1
        guard cas.isObject(raw.kind, parent: parent, insideBody: insideBody) else {
          throw malformed("a \(raw.kind) is stored as an object, but the policy encodes it inline")
        }
        return raw

      case Tag.token where tag & ~Tag.tokenFlags == Tag.token:
        let tokenNumber = try varint()
        guard tokenNumber < tokenKindsByNumber.count, let kind = tokenKindsByNumber[tokenNumber] else {
          throw malformed("token kind \(tokenNumber) isn't known to this version of SwiftSyntax")
        }
        guard isRoot || !cas.isObject(.token, parent: parent, insideBody: insideBody) else {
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
          leadingTriviaPieceCount: leading.count,
          trailingTriviaPieceCount: trailing.count,
          presence: tag & Tag.missing != 0 ? .missing : .present,
          tokenDiagnostic: diagnostic,
          arena: arena,
          initializingLeadingTriviaWith: { _ = $0.initialize(from: leading) },
          initializingTrailingTriviaWith: { _ = $0.initialize(from: trailing) }
        )

      case Tag.layout where tag & ~Tag.overflow == Tag.layout:
        let kindNumber = try varint()
        guard kindNumber < syntaxKindsByNumber.count, let kind = syntaxKindsByNumber[kindNumber], kind != .token else {
          throw malformed(
            "syntax kind \(kindNumber) isn't known to this version of SwiftSyntax, or has another layout in it"
          )
        }
        guard isRoot || !cas.isObject(kind, parent: parent, insideBody: insideBody) else {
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
        let childrenInsideBody = SyntaxCAS.childrenInsideBody(kind, parent: parent, insideBody: insideBody)
        var children: [RawSyntax?] = []
        children.reserveCapacity(count)
        for slot in 0..<count {
          if object.unsafeData[bitmap + slot / 8] & (1 << UInt8(slot % 8)) != 0 {
            children.append(try node(isRoot: false, parent: kind, insideBody: childrenInsideBody))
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

  // MARK: Policy

  /// Whether a node of `kind`, child of a `parent`, inside a body or not, is
  /// stored as an object. Everything that walks objects decides with this.
  fileprivate func isObject(_ kind: SyntaxKind, parent: SyntaxKind?, insideBody: Bool) -> Bool {
    if insideBody && !policy.objectsInBodies {
      return false
    }
    if Self.isBody(kind, in: parent) {
      return policy.bodiesAreObjects
    }
    return isObjectKind[SyntaxCAS.index(of: kind)]
  }

  /// Bodies: of functions, initializers, deinitializers, and accessors, and
  /// the implicit getter of a computed property or subscript.
  fileprivate static func isBody(_ kind: SyntaxKind, in parent: SyntaxKind?) -> Bool {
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
  fileprivate static func childrenInsideBody(_ kind: SyntaxKind, parent: SyntaxKind?, insideBody: Bool) -> Bool {
    insideBody || isBody(kind, in: parent)
  }

  /// The parent kind of `node`, and whether it is inside a body.
  private static func context(of node: Syntax) -> (parent: SyntaxKind?, insideBody: Bool) {
    var ancestor = node.parent
    while let current = ancestor {
      if isBody(current.kind, in: current.parent?.kind) {
        return (node.parent?.kind, true)
      }
      ancestor = current.parent
    }
    return (node.parent?.kind, false)
  }

  // MARK: Checks

  /// Problems with the kind tables, which `generate-kind-tables.py` builds:
  /// every kind must have a stable number that maps back to it. Empty if
  /// there are none.
  @_spi(Testing)
  public static func kindTableProblems() -> [String] {
    var problems: [String] = []
    for (index, kind) in allSyntaxKinds.enumerated() {
      let number = syntaxKindNumbers[index]
      if number >= syntaxKindsByNumber.count || syntaxKindsByNumber[number] != kind {
        problems.append("syntax kind \(kind) has number \(number), which doesn't map back to it")
      }
      if SyntaxCAS.index(of: kind) != index {
        problems.append("syntax kind \(kind) isn't at its tag in allSyntaxKinds")
      }
    }
    for (index, kind) in allTokenKinds.enumerated() {
      let number = tokenKindNumbers[index]
      if Int(kind.rawValue) != index || number >= tokenKindsByNumber.count || tokenKindsByNumber[number] != kind {
        problems.append("token kind \(kind) has number \(number), which doesn't map back to it")
      }
    }
    for (index, kind) in allTokenDiagnosticKinds.enumerated() {
      let number = tokenDiagnosticKindNumbers[index]
      if number >= tokenDiagnosticKindsByNumber.count || tokenDiagnosticKindsByNumber[number] != kind {
        problems.append("token diagnostic kind \(kind) has number \(number), which doesn't map back to it")
      }
    }
    return problems
  }

  // MARK: Schema

  /// The schema object: what the encoding's numbers mean in this version of
  /// SwiftSyntax, and which kinds the policy stores as objects.
  /// The schema object: the format, and the policy. Kinds are stored as
  /// stable numbers (KindNumbers.txt), so the schema doesn't depend on the
  /// version of SwiftSyntax, and neither do the IDs of trees whose kinds it
  /// didn't change.
  private static func schemaBytes(_ policy: SyntaxCASPolicy) -> [UInt8] {
    let text = """
      swiftsyntax.cas.v3
      object-kinds \(policy.objectKinds.map { "\($0)" }.sorted().joined(separator: ","))
      trivia \(policy.ignoresTrivia ? "ignored" : "included")
      bodies \(policy.bodiesAreObjects ? "objects" : "inline")
      objects-in-bodies \(policy.objectsInBodies ? "yes" : "no")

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
