# This source file is part of the Swift.org open source project
#
# Copyright (c) 2014 - 2026 Apple Inc. and the Swift project authors
# Licensed under Apache License v2.0 with Runtime Library Exception
#
# See http://swift.org/LICENSE.txt for license information
# See http://swift.org/CONTRIBUTORS.txt for Swift project authors

# Loading and storing trees in any object store. SyntaxCAS.swift, which stores them in
# a swift-cas-kit store, needs the SwiftPM trait `CAS`.
add_swift_syntax_library(SwiftSyntaxCAS
  KindTables.swift
  SyntaxTreeLoader.swift
  SyntaxTreeStorer.swift
)

target_link_swift_syntax_libraries(SwiftSyntaxCAS PUBLIC
  SwiftSyntax)
