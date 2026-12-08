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

// MARK: Storing trees in any store

/// Where a ``SyntaxTreeStorer`` stores objects: a CAS, or anything that
/// stores objects (data and references) and gives a reference to each.
public protocol SyntaxObjectSink {
  associatedtype Ref: Hashable
  associatedtype Failure: Error

  /// Stores an object, and returns its reference: equal data and references
  /// must give an equal reference.
  func store(data: [UInt8], refs: [Ref]) throws(Failure) -> Ref
}

/// Stores syntax trees, as `SyntaxCAS` stores them, in any
/// ``SyntaxObjectSink``, so that ``SyntaxTreeLoader`` loads them back.
///
/// Storing remembers the object of every node it stores, by node identity,
/// so storing a tree that shares nodes with one stored before (an edited
/// tree, or a tree with parts of another) only encodes the new nodes. It
/// doesn't key objects by their source text, as `SyntaxCAS` can.
///
/// A `SyntaxTreeStorer` isn't thread-safe.
public final class SyntaxTreeStorer<Sink: SyntaxObjectSink> {
  public typealias Ref = Sink.Ref

  /// Where objects are stored.
  public let sink: Sink
  /// Which nodes are objects of their own.
  public let policy: SyntaxCASPolicy
  /// The number of objects encoded and stored.
  public private(set) var storedObjects = 0

  private let isObjectKind: [Bool]
  private var schemaRef: Ref?
  /// The object of each node stored, by node identity: valid while the
  /// nodes' arenas are alive, which `arenas` ensures.
  private var objects: [RawSyntax.ID: Ref] = [:]
  private var arenas: [RetainedRawSyntaxArena] = []

  public init(sink: Sink, policy: SyntaxCASPolicy = .default) {
    self.sink = sink
    self.policy = policy
    self.isObjectKind = allSyntaxKinds.map { policy.objectKinds.contains($0) }
  }

  /// Stores `node` and everything in it, and returns its object's reference.
  /// The root is stored as an object whatever its kind.
  public func store(_ node: some SyntaxProtocol) throws(Sink.Failure) -> Ref {
    arenas.append(node.raw.arena)
    return try object(node.raw, parent: nil, insideBody: false, checkOverflow: node.hasMaximumNestingLevelOverflow)
  }

  /// The schema object of the policy: every object's first reference.
  public func schema() throws(Sink.Failure) -> Ref {
    if let schemaRef {
      return schemaRef
    }
    let ref = try sink.store(data: policy.schema, refs: [])
    schemaRef = ref
    return ref
  }

  private func object(
    _ raw: RawSyntax,
    parent: SyntaxKind?,
    insideBody: Bool,
    checkOverflow: Bool
  ) throws(Sink.Failure) -> Ref {
    if let ref = objects[raw.id] {
      return ref
    }
    var encoder = ObjectEncoder(policy: policy, isObjectKind: isObjectKind, checkOverflow: checkOverflow)
    encoder.encodeObject(raw, parent: parent, insideBody: insideBody)
    var refs = [try schema()]
    for child in encoder.children {
      refs.append(
        try object(child.raw, parent: child.parent, insideBody: child.insideBody, checkOverflow: checkOverflow)
      )
    }
    let ref = try sink.store(data: encoder.data, refs: refs)
    objects[raw.id] = ref
    storedObjects += 1
    return ref
  }
}

// MARK: Encoding one object

/// An object inside the object being encoded: its node, its context, and
/// where it starts in the tree's text.
struct ChildObject {
  let raw: RawSyntax
  let parent: SyntaxKind?
  let insideBody: Bool
  /// The UTF-8 offset of the node in the tree's text, and the kind of the
  /// token before it (0xFF if none): for keys by source text.
  let offset: Int
  let previousTokenKind: UInt8
}

/// Encodes one object's data: its subtree down to the objects inside it,
/// which it lists, in order, for the caller to store (each is a reference in
/// the data, and the object's next reference after the schema).
struct ObjectEncoder {
  typealias Tag = SyntaxEncoding.Tag

  let policy: SyntaxCASPolicy
  let isObjectKind: [Bool]
  /// Whether any node may have overflowed the parser's nesting limit, so the
  /// flag must be looked up per node. Normally false.
  let checkOverflow: Bool
  /// Where the next node starts in the tree's text, and the kind of the
  /// token before it.
  var offset = 0
  var previousTokenKind: UInt8 = 0xFF
  private(set) var data: [UInt8] = []
  private(set) var children: [ChildObject] = []

  init(
    policy: SyntaxCASPolicy,
    isObjectKind: [Bool],
    checkOverflow: Bool,
    offset: Int = 0,
    previousTokenKind: UInt8 = 0xFF
  ) {
    self.policy = policy
    self.isObjectKind = isObjectKind
    self.checkOverflow = checkOverflow
    self.offset = offset
    self.previousTokenKind = previousTokenKind
  }

  mutating func encodeObject(_ raw: RawSyntax, parent: SyntaxKind?, insideBody: Bool) {
    node(raw, isRoot: true, parent: parent, insideBody: insideBody)
  }

  private func isObject(_ kind: SyntaxKind, parent: SyntaxKind?, insideBody: Bool) -> Bool {
    SyntaxEncoding.isObject(kind, parent: parent, insideBody: insideBody, policy: policy, isObjectKind: isObjectKind)
  }

  private mutating func node(_ raw: RawSyntax, isRoot: Bool, parent: SyntaxKind?, insideBody: Bool) {
    if !isRoot, isObject(raw.kind, parent: parent, insideBody: insideBody) {
      data.append(Tag.ref)
      children.append(
        ChildObject(
          raw: raw,
          parent: parent,
          insideBody: insideBody,
          offset: offset,
          previousTokenKind: previousTokenKind
        )
      )
      offset += Int(raw.byteLength)
      if let kind = Self.lastTokenKind(raw) {
        previousTokenKind = kind
      }
      return
    }
    if let token = raw.tokenView {
      let kind = token.rawKind
      let text = token.rawText
      let leading = policy.ignoresTrivia ? [] : token.leadingRawTriviaPieces
      let trailing = policy.ignoresTrivia ? [] : token.trailingRawTriviaPieces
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
        appendVarint(tokenDiagnosticKindNumbers[SyntaxEncoding.diagnosticKindIndex[diagnostic.kind]!], &data)
        appendVarint(Int(diagnostic.byteOffset), &data)
      }
      offset += Int(raw.byteLength)
      previousTokenKind = kind.rawValue
      return
    }
    let layoutChildren = raw.layoutView!.children
    data.append(Tag.layout | (checkOverflow && Self.ownsNestingOverflow(raw) ? Tag.overflow : 0))
    appendVarint(syntaxKindNumbers[SyntaxEncoding.index(of: raw.kind)], &data)
    appendVarint(layoutChildren.count, &data)
    // A bitmap of the slots that hold a child, then the children.
    let bitmap = data.count
    data.append(contentsOf: repeatElement(0, count: (layoutChildren.count + 7) / 8))
    for (slot, child) in layoutChildren.enumerated() where child != nil {
      data[bitmap + slot / 8] |= 1 << UInt8(slot % 8)
    }
    let childrenInsideBody = SyntaxEncoding.childrenInsideBody(raw.kind, parent: parent, insideBody: insideBody)
    for child in layoutChildren {
      if let child {
        node(child, isRoot: false, parent: raw.kind, insideBody: childrenInsideBody)
      }
    }
  }

  /// The kind of `raw`'s last token.
  static func lastTokenKind(_ raw: RawSyntax) -> UInt8? {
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

  /// Whether the parser gave up nesting at `raw` itself, rather than in one
  /// of its children: the flag `RawSyntax.makeLayout` takes.
  static func ownsNestingOverflow(_ raw: RawSyntax) -> Bool {
    func overflows(_ raw: RawSyntax) -> Bool {
      Syntax(raw: raw, rawNodeArena: raw.arena).hasMaximumNestingLevelOverflow
    }
    guard overflows(raw) else { return false }
    return !raw.layoutView!.children.contains { $0.map(overflows) ?? false }
  }
}

func appendVarint(_ value: Int, _ data: inout [UInt8]) {
  var value = UInt(value)
  while value >= 0x80 {
    data.append(UInt8(value & 0x7F) | 0x80)
    value >>= 7
  }
  data.append(UInt8(value))
}

func appendText(_ text: SyntaxText, _ data: inout [UInt8]) {
  appendVarint(text.count, &data)
  if let base = text.baseAddress {
    data.append(contentsOf: UnsafeBufferPointer(start: base, count: text.count))
  }
}

func appendTrivia(_ pieces: [RawTriviaPiece], _ data: inout [UInt8]) {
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
