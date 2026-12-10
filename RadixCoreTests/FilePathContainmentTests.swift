import Testing

@testable import RadixCore

struct FilePathContainmentTests {
    @Test(arguments: [
        ("/scan", "/scan", true),
        ("/scan/a/b", "/scan", true),
        ("/scan/a", "/scan/", true),
        ("/a", "/", true),
        ("/", "/", true),
        ("/scan/...", "/scan", true),
        ("/scan/.hidden/..x", "/scan", true),
        ("/scanner", "/scan", false),
        ("/other", "/scan", false),
        ("/scan/..", "/scan", false),
        ("/scan/../etc", "/scan", false),
        ("/scan/a/../../etc", "/scan", false),
        ("/scan/./a", "/scan", false),
        ("/scan//a", "/scan", false),
        ("/scan/a/", "/scan", false),
        ("//a", "/", false),
        ("/..", "/", false),
    ])
    func testSafeSubpath(path: String, rootPath: String, isSafeSubpath: Bool) {
        #expect(FilePathContainment.isSafeSubpath(path, of: rootPath) == isSafeSubpath)
    }
}
