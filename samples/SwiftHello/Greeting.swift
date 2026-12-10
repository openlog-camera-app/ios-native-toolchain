import Foundation

enum Greeting {
    static func message() -> String {
        let squares = (1...5).map { $0 * $0 }
        return "Swift works!\n\n1..5 squared = \(squares)"
    }
}
