#!/usr/bin/env python3
"""Regenerates KindTables.swift, and extends KindNumbers.txt, from SwiftSyntax's sources.

SwiftSyntaxCAS stores kinds as stable numbers, so that IDs survive
swift-syntax versions that don't change the kinds a tree uses:

- KindNumbers.txt is an append-only registry. A syntax kind keeps its number
  for as long as its name and layout (its slots and their types, from
  RawSyntaxValidation.swift) don't change; a new kind, or a kind whose layout
  changed, gets a new number. Numbers are never reused, so an object from
  another version either decodes to the same tree, or fails to decode.
- Token kinds and token diagnostic kinds are numbered by name the same way.

KindTables.swift maps between the numbers and this version's enums.

Run from the swift-syntax root after updating swift-syntax:

    python3 Sources/SwiftSyntaxCAS/generate-kind-tables.py
"""

import hashlib
import os
import re

root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
registry_path = os.path.join(root, "Sources/SwiftSyntaxCAS/KindNumbers.txt")


def read(path):
    return open(os.path.join(root, path)).read()


def cases(text, enum_header):
    """The case names of the enum starting at `enum_header`, in order."""
    start = text.index(enum_header) + len(enum_header)
    depth = 1
    body = []
    for line in text[start:].splitlines():
        depth += line.count("{") - line.count("}")
        if depth == 0:
            break
        if depth == 1:
            body.append(line)
    return [m.group(1) for line in body if (m := re.match(r"\s*case\s+(\w+)\s*$", line))]


syntax_kinds = cases(read("Sources/SwiftSyntax/generated/SyntaxKind.swift"), "public enum SyntaxKind: Sendable {")
token_kinds = cases(
    read("Sources/SwiftSyntax/generated/TokenKind.swift"),
    "public enum RawTokenKind: UInt8, Equatable, Hashable {",
)
diagnostic_kinds = cases(read("Sources/SwiftSyntax/TokenDiagnostic.swift"), "public enum Kind: Sendable {")

# The layout of each syntax kind: the types of its slots, from its validation.
validation = read("Sources/SwiftSyntax/generated/raw/RawSyntaxValidation.swift")
validators = dict(re.findall(r"case \.(\w+):\n\s+validate(\w+)\(kind: kind, layout: layout\)", validation))


def layout_signature(kind):
    if kind == "token":
        return "token"
    name = validators[kind]
    body = validation[validation.index(f"func validate{name}(") :]
    body = body[: body.index("\n  func ", 1)] if "\n  func " in body[1:] else body
    slots = re.findall(r"verify\(layout\[\d+\], as: ([^,]+),", body)
    if slots:
        layout = "layout " + " ".join(slots)
    else:
        element = re.search(r"verify\(element, as: ([^,]+),", body)
        layout = "collection " + (element.group(1) if element else "")
    return hashlib.sha256(layout.encode()).hexdigest()[:16]


# Read the registry: class -> [(number, name, signature)].
registry = {"syntax": [], "token": [], "diagnostic": []}
if os.path.exists(registry_path):
    for line in open(registry_path):
        if line.startswith("#") or not line.strip():
            continue
        kind_class, number, name, signature = line.split()
        registry[kind_class].append((int(number), name, signature))


def assign(kind_class, names, signature):
    """Numbers for `names`, extending the registry for new ones."""
    entries = registry[kind_class]
    known = {(name, sig): number for number, name, sig in entries}
    next_number = max([number for number, _, _ in entries], default=-1) + 1
    numbers = []
    for name in names:
        key = (name, signature(name))
        if key not in known:
            known[key] = next_number
            entries.append((next_number, name, key[1]))
            next_number += 1
        numbers.append(known[key])
    return numbers


syntax_numbers = assign("syntax", syntax_kinds, layout_signature)
token_numbers = assign("token", token_kinds, lambda _: "-")
diagnostic_numbers = assign("diagnostic", diagnostic_kinds, lambda _: "-")

with open(registry_path, "w") as registry_file:
    registry_file.write(
        "# Stable kind numbers for SwiftSyntaxCAS: append-only, never edit or reuse.\n"
        "# class number name layout-signature\n"
    )
    for kind_class in ["syntax", "token", "diagnostic"]:
        for number, name, signature in sorted(registry[kind_class]):
            registry_file.write(f"{kind_class} {number} {name} {signature}\n")


def by_number(names, numbers, type_name):
    table = ["nil"] * (max(numbers) + 1)
    for name, number in zip(names, numbers):
        table[number] = f".{name}"
    return "[\n" + "\n".join(f"  {entry}," for entry in table) + "\n]"


def listing(names):
    return "[\n" + "\n".join(f"  .{name}," for name in names) + "\n]"


def names_literal(names):
    return "[\n" + "\n".join(f'  "{name}",' for name in names) + "\n]"


def numbers_literal(numbers):
    return "[" + ", ".join(str(n) for n in numbers) + "]"


output = f"""//===----------------------------------------------------------------------===//
//
// Automatically generated by generate-kind-tables.py. Do not edit.
//
//===----------------------------------------------------------------------===//

@_spi(Compiler) @_spi(ExperimentalLanguageFeatures) @_spi(RawSyntax) import SwiftSyntax

/// Every `SyntaxKind`, in declaration order: an enum's tag is its position here.
let allSyntaxKinds: [SyntaxKind] = {listing(syntax_kinds)}

/// The name of each kind of `allSyntaxKinds`, as schemas spell it (without
/// reflection, which `"\\(kind)"` uses).
let syntaxKindNames: [String] = {names_literal(syntax_kinds)}

/// The stable number of each kind of `allSyntaxKinds`, from KindNumbers.txt.
let syntaxKindNumbers: [Int] = {numbers_literal(syntax_numbers)}

/// The kind of each stable number, or `nil` for numbers of kinds, or layouts
/// of kinds, that this version doesn't have.
let syntaxKindsByNumber: [SyntaxKind?] = {by_number(syntax_kinds, syntax_numbers, "SyntaxKind")}

/// Every `RawTokenKind`, in declaration order (its raw value).
let allTokenKinds: [RawTokenKind] = {listing(token_kinds)}

/// The stable number of each kind of `allTokenKinds`.
let tokenKindNumbers: [Int] = {numbers_literal(token_numbers)}

/// The token kind of each stable number.
let tokenKindsByNumber: [RawTokenKind?] = {by_number(token_kinds, token_numbers, "RawTokenKind")}

/// Every `TokenDiagnostic.Kind`, in declaration order.
let allTokenDiagnosticKinds: [TokenDiagnostic.Kind] = {listing(diagnostic_kinds)}

/// The stable number of each kind of `allTokenDiagnosticKinds`.
let tokenDiagnosticKindNumbers: [Int] = {numbers_literal(diagnostic_numbers)}

/// The token diagnostic kind of each stable number.
let tokenDiagnosticKindsByNumber: [TokenDiagnostic.Kind?] = {by_number(diagnostic_kinds, diagnostic_numbers, "TokenDiagnostic.Kind")}
"""
open(os.path.join(root, "Sources/SwiftSyntaxCAS/KindTables.swift"), "w").write(output)
print(
    f"{len(syntax_kinds)} syntax kinds, {len(token_kinds)} token kinds, {len(diagnostic_kinds)} token diagnostic kinds; "
    f"registry has {sum(len(e) for e in registry.values())} entries"
)
