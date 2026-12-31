//  TestStoreFailure.swift
//  tca-kit

/// A failed `TestStore` assertion, passed to the `onFailure` handler of `TestStore`
///
/// `message` says what was expected and what the store actually had. The location is that of the
/// `send` or `receive` call that failed, taken from the `fileID`, `filePath`, `line` and `column`
/// parameters of that call. Both `TestStore` and the handler are described in `TestStore`.
public struct TestStoreFailure {
    /// The failed assertion, with the expected and the actual state
    public let message: String

    /// The file ID of the failing call, as `#fileID` gives it
    public let fileID: StaticString

    /// The file path of the failing call, as `#filePath` gives it
    public let filePath: StaticString

    /// The line of the failing call
    public let line: UInt

    /// The column of the failing call
    public let column: UInt

    public init(
        message: String,
        fileID: StaticString,
        filePath: StaticString,
        line: UInt,
        column: UInt
    ) {
        self.message = message
        self.fileID = fileID
        self.filePath = filePath
        self.line = line
        self.column = column
    }
}
