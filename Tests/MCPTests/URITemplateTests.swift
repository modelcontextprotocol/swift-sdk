import Foundation
import Testing

@testable import MCP

@Suite("URI Template Tests")
struct URITemplateTests {
    @Test("Level-1 single-segment variables match and reject slashes")
    func singleSegmentVariables() {
        let template = URITemplate("file:///project/{name}")
        #expect(template.isValid)
        #expect(template.literalPrefixLength == "file:///project/".utf8.count)

        #expect(template.match("file:///project/README.md") == ["name": "README.md"])
        #expect(template.match("file:///project/a/b.md") == nil)
        #expect(template.match("file:///project/") == nil)
        #expect(template.match("file:///other/README.md") == nil)
    }

    @Test("Reserved {+var} matches across path segments")
    func reservedMultiSegmentVariables() {
        let template = URITemplate("file:///{+path}")
        #expect(template.isValid)
        #expect(template.literalPrefixLength == "file:///".utf8.count)

        #expect(template.match("file:///README.md") == ["path": "README.md"])
        #expect(template.match("file:///a/b/c.txt") == ["path": "a/b/c.txt"])
        #expect(template.match("file:///") == nil)
    }

    @Test("Reserved {+var} with trailing literal suffix")
    func reservedWithTrailingLiteral() {
        let template = URITemplate("docs://{+path}/raw")
        #expect(template.isValid)
        #expect(template.match("docs://a/b/c/raw") == ["path": "a/b/c"])
        #expect(template.match("docs://a/raw/b/raw") == ["path": "a/raw/b"])
        #expect(template.match("docs:///raw") == nil)
        #expect(template.match("docs://a/b/html") == nil)
    }

    @Test("Percent-decoding of variables fails closed on malformed escapes")
    func percentDecoding() {
        let single = URITemplate("search://{query}/{tag}")
        #expect(
            single.match("search://hello%20world/foo%2Fbar") == [
                "query": "hello world",
                "tag": "foo/bar",
            ])

        // Multi-byte UTF-8 percent encoding (%C3%A9 -> "é")
        #expect(
            single.match("search://caf%C3%A9/na%C3%AFve") == [
                "query": "café",
                "tag": "naïve",
            ])

        let reserved = URITemplate("file:///{+path}")
        #expect(reserved.match("file:///my%20docs/a%20b.txt") == ["path": "my docs/a b.txt"])
        // %2F inside {+var} decodes to "/"
        #expect(reserved.match("file:///dir/a%2Fb.txt") == ["path": "dir/a/b.txt"])

        // Invalid percent sequences, invalid UTF-8 byte escapes (%FF), truncated escapes,
        // differential-parsing payloads, and split percent escapes must fail closed (nil).
        #expect(single.match("search://100%ZZ/ok") == nil)
        #expect(single.match("search://bad%FFutf8/ok") == nil)
        #expect(single.match("search://%2E%2E%2Fsecret%ZZ/ok") == nil)
        #expect(reserved.match("file:///trailing%2") == nil)

        let adjacent = URITemplate("utf8://{a}{b}")
        #expect(adjacent.match("utf8://%20") == nil)
    }

    @Test("Multiple variables and empty segment rejection")
    func multipleVariablesAndEmptySegments() {
        let repo = URITemplate("github://{org}/repos/{repo}/issues/{id}")
        #expect(repo.isValid)
        #expect(
            repo.match("github://apple/repos/swift/issues/42") == [
                "org": "apple",
                "repo": "swift",
                "id": "42",
            ])
        #expect(repo.match("github:///repos/swift/issues/42") == nil)
        #expect(repo.match("github://apple/repos//issues/42") == nil)
        #expect(repo.match("github://apple/repos/swift/issues/") == nil)

        let dashed = URITemplate("items://{category}-{id}")
        #expect(dashed.match("items://books-123") == ["category": "books", "id": "123"])
        #expect(dashed.match("items://-123") == nil)
        #expect(dashed.match("items://books-") == nil)
    }

    @Test("Repeated variable names require exact scalar equality")
    func repeatedVariables() {
        let template = URITemplate("mirror://{id}/copy/{id}")
        #expect(template.isValid)
        #expect(template.match("mirror://42/copy/42") == ["id": "42"])
        #expect(template.match("mirror://42/copy/99") == nil)

        // Identical scalar sequence via percent-encoding matches.
        let nfc = "\u{00E9}"
        let nfd = "e\u{0301}"
        #expect(template.match("mirror://\(nfc)/copy/%C3%A9") == ["id": nfc])

        // Canonically equivalent but distinct Unicode scalar sequences must not match.
        #expect(template.match("mirror://\(nfc)/copy/\(nfd)") == nil)
        #expect(template.match("mirror://K/copy/\u{212A}") == nil)
    }

    @Test("Static literal-only template and multi-byte UTF-8 boundary safety")
    func literalOnlyAndUTF8() {
        let literalOnly = URITemplate("config://app/settings")
        #expect(literalOnly.isValid)
        #expect(literalOnly.literalPrefixLength == "config://app/settings".utf8.count)
        #expect(literalOnly.match("config://app/settings") == [:])
        #expect(literalOnly.match("config://app/settings/extra") == nil)

        let adjacent = URITemplate("utf8://{a}{b}")
        #expect(adjacent.isValid)
        let matched = adjacent.match("utf8://éñ")
        #expect(matched == ["a": "é", "b": "ñ"])

        let empty = URITemplate("")
        #expect(empty.isValid)
        #expect(empty.literalPrefixLength == 0)
        #expect(empty.match("") == [:])
        #expect(empty.match("nonempty") == nil)
    }

    @Test("Literals outside the URI character set match their RFC 6570 percent-encoded expansion")
    func percentEncodedLiterals() {
        let guide = URITemplate("docs://ガイド/{page}")
        #expect(guide.isValid)
        #expect(guide.match("docs://%E3%82%AC%E3%82%A4%E3%83%89/intro") == ["page": "intro"])
        #expect(guide.match("docs://ガイド/intro") == ["page": "intro"])
        #expect(guide.match("docs://%E3%82%AC/intro") == nil)

        // A literal after the variable, and an encoded value next to it
        let suffix = URITemplate("docs://{page}/概要")
        #expect(suffix.match("docs://a%20b/%E6%A6%82%E8%A6%81") == ["page": "a b"])

        // Characters that are ASCII but not allowed in a URI
        let spaced = URITemplate("file:///user guide/{+path}")
        #expect(spaced.match("file:///user%20guide/a/b.md") == ["path": "a/b.md"])

        // Reserved characters and existing triplets are copied unchanged
        let kept = URITemplate("docs://a%20b/(1)/{id}")
        #expect(kept.match("docs://a%20b/(1)/7") == ["id": "7"])
        #expect(kept.match("docs://a%2520b/(1)/7") == nil)
        #expect(kept.match("docs://a%20b/%281%29/7") == nil)

        // A lone `%` is encoded, a triplet at the end of a literal is not
        let percent = URITemplate("stats://100%/{x}")
        #expect(percent.match("stats://100%25/7") == ["x": "7"])
        let trailing = URITemplate("docs://é%20{x}")
        #expect(trailing.match("docs://%C3%A9%20foo") == ["x": "foo"])

        // A template that is one literal
        let single = URITemplate("docs://ガイド")
        #expect(single.match("docs://%E3%82%AC%E3%82%A4%E3%83%89") == [:])
        #expect(single.match("docs://%E3%82%AC%E3%82%A4%E3%83%89/x") == nil)

        // Lowercase hex digits and partly encoded literals do not match
        #expect(guide.match("docs://%e3%82%ac%e3%82%a4%e3%83%89/intro") == nil)
        #expect(guide.match("docs://%E3%82%ACイド/intro") == nil)
    }

    @Test("A URI that needs both literal passes stays within twice the single-pass step bound")
    func expandedLiteralStepBound() {
        let template = URITemplate("x://" + (0..<20).map { "{+v\($0)}" }.joined(separator: "é"))
        #expect(template.isValid)

        let bound = { (uri: String) in template.tokens.count * (uri.utf8.count + 1) }

        let encoded = "x://" + String(repeating: "aa%C3%A9", count: 19) + "aa"
        let match = template.matchWithStepCount(encoded)
        #expect(match.variables != nil)
        #expect(match.steps <= 2 * bound(encoded))

        // 18 of the 19 separators in each form, so both passes fail only on the last one
        let miss = "x://" + String(repeating: "aaéaa%C3%A9", count: 18) + "aa"
        let missResult = template.matchWithStepCount(miss)
        #expect(missResult.variables == nil)
        #expect(missResult.steps > bound(miss) / 2)
        #expect(missResult.steps <= 2 * bound(miss))
    }

    @Test("Dotted and percent-encoded RFC 6570 variable names compile and extract values")
    func dottedAndPercentEncodedVariableNames() {
        let template = URITemplate("item://{user.id}/{a%20b}")
        #expect(template.isValid)
        #expect(template.literalPrefixLength == "item://".utf8.count)
        #expect(
            template.match("item://42/hello%20world") == [
                "user.id": "42",
                "a%20b": "hello world",
            ])
        #expect(template.match("item://42/a/b") == nil)
        #expect(template.match("item:///hello") == nil)
    }

    @Test("RFC 6570 {/var} path-segment expansion matches, decodes, rejects slashes, and preserves literal prefix")
    func pathSegmentExpansion() {
        let pathSeg = URITemplate("mem://items{/id}")
        let level1 = URITemplate("mem://items/{id}")
        #expect(pathSeg.isValid)
        #expect(pathSeg.literalPrefixLength == level1.literalPrefixLength)
        #expect(pathSeg.literalPrefixLength == "mem://items/".utf8.count)

        #expect(pathSeg.match("mem://items/42") == ["id": "42"])
        #expect(pathSeg.match("mem://items/hello%20world") == ["id": "hello world"])
        #expect(pathSeg.match("mem://items/a%2Fb") == ["id": "a/b"])
        #expect(pathSeg.match("mem://items/a/b") == nil)
        #expect(pathSeg.match("mem://items/") == nil)
        #expect(pathSeg.match("mem://items") == nil)

        let chained = URITemplate("mem://items{/category}{/id}")
        #expect(chained.isValid)
        #expect(chained.literalPrefixLength == "mem://items/".utf8.count)
        #expect(chained.match("mem://items/books/42") == ["category": "books", "id": "42"])
        #expect(chained.match("mem://items/books") == nil)
        #expect(chained.match("mem://items/books/") == nil)
        #expect(chained.match("mem://items//42") == nil)

        let leading = URITemplate("{/root}{/leaf}")
        #expect(leading.isValid)
        #expect(leading.literalPrefixLength == 1)
        #expect(leading.match("/alpha/beta") == ["root": "alpha", "leaf": "beta"])
        #expect(leading.match("alpha/beta") == nil)

        let dotted = URITemplate("mem://items{/user.id}{/a%20b}")
        #expect(dotted.isValid)
        #expect(dotted.match("mem://items/42/hi%20there") == ["user.id": "42", "a%20b": "hi there"])

        // {/var} immediately after another variable
        let afterVar = URITemplate("mem://{a}{/b}")
        #expect(afterVar.isValid)
        #expect(afterVar.literalPrefixLength == "mem://".utf8.count)
        #expect(afterVar.match("mem://first/second") == ["a": "first", "b": "second"])
        #expect(afterVar.match("mem://first/second/third") == nil)

        // {/var} followed by a trailing literal
        let withSuffix = URITemplate("mem://items{/id}/details")
        #expect(withSuffix.isValid)
        #expect(withSuffix.match("mem://items/99/details") == ["id": "99"])
        #expect(withSuffix.match("mem://items/99/other") == nil)

        // Repeated variable names with {/var}
        let repeated = URITemplate("mem://x{/id}{/id}")
        #expect(repeated.isValid)
        #expect(repeated.match("mem://x/same/same") == ["id": "same"])
        #expect(repeated.match("mem://x/one/two") == nil)

        // Longer literal prefix beats broader reserved template
        let broad = URITemplate("mem://{+rest}")
        #expect(pathSeg.literalPrefixLength > broad.literalPrefixLength)
    }

    @Test("Literal prefix length drives deterministic precedence")
    func literalPrefixPrecedence() {
        let broad = URITemplate("file:///{+path}")
        let narrow = URITemplate("file:///project/{name}")
        let pathSeg = URITemplate("file:///project{/name}")
        let leadingVar = URITemplate("{scheme}:///project/{name}")

        #expect(narrow.literalPrefixLength == pathSeg.literalPrefixLength)
        #expect(narrow.literalPrefixLength > broad.literalPrefixLength)
        #expect(broad.literalPrefixLength > leadingVar.literalPrefixLength)
        #expect(leadingVar.literalPrefixLength == 0)
    }

    @Test("Malformed or unsupported templates fail safely without matching")
    func malformedTemplates() {
        let invalidTemplates = [
            "file:///{unclosed",
            "file:///stray}",
            "file:///{{nested}}",
            "file:///{}",
            "file:///{+}",
            "file:///{/}",
            "file:///{?query}",
            "file:///{#fragment}",
            "file:///{.ext}",
            "file:///{;param}",
            "file:///{&q}",
            "file:///{/a,b}",
            "file:///{/var*}",
            "file:///{/var:3}",
            "file:///{//var}",
            "file:///{/+var}",
            "file:///{+/var}",
            "file:///{a,b}",
            "file:///{a-b}",
            "file:///{.leading}",
            "file:///{trailing.}",
            "file:///{double..dot}",
            "file:///{bad%2}",
        ]

        for raw in invalidTemplates {
            let template = URITemplate(raw)
            #expect(!template.isValid, "Expected \(raw) to be invalid")
            #expect(template.match("file:///anything") == nil)
            #expect(template.match(raw) == nil)
        }
    }

    @Test("Adversarial multi-variable inputs complete within deterministic O(n * |tokens|) DP steps")
    func linearTimeOnAdversarialInputs() {
        let template = URITemplate("x://{+a}/{+b}/{+c}/{+d}/{+e}/{+f}/{+g}/{+h}/end")
        #expect(template.isValid)

        let repeated = String(repeating: "a/", count: 250)
        let matchingURI = "x://\(repeated)end"
        let failingURI = "x://\(repeated)nope"

        let matchResult = template.matchWithStepCount(matchingURI)
        let missResult = template.matchWithStepCount(failingURI)

        #expect(matchResult.variables != nil)
        #expect(matchResult.variables?["a"] == "a")
        #expect(matchResult.steps > 0)
        #expect(matchResult.steps <= template.tokens.count * (matchingURI.utf8.count + 1))

        #expect(missResult.variables == nil)
        #expect(missResult.steps <= template.tokens.count * (failingURI.utf8.count + 1))

        // Without trailing literal suffix shortcut: 20 reserved variables on failing inputs
        let manyVars = URITemplate(
            "x://" + (0..<20).map { "{+v\($0)}" }.joined(separator: "/")
        )
        let noSlashes = "x://" + String(repeating: "z", count: 500)
        let noSlashResult = manyVars.matchWithStepCount(noSlashes)
        #expect(noSlashResult.variables == nil)
        #expect(noSlashResult.steps > 0)
        #expect(noSlashResult.steps <= manyVars.tokens.count * (noSlashes.utf8.count + 1))

        // Nearly-matching input with 18 of 19 required slashes (longer than minimumLength)
        // forces DP across almost all tokens before failing on the 19th slash
        let almostMatching = "x://" + String(repeating: "aa/", count: 18) + "aa"
        let almostResult = manyVars.matchWithStepCount(almostMatching)
        #expect(almostResult.variables == nil)
        #expect(almostResult.steps > 0)
        #expect(almostResult.steps <= manyVars.tokens.count * (almostMatching.utf8.count + 1))
    }

    @Test("Exact boundary limits for maxURILength, maxTemplateLength, and maxTokenCount")
    func oversizedInputsFailClosed() {
        let template = URITemplate("file:///{+path}")
        #expect(template.isValid)

        let prefix = "file:///"
        let exactBody = String(repeating: "a", count: URITemplate.maxURILength - prefix.utf8.count)
        let exactMatch = template.match(prefix + exactBody)
        #expect(exactMatch == ["path": exactBody])

        let oversizedURI = prefix + exactBody + "b"
        #expect(oversizedURI.utf8.count == URITemplate.maxURILength + 1)
        #expect(template.match(oversizedURI) == nil)

        // Exact maxTemplateLength boundary: valid at ==, invalid at + 1
        let templateSuffix = "/{id}"
        let exactTemplatePrefix =
            "f://" + String(repeating: "x", count: URITemplate.maxTemplateLength - 4 - templateSuffix.utf8.count)
        let exactTemplateRaw = exactTemplatePrefix + templateSuffix
        #expect(exactTemplateRaw.utf8.count == URITemplate.maxTemplateLength)
        let exactTemplate = URITemplate(exactTemplateRaw)
        #expect(exactTemplate.isValid)
        #expect(exactTemplate.match(exactTemplatePrefix + "/42") == ["id": "42"])

        let overTemplateRaw = exactTemplatePrefix + "y" + templateSuffix
        #expect(overTemplateRaw.utf8.count == URITemplate.maxTemplateLength + 1)
        let overTemplate = URITemplate(overTemplateRaw)
        #expect(!overTemplate.isValid)
        #expect(overTemplate.match(exactTemplatePrefix + "y/42") == nil)

        // Exact maxTokenCount boundary: valid at == (128 tokens), invalid at + 1 (129 tokens)
        let halfTokens = URITemplate.maxTokenCount / 2
        let exactTokenTemplateRaw = "/" + (0..<halfTokens).map { "{v\($0)}" }.joined(separator: "/")
        let exactTokenTemplate = URITemplate(exactTokenTemplateRaw)
        #expect(exactTokenTemplate.isValid)
        #expect(exactTokenTemplate.tokens.count == URITemplate.maxTokenCount)
        let matchingMany = "/" + (0..<halfTokens).map { "\($0)" }.joined(separator: "/")
        #expect(exactTokenTemplate.match(matchingMany)?["v0"] == "0")
        #expect(exactTokenTemplate.match(matchingMany)?["v\(halfTokens - 1)"] == "\(halfTokens - 1)")

        let overTokenTemplate = URITemplate(exactTokenTemplateRaw + "/")
        #expect(!overTokenTemplate.isValid)
        #expect(overTokenTemplate.match(matchingMany + "/") == nil)

        // Exact maxTokenCount boundary with {/var} (each {/var} produces 2 tokens: literal "/" + variable)
        let exactPathSegRaw = (0..<halfTokens).map { "{/v\($0)}" }.joined()
        let exactPathSeg = URITemplate(exactPathSegRaw)
        #expect(exactPathSeg.isValid)
        #expect(exactPathSeg.tokens.count == URITemplate.maxTokenCount)
        #expect(exactPathSeg.match(matchingMany)?["v0"] == "0")

        let overPathSegByLiteral = URITemplate(exactPathSegRaw + "x")
        #expect(!overPathSegByLiteral.isValid)
        #expect(overPathSegByLiteral.match(matchingMany + "x") == nil)

        let overPathSegByVar = URITemplate((0..<(halfTokens + 1)).map { "{/v\($0)}" }.joined())
        #expect(!overPathSegByVar.isValid)
        #expect(overPathSegByVar.match(matchingMany + "/x") == nil)
    }
}
