import Foundation

final class TodoStorage {
    static let shared = TodoStorage()

    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.example.lingnanvoice.todo-storage")
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private init() {}

    private var baseDirectory: URL {
        let documentsDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = documentsDirectory.appendingPathComponent("Todos", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private var recommendationsURL: URL { baseDirectory.appendingPathComponent("recommendations.json") }
    private var todosURL: URL { baseDirectory.appendingPathComponent("todos.json") }

    func loadRecommendations() -> [TodoRecommendation] {
        queue.sync { load([TodoRecommendation].self, from: recommendationsURL) ?? [] }
    }

    func saveRecommendations(_ recommendations: [TodoRecommendation]) throws {
        try queue.sync { try save(recommendations, to: recommendationsURL) }
    }

    func loadTodos() -> [TodoRecord] {
        queue.sync { load([TodoRecord].self, from: todosURL) ?? [] }
    }

    func saveTodos(_ todos: [TodoRecord]) throws {
        try queue.sync { try save(todos, to: todosURL) }
    }

    private func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    private func save<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try encoder.encode(value)
        try data.write(to: url, options: .atomic)
    }
}
