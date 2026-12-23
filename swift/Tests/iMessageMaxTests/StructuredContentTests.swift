import MCP
import XCTest
@testable import iMessageMax

final class StructuredContentTests: XCTestCase {
    func testStructuredContentIsOnlyEverAnObject() {
        XCTAssertNotNil(ToolCallDispatch.structuredContent(from: [.plainText(#"{"a":1}"#)]))
        XCTAssertNil(ToolCallDispatch.structuredContent(from: [.plainText("[1,2]")]))
        XCTAssertNil(ToolCallDispatch.structuredContent(from: [.plainText(#""text""#)]))
        XCTAssertNil(ToolCallDispatch.structuredContent(from: [.plainText("{}"), .plainText("{}")]))
    }
}
