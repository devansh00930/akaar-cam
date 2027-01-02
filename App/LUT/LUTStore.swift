import Combine
import Foundation
import Metal

struct Look: Identifiable, Hashable {
    let id: String
    let name: String
    let category: String
    let pack: String?     // built-in file: "packs" or "looks"
    let offset: Int       // position in that file
    let fileURL: URL?     // imported .cube
}

/// Built-in looks plus the user's own .cube files.
final class LUTStore: ObservableObject {
    static let importedCategory = "My LUTs"
    static let favoritesCategory = "Favorites"

    @Published private(set) var looks: [Look] = []
    @Published private(set) var categories: [String] = []
    @Published private(set) var favorites: [String] = UserDefaults.standard.stringArray(forKey: "favorites") ?? []

    private struct Pack: Decodable {
        struct Item: Decodable {
            let id: String
            let name: String
            let category: String
            let offset: Int
        }
        let size: Int
        let looks: [Item]
    }

    private var builtIn: [Look] = []
    private var packSize: [String: Int] = [:]
    private var packData: [String: Data] = [:]
    private var cubes: [String: CubeFile] = [:]
    private var cache: [String: MTLTexture] = [:]

    init() {
        loadBuiltIn()
        reload()
    }

    /// Turns log into a normal looking picture.
    var natural: Look? { look(id: "clean.natural") }

    /// Dark leaves and clear flowers. It belongs together with a vignette and the right brightness.
    static let greenID = "akaar.lush-green"
    static let greenVignette = PhotoEffects.greenVignette
    var green: Look? { look(id: LUTStore.greenID) }

    var defaultLook: Look? { look(id: "clean.natural") ?? builtIn.first }

    func look(id: String) -> Look? { looks.first { $0.id == id } }

    // MARK: Loading

    private func loadBuiltIn() {
        // Downloaded packs come first in every category.
        for pack in ["packs", "looks"] {
            guard let indexURL = Bundle.main.url(forResource: pack, withExtension: "json"),
                  let binURL = Bundle.main.url(forResource: pack, withExtension: "bin"),
                  let json = try? Data(contentsOf: indexURL),
                  let index = try? JSONDecoder().decode(Pack.self, from: json),
                  let data = try? Data(contentsOf: binURL, options: .mappedIfSafe) else { continue }
            packSize[pack] = index.size
            packData[pack] = data
            builtIn += index.looks.map {
                Look(id: $0.id, name: $0.name, category: $0.category,
                     pack: pack, offset: $0.offset, fileURL: nil)
            }
        }
    }

    private var folder: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("LUTs", isDirectory: true)
    }

    private func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let imported = files
            .filter { $0.pathExtension.lowercased() == "cube" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { url in
                Look(id: "file." + url.lastPathComponent,
                     name: url.deletingPathExtension().lastPathComponent,
                     category: LUTStore.importedCategory,
                     pack: nil, offset: 0, fileURL: url)
            }
        looks = builtIn + imported
        // Natural first, so the starting point is always easy to find.
        if let index = looks.firstIndex(where: { $0.id == "clean.natural" }) {
            looks.insert(looks.remove(at: index), at: 0)
        }
        if let index = looks.firstIndex(where: { $0.id == LUTStore.greenID }), index > 1 {
            looks.insert(looks.remove(at: index), at: 1)
        }
        updateCategories()
    }

    private func updateCategories() {
        var names: [String] = looks.contains { favorites.contains($0.id) } ? [LUTStore.favoritesCategory] : []
        for look in looks where !names.contains(look.category) { names.append(look.category) }
        categories = names
    }

    // MARK: Favorites

    func looks(in category: String) -> [Look] {
        guard category == LUTStore.favoritesCategory else { return looks.filter { $0.category == category } }
        return favorites.compactMap { look(id: $0) }      // in the order they were added
    }

    func isFavorite(_ look: Look) -> Bool { favorites.contains(look.id) }

    func toggleFavorite(_ look: Look) {
        if let index = favorites.firstIndex(of: look.id) {
            favorites.remove(at: index)
        } else {
            favorites.append(look.id)
        }
        UserDefaults.standard.set(favorites, forKey: "favorites")
        updateCategories()
    }

    // MARK: Import

    @discardableResult
    func importCube(from source: URL) throws -> Look? {
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: source)
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw CubeError.notA3DLUT
        }
        _ = try CubeFile(text: text)   // check it before saving
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(source.lastPathComponent)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        try data.write(to: target)
        let id = "file." + target.lastPathComponent
        cache[id] = nil
        cubes[id] = nil
        reload()
        return look(id: id)
    }

    func delete(_ look: Look) {
        guard let url = look.fileURL else { return }
        try? FileManager.default.removeItem(at: url)
        cache[look.id] = nil
        cubes[look.id] = nil
        reload()
    }

    // MARK: LUT data

    /// The numbers of a LUT, for drawing thumbnails off the main thread.
    func table(for look: Look) -> LUTTable? {
        if let pack = look.pack {
            guard let n = packSize[pack], let data = packData[pack],
                  look.offset + n * n * n * 4 <= data.count else { return nil }
            return .packed(size: n, data: data, offset: look.offset)
        }
        return cube(for: look).map { .float(size: $0.size, rgb: $0.rgb) }
    }

    private func cube(for look: Look) -> CubeFile? {
        if let cached = cubes[look.id] { return cached }
        guard let url = look.fileURL, let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
              let cube = try? CubeFile(text: text) else { return nil }
        cubes[look.id] = cube
        return cube
    }

    func texture(for look: Look, device: MTLDevice) -> MTLTexture? {
        if let cached = cache[look.id] { return cached }
        let texture: MTLTexture?
        if let pack = look.pack {
            texture = packTexture(pack, offset: look.offset, device: device)
        } else if let cube = cube(for: look) {
            texture = LUTStore.texture(size: cube.size, rgb: cube.rgb, device: device)
        } else {
            texture = nil
        }
        cache[look.id] = texture
        return texture
    }

    private static var logTexture: MTLTexture?

    static func photoLog(device: MTLDevice) -> MTLTexture? {
        if logTexture == nil, case .float(let size, let rgb) = LogPhoto.preview { logTexture = texture(size: size, rgb: rgb, device: device) }
        return logTexture
    }

    private static func makeTexture(size: Int, format: MTLPixelFormat, device: MTLDevice) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = format
        descriptor.width = size
        descriptor.height = size
        descriptor.depth = size
        descriptor.usage = .shaderRead
        return device.makeTexture(descriptor: descriptor)
    }

    private func packTexture(_ pack: String, offset: Int, device: MTLDevice) -> MTLTexture? {
        guard let n = packSize[pack], let data = packData[pack],
              offset + n * n * n * 4 <= data.count,
              let texture = LUTStore.makeTexture(size: n, format: .rgb10a2Unorm, device: device) else { return nil }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(region: MTLRegionMake3D(0, 0, 0, n, n, n), mipmapLevel: 0, slice: 0,
                            withBytes: base + offset, bytesPerRow: n * 4, bytesPerImage: n * n * 4)
        }
        return texture
    }

    static func texture(size n: Int, rgb: [Float], device: MTLDevice) -> MTLTexture? {
        guard let texture = makeTexture(size: n, format: .rgba16Float, device: device) else { return nil }
        var pixels = [Float16](repeating: 1, count: n * n * n * 4)
        for i in 0..<(n * n * n) {
            pixels[i * 4] = Float16(rgb[i * 3])
            pixels[i * 4 + 1] = Float16(rgb[i * 3 + 1])
            pixels[i * 4 + 2] = Float16(rgb[i * 3 + 2])
        }
        pixels.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(region: MTLRegionMake3D(0, 0, 0, n, n, n), mipmapLevel: 0, slice: 0,
                            withBytes: base, bytesPerRow: n * 8, bytesPerImage: n * n * 8)
        }
        return texture
    }
}
