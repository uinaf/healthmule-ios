import Foundation
import SwiftParser
import SwiftSyntax

enum Violation: String, Error, CustomStringConvertible {
    case syntax = "Swift syntax error"
    case dependency = "HealthMuleCore may only import Foundation"
    case share = "HealthKit toShare must be empty"
    case write = "HealthKit write forbidden"
    case capability = "Expected HealthKit and no additional capabilities except background delivery"
    var description: String { rawValue }
}

final class SourceCheck: SyntaxVisitor {
    var imports: Set<String> = []
    var usesHealthStore = false
    var writes = false
    var sharesSamples = false

    override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
        if let name = node.path.first?.name.text { imports.insert(name) }
        return .skipChildren
    }

    override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
        if token.text == "HKHealthStore" { usesHealthStore = true }
        return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        let name = node.declName.baseName.text
        if ["save", "delete", "deleteObjects"].contains(name) { writes = true }
        return .visitChildren
    }

    override func visit(_ argument: LabeledExprSyntax) -> SyntaxVisitorContinueKind {
        if argument.label?.text == "toShare" {
            let value = argument.expression.tokens(viewMode: .sourceAccurate).map(\.text).joined()
            if !["nil", "[]", "Set()", "Set<HKSampleType>()"].contains(value) {
                sharesSamples = true
            }
        }
        return .visitChildren
    }
}

func checkSource(_ source: String, core: Bool) throws {
    let tree = Parser.parse(source: source)
    guard !tree.hasError else { throw Violation.syntax }
    let check = SourceCheck(viewMode: .sourceAccurate)
    check.walk(tree)
    if core {
        guard check.imports.isSubset(of: ["Foundation"]) else {
            throw Violation.dependency
        }
    } else {
        if check.sharesSamples { throw Violation.share }
        if check.usesHealthStore || check.imports.contains("HealthKit"), check.writes {
            throw Violation.write
        }
    }
}

func checkSources(in directory: String, core: Bool) throws {
    let root = URL(fileURLWithPath: directory)
    let paths = try FileManager.default.subpathsOfDirectory(atPath: directory)
        .filter { $0.hasSuffix(".swift") }
    guard !paths.isEmpty else { fail("No Swift sources in \(directory)") }
    for path in paths {
        let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        do {
            try checkSource(source, core: core)
        } catch {
            fail("\(directory)/\(path): \(error)")
        }
    }
}

func checkEntitlements(_ data: Data) throws {
    let values = try PropertyListDecoder().decode([String: Bool].self, from: data)
    let health = "com.apple.developer.healthkit"
    guard values[health] == true,
          Set(values.keys).isSubset(of: [health, "\(health).background-delivery"]) else {
        throw Violation.capability
    }
}

func checkRules() throws {
    try checkSource("import HealthKit; request(toShare: Set<HKSampleType>())", core: false)
    for (source, expected) in [
        (#"import HealthKit; let url = "https://example.org"; store.save(sample)"#, Violation.write),
        ("import HealthKit; store.delete(sample)", .write),
        ("request(toShare: [sample])", .share),
        ("import Foundation; import HealthKit", .dependency),
    ] {
        do {
            try checkSource(source, core: expected == .dependency)
        } catch let failure as Violation where failure == expected {
            continue
        }
        fail("Missing diagnostic: \(expected)")
    }
    let disabled = try PropertyListEncoder().encode(["com.apple.developer.healthkit": false])
    do {
        try checkEntitlements(disabled)
    } catch Violation.capability {
        return
    }
    fail("Entitlement check accepted disabled HealthKit")
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

do {
    try checkRules()
    try checkSources(in: "Sources/HealthMuleCore", core: true)
    try checkSources(in: "HealthMuleApp", core: false)
    let file = URL(fileURLWithPath: "HealthMuleApp/Resources/HealthMule.entitlements")
    try checkEntitlements(Data(contentsOf: file))
} catch {
    fail("\(error)")
}
