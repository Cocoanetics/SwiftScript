import Testing
@testable import SwiftScriptInterpreter

/// Regression coverage for issue #18: member declarations the
/// interpreter doesn't implement fail at the declaration instead of
/// being dropped and surfacing later as a misleading use-site error.
@Suite("Unsupported member declarations (issue #18)")
struct UnsupportedMemberTests {

    /// Evaluates `source` and expects an `unsupported` error whose
    /// message contains `message`, positioned at the text `anchor`.
    private func expectUnsupported(
        _ source: String,
        _ message: String,
        at anchor: String
    ) async throws {
        let interp = Interpreter()
        do {
            _ = try await interp.eval(source)
            Issue.record("expected a hard error for: \(source)")
        } catch let error as RuntimeError {
            guard case .unsupported(let text, let offset) = error else {
                Issue.record("expected .unsupported, got \(error)")
                return
            }
            #expect(text.contains(message))
            let range = try #require(source.range(of: anchor))
            #expect(offset == source.utf8.distance(from: source.startIndex, to: range.lowerBound))
        }
    }

    /// The headers that open each kind of member walk.
    static let walks = ["struct S", "class S", "actor S", "enum S", "extension Int"]

    /// Member declarations none of the walks implement.
    static let members = [
        ("struct Inner { var x: Int }", "StructDeclSyntax"),
        ("class Inner {}", "ClassDeclSyntax"),
        ("actor Inner {}", "ActorDeclSyntax"),
        ("enum Inner { case a }", "EnumDeclSyntax"),
        ("protocol Inner {}", "ProtocolDeclSyntax"),
        ("typealias ID = Int", "TypeAliasDeclSyntax"),
        ("#if os(macOS)\n    var x: Int { 1 }\n    #endif", "IfConfigDeclSyntax"),
    ]

    @Test(arguments: walks, members)
    func unhandledMemberFailsAtDeclaration(walk: String, member: (String, String)) async throws {
        try await expectUnsupported(
            "\(walk) {\n    \(member.0)\n}",
            "declaration \(member.1) in member position",
            at: member.0
        )
    }

    @Test(arguments: walks)
    func indexedSubscriptFailsAtDeclaration(walk: String) async throws {
        let member = "subscript(_ i: Int) -> Int { i }"
        try await expectUnsupported("\(walk) {\n    \(member)\n}", "in member position", at: member)
    }

    @Test func deinitFailsAtDeclaration() async throws {
        try await expectUnsupported(
            "class C {\n    deinit { print(\"bye\") }\n}",
            "declaration DeinitializerDeclSyntax in member position",
            at: "deinit"
        )
    }

    @Test(arguments: ["enum E {\n    case a\n", "struct S { var x: Int }\nextension S {\n"])
    func initOutsideStructOrClassBodyFailsAtDeclaration(prefix: String) async throws {
        try await expectUnsupported(
            prefix + "    init(twice n: Int) {}\n}",
            "declaration InitializerDeclSyntax in member position",
            at: "init(twice"
        )
    }

    @Test(arguments: ["struct", "class"], [
        "KeyPath<Point, Int>", "WritableKeyPath<Point, Int>",
        "ReferenceWritableKeyPath<Point, Int>", "Swift.KeyPath<Point, Int>",
    ])
    func keyPathDynamicMemberFailsAtDeclaration(keyword: String, type: String) async throws {
        let member = "subscript(dynamicMember kp: \(type)) -> Int { 0 }"
        try await expectUnsupported(
            "struct Point { var x: Int }\n@dynamicMemberLookup\n\(keyword) Box {\n    \(member)\n}",
            "subscript in member position",
            at: member
        )
    }

    @Test(arguments: ["struct", "class"], ["String", "KeyPath<Point, Int>"])
    func overloadedDynamicMemberFailsAtSecondDeclaration(keyword: String, type: String) async throws {
        let second = "subscript(dynamicMember other: \(type)) -> Int { 0 }"
        try await expectUnsupported(
            """
            struct Point { var x: Int }
            @dynamicMemberLookup
            \(keyword) Box {
                subscript(dynamicMember name: String) -> String { name }
                \(second)
            }
            """,
            "overloaded dynamicMember subscript in member position",
            at: second
        )
    }

    @Test(arguments: ["struct", "class"], ["String", "Swift.String"])
    func dynamicMemberSubscriptStillWorks(keyword: String, type: String) async throws {
        let interp = Interpreter()
        let result = try await interp.eval("""
            @dynamicMemberLookup
            \(keyword) Echo {
                subscript(dynamicMember name: \(type)) -> String {
                    get { name + "!" }
                }
            }
            Echo().hello
            """)
        #expect(result == .string("hello!"))
    }
}
