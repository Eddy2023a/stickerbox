import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import ApplicationServices
import Network

struct XY: Codable { let x: Double; let y: Double }
struct TextBox: Codable { let topLeft: XY; let bottomRight: XY }
struct RGBA: Codable {
    let red: Double; let green: Double; let blue: Double; let alpha: Double
    var color: NSColor { NSColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: alpha / 255) }
}
struct Composition: Codable { let bBox: TextBox; let textColor: RGBA; let shadowColor: RGBA }
struct Sticker: Codable {
    let id: String
    let md5: String
    let width: Int
    let height: Int
    let url: String
    let thumbnailUrl: String
    let composition: Composition?
    static func bundled() -> [Sticker] {
        guard let file = Bundle.main.url(forResource: "templates", withExtension: "json"), let data = try? Data(contentsOf: file), let values = try? JSONDecoder().decode([Sticker].self, from: data) else { return [] }
        return values.compactMap { value in
            guard let resource = Bundle.main.resourceURL?.appendingPathComponent(value.url), FileManager.default.fileExists(atPath: resource.path) else { return nil }
            return Sticker(id: value.id, md5: value.md5, width: value.width, height: value.height, url: resource.absoluteString, thumbnailUrl: resource.absoluteString, composition: value.composition)
        }
    }
}
struct SearchResult: Codable {
    let ok: Bool
    let query: String
    let count: Int
    let hasNext: Bool
    let items: [Sticker]
    let templates: [Sticker]?
}
struct Connection: Codable { let version: Int; let baseUrl: String; let token: String; let expiresAt: Double? }
struct ErrorPayload: Decodable { let error: String? }

enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

final class QQClient {
    private var connection: Connection?
    private let queue = DispatchQueue(label: "stickerbox.connection", qos: .userInitiated)
    private let session: URLSession
    private var searchTask: URLSessionDataTask?
    private var requestGeneration = 0
    private var connecting = false
    private var waiters: [(Result<Connection, Error>) -> Void] = []
    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 25
        configuration.urlCache = nil
        configuration.connectionProxyDictionary = [:]
        session = URLSession(configuration: configuration)
    }
    deinit { session.invalidateAndCancel() }
    func cancel() { requestGeneration += 1; searchTask?.cancel(); searchTask = nil }
    func reconnect() {
        connection = nil
    }
    func ensure(_ completion: @escaping (Result<Connection, Error>) -> Void) {
        if let current = connection { completion(.success(current)); return }
        waiters.append(completion)
        if connecting { return }
        connecting = true
        queue.async {
            do {
                guard let helper = Bundle.main.url(forResource: "connect_qq", withExtension: "py") else { throw AppError.message("连接组件缺失，请重新打开 App。") }
                let process = Process()
                let pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                process.arguments = [helper.path]
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus != 0 {
                    let text = (try? JSONDecoder().decode(ErrorPayload.self, from: data).error) ?? "QQ 未连接，请打开调试副本并登录。"
                    throw AppError.message(text)
                }
                let config = try JSONDecoder().decode(Connection.self, from: data)
                guard let url = URL(string: config.baseUrl), url.host == "127.0.0.1", url.scheme == "http" else { throw AppError.message("QQ 连接地址无效。") }
                DispatchQueue.main.async { self.finishConnection(.success(config)) }
            } catch { DispatchQueue.main.async { self.finishConnection(.failure(error)) } }
        }
    }
    private func finishConnection(_ result: Result<Connection, Error>) {
        connecting = false
        if case .success(let config) = result { connection = config }
        let callbacks = waiters; waiters.removeAll()
        callbacks.forEach { $0(result) }
    }
    func search(_ query: String, completion: @escaping (Result<SearchResult, Error>) -> Void) {
        cancel()
        let ticket = requestGeneration
        ensure { result in
            guard ticket == self.requestGeneration else { return }
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let config):
                var components = URLComponents(string: config.baseUrl + "/search")!
                components.queryItems = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "limit", value: "50")]
                var request = URLRequest(url: components.url!)
                request.setValue("Bearer " + config.token, forHTTPHeaderField: "Authorization")
                self.searchTask = self.session.dataTask(with: request) { data, response, error in
                    if let error = error as NSError?, error.code == NSURLErrorCancelled { return }
                    var result: Result<SearchResult, Error>
                    do {
                        if let error = error { throw error }
                        guard let data = data, let response = response as? HTTPURLResponse else { throw AppError.message("QQ 暂时没有响应。") }
                        guard response.statusCode == 200 else {
                            let details = try? JSONDecoder().decode(ErrorPayload.self, from: data)
                            let raw = details?.error ?? "搜索暂时不可用，请重试。"
                            let message = raw.contains("already running") ? "正在处理上一次搜索，请稍候重试。" : raw.contains("timed out") ? "QQ 搜索超时，请再试一次。" : raw
                            throw AppError.message(message)
                        }
                        result = .success(try JSONDecoder().decode(SearchResult.self, from: data))
                    } catch { result = .failure(error) }
                    DispatchQueue.main.async { completion(result) }
                }
                self.searchTask?.resume()
            }
        }
    }
}

enum Render {
    static func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    static var cache: URL {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("StickerBox", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
    static func thumbnail(_ data: Data, pixels: Int = 144) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: pixels, kCGImageSourceShouldCacheImmediately: true, kCGImageSourceCreateThumbnailWithTransform: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
    static func animatedPreview(_ data: Data, sticker: Sticker? = nil, text: String? = nil) -> NSImage? {
        guard data.count <= 20 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 1 else { return nil }
        let animation: Data
        if let sticker = sticker, sticker.composition != nil, let text = text {
            guard let file = try? save(data, sticker: sticker, text: text),
                  let rendered = try? Data(contentsOf: file) else { return nil }
            animation = rendered
        } else {
            animation = data
        }
        guard let frames = NSBitmapImageRep(data: animation),
              let count = frames.value(forProperty: .frameCount) as? Int, count > 1 else { return nil }
        let image = NSImage(size: frames.size)
        image.addRepresentation(frames)
        return image
    }
    static func composed(_ image: CGImage, text: String, info: Composition) -> CGImage? {
        let width = image.width, height = image.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let box = info.bBox
        let rect = CGRect(x: Double(width) * box.topLeft.x, y: Double(height) * (1 - box.bottomRight.y), width: Double(width) * (box.bottomRight.x - box.topLeft.x), height: Double(height) * (box.bottomRight.y - box.topLeft.y)).insetBy(dx: 1, dy: 1)
        guard rect.width > 0, rect.height > 0 else { return context.makeImage() }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        var fontSize = min(CGFloat(height) * 0.15, rect.height * 0.88)
        var attributes: [NSAttributedString.Key: Any] = [:]
        var measured = NSRect.zero
        repeat {
            attributes = [.font: NSFont.systemFont(ofSize: fontSize, weight: .heavy), .foregroundColor: info.textColor.color, .strokeColor: info.shadowColor.color, .strokeWidth: -3.2, .paragraphStyle: paragraph]
            measured = (text as NSString).boundingRect(with: NSSize(width: rect.width, height: 1000), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes)
            if measured.height <= rect.height + 1 && measured.width <= rect.width + 1 { break }
            fontSize -= 1
        } while fontSize > max(7, CGFloat(height) * 0.035)
        let drawRect = NSRect(x: rect.minX, y: rect.midY - min(measured.height, rect.height) / 2, width: rect.width, height: min(measured.height, rect.height))
        (text as NSString).draw(with: drawRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
    static func save(_ data: Data, sticker: Sticker, text: String?) throws -> URL {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { throw AppError.message("这张表情暂时无法读取。") }
        let type = CGImageSourceGetType(source).flatMap { UTType($0 as String) }
        let count = CGImageSourceGetCount(source)
        let key = hash(sticker.md5 + "|" + (text ?? "original"))
        if let text = text, let composition = sticker.composition {
            let animated = count > 1
            let destination = cache.appendingPathComponent(key + (animated ? ".gif" : ".png"))
            if FileManager.default.fileExists(atPath: destination.path) { return try forChat(destination) }
            let outputType = animated ? UTType.gif.identifier : UTType.png.identifier
            guard let output = CGImageDestinationCreateWithURL(destination as CFURL, outputType as CFString, animated ? count : 1, nil) else { throw AppError.message("无法保存合成表情。") }
            if animated {
                let sourceProperties = CGImageSourceCopyProperties(source, nil) as? [String: Any]
                let gif = sourceProperties?[kCGImagePropertyGIFDictionary as String] ?? [kCGImagePropertyGIFLoopCount: 0]
                CGImageDestinationSetProperties(output, [kCGImagePropertyGIFDictionary: gif] as CFDictionary)
            }
            for index in 0..<(animated ? count : 1) {
                autoreleasepool {
                    if let frame = CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCache: false] as CFDictionary), let result = composed(frame, text: text, info: composition) {
                        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil)
                        CGImageDestinationAddImage(output, result, properties)
                    }
                }
            }
            guard CGImageDestinationFinalize(output) else { try? FileManager.default.removeItem(at: destination); throw AppError.message("合成失败，请换一个模板。") }
            return try forChat(destination)
        }
        let ext = type?.preferredFilenameExtension ?? "gif"
        let file = cache.appendingPathComponent(key + "." + ext)
        if !FileManager.default.fileExists(atPath: file.path) { try data.write(to: file, options: .atomic) }
        return try forChat(file)
    }
    static let chatMaxPixels = 160
    static func forChat(_ file: URL) throws -> URL {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int else { throw AppError.message("无法读取表情尺寸。") }
        guard max(width, height) > chatMaxPixels else { return file }
        let frames = CGImageSourceGetCount(source), animated = frames > 1
        let output = cache.appendingPathComponent("chat160-" + hash(file.lastPathComponent) + (animated ? ".gif" : ".png"))
        if FileManager.default.fileExists(atPath: output.path) { return output }
        let temporary = output.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, (animated ? UTType.gif.identifier : UTType.png.identifier) as CFString, frames, nil) else {
            throw AppError.message("无法缩小表情。")
        }
        if animated {
            let properties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
            CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: properties?[kCGImagePropertyGIFDictionary] ?? [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        }
        for index in 0..<frames {
            let added = autoreleasepool { () -> Bool in
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: chatMaxPixels,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true
                ] as CFDictionary) else { return false }
                let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
                let frameProperties: CFDictionary? = animated ? [kCGImagePropertyGIFDictionary: properties?[kCGImagePropertyGIFDictionary] ?? [:]] as CFDictionary : nil
                CGImageDestinationAddImage(destination, image, frameProperties)
                return true
            }
            guard added else { throw AppError.message("表情某一帧无法缩小，未复制或发送。") }
        }
        guard CGImageDestinationFinalize(destination) else { throw AppError.message("表情缩小失败。") }
        try FileManager.default.moveItem(at: temporary, to: output)
        return output
    }
    static func copy(_ originalFile: URL) throws -> Bool {
        let file = try forChat(originalFile)
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 160] as CFDictionary) else { throw AppError.message("无法复制图片。") }
        let item = NSPasteboardItem()
        item.setString(file.absoluteString, forType: .fileURL)
        let animated = CGImageSourceGetCount(source) > 1
        if let type = CGImageSourceGetType(source) { item.setData(data, forType: NSPasteboard.PasteboardType(type as String)) }
        let png = NSMutableData()
        if let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            if CGImageDestinationFinalize(destination) { item.setData(png as Data, forType: .png) }
        }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.writeObjects([item]) else { throw AppError.message("剪贴板写入失败。") }
        return animated
    }
    static func trimDiskCache() {
        let protected = NSPasteboard.general.string(forType: .fileURL).flatMap { URL(string: $0)?.path }
        let files = (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        let ordered = files.sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        var total = 0
        for file in ordered {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += size
            if total > 80 * 1024 * 1024 && file.path != protected { try? FileManager.default.removeItem(at: file) }
        }
    }
}

enum RecentStickers {
    private static let limit = 24
    private static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("StickerBox/RecentStickers", isDirectory: true)

    private static func files() -> [URL] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys),
                                                                    options: [.skipsHiddenFiles])) ?? []
        return entries.compactMap { file -> (URL, Date)? in
            guard let metadata = try? file.resourceValues(forKeys: keys), metadata.isRegularFile == true else { return nil }
            return (file, metadata.contentModificationDate ?? .distantPast)
        }.sorted { $0.1 > $1.1 }.map { $0.0 }
    }

    static func list() -> [Sticker] {
        files().prefix(limit).map { file in
            Sticker(id: file.lastPathComponent, md5: file.lastPathComponent, width: 160, height: 160,
                    url: file.absoluteString, thumbnailUrl: file.absoluteString, composition: nil)
        }
    }

    static func record(_ file: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let entry = directory.appendingPathComponent(file.lastPathComponent)
        if !manager.fileExists(atPath: entry.path) {
            // Keep an independent copy so recency does not change the render cache's timestamps.
            try manager.copyItem(at: file, to: entry)
        }
        try manager.setAttributes([.modificationDate: Date()], ofItemAtPath: entry.path)
        let clipboardFile = NSPasteboard.general.string(forType: .fileURL).flatMap { URL(string: $0) }
        for expired in files().dropFirst(limit) where expired != clipboardFile {
            try? manager.removeItem(at: expired)
        }
    }
}

final class ImageLoader {
    let cache = NSCache<NSString, NSImage>()
    private let session: URLSession
    private let lock = NSLock()
    private var tasks: [UUID: URLSessionDataTask] = [:]
    private var generation = 0
    init() {
        cache.totalCostLimit = 4 * 1024 * 1024
        cache.countLimit = 32
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        session = URLSession(configuration: configuration)
    }
    deinit { session.invalidateAndCancel() }
    func load(_ sticker: Sticker, text: String?, completion: @escaping (NSImage?) -> Void) {
        lock.lock(); let ticket = generation; lock.unlock()
        let key = (sticker.md5 + "|" + (text ?? "")) as NSString
        if let image = cache.object(forKey: key) { completion(image); return }
        guard let url = URL(string: sticker.thumbnailUrl.isEmpty ? sticker.url : sticker.thumbnailUrl) else { completion(nil); return }
        if url.isFileURL {
            DispatchQueue.global(qos: .userInitiated).async {
                var image: NSImage?
                if let data = try? Data(contentsOf: url), var cg = Render.thumbnail(data) {
                    if let text = text, let composition = sticker.composition, let rendered = Render.composed(cg, text: text, info: composition) { cg = rendered }
                    image = NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
                    self.lock.lock()
                    if ticket == self.generation { self.cache.setObject(image!, forKey: key, cost: cg.width * cg.height * 4) }
                    self.lock.unlock()
                }
                DispatchQueue.main.async { completion(image) }
            }
            return
        }
        let id = UUID()
        let task = session.dataTask(with: url) { data, response, error in
            self.lock.lock(); self.tasks.removeValue(forKey: id); self.lock.unlock()
            guard error == nil, let data = data, data.count < 10 * 1024 * 1024, (response as? HTTPURLResponse)?.statusCode == 200 else { DispatchQueue.main.async { completion(nil) }; return }
            var cg = Render.thumbnail(data)
            if let text = text, let composition = sticker.composition, let original = cg { cg = Render.composed(original, text: text, info: composition) }
            guard let image = cg else { DispatchQueue.main.async { completion(nil) }; return }
            let nsImage = NSImage(cgImage: image, size: NSSize(width: image.width / 2, height: image.height / 2))
            self.lock.lock()
            if ticket == self.generation { self.cache.setObject(nsImage, forKey: key, cost: image.width * image.height * 4) }
            self.lock.unlock()
            DispatchQueue.main.async { completion(nsImage) }
        }
        lock.lock(); tasks[id] = task; lock.unlock(); task.resume()
    }
    func clear() {
        lock.lock(); generation += 1; let active = Array(tasks.values); tasks.removeAll(); cache.removeAllObjects(); lock.unlock()
        active.forEach { $0.cancel() }
    }
}

final class StickerPreviewView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class CardButton: NSButton {
    private var area: NSTrackingArea?
    private(set) var isHovered = false
    var hoverChanged: ((Bool) -> Void)?
    // Handle the first click even when the sticker panel is not yet active.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = area { removeTrackingArea(area) }
        area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area!)
    }
    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.10).cgColor
        hoverChanged?(true)
    }
    override func mouseExited(with event: NSEvent) { resetHover() }
    func resetHover() {
        isHovered = false
        layer?.backgroundColor = NSColor.clear.cgColor
        hoverChanged?(false)
    }
}

final class StickerItem: NSCollectionViewItem {
    let button = CardButton()
    var key = ""
    var action: (() -> Void)?
    override func loadView() {
        view = NSView()
        button.translatesAutoresizingMaskIntoConstraints = false
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyUpOrDown
        button.wantsLayer = true; button.layer?.cornerRadius = 9
        button.target = self; button.action = #selector(clicked)
        view.addSubview(button)
        NSLayoutConstraint.activate([button.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 2), button.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -2), button.topAnchor.constraint(equalTo: view.topAnchor, constant: 2), button.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -2)])
    }
    override func prepareForReuse() {
        super.prepareForReuse()
        button.resetHover()
        button.hoverChanged = nil
        key = ""; button.image = nil; action = nil
    }
    @objc func clicked() { action?() }
}

final class PanelController: NSViewController, NSSearchFieldDelegate, NSCollectionViewDataSource {
    static let standardSize = NSSize(width: 624, height: 560)
    static let toolbarSize = NSSize(width: 420, height: 404)
    var compactLayout = false
    let searchField = NSSearchField()
    private let collection = NSCollectionView()
    private let scroll = NSScrollView()
    private let stickerPreview = StickerPreviewView()
    private var previewTask: DispatchWorkItem?
    private var previewDownload: URLSessionDataTask?
    private var previewGeneration = 0
    private weak var previewSource: CardButton?
    private let allButton = NSButton(title: "全部表情", target: nil, action: nil)
    private let composeButton = NSButton(title: "生成表情", target: nil, action: nil)
    private let recentButton = NSButton(title: "最近使用", target: nil, action: nil)
    private let allLine = NSView(), composeLine = NSView(), recentLine = NSView()
    private let status = NSTextField(labelWithString: "点击菜单栏图标，读取剪贴板关键词")
    private let spinner = NSProgressIndicator()
    private let emptyTitle = NSTextField(labelWithString: "搜一个表情吧")
    private let emptyDetail = NSTextField(labelWithString: "输入关键词，或复制文字后点击菜单栏图标")
    private let client = QQClient(), images = ImageLoader()
    private var debounce: DispatchWorkItem?
    private var result: SearchResult?
    private var items: [Sticker] = []
    private var generation = 0
    private var tab = 0
    private var copying = false
    private lazy var copySession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        return URLSession(configuration: configuration)
    }()
    private var requestedQuery: String?
    private lazy var bundledTemplates = Sticker.bundled()
    var didCopy: ((Int) -> Void)?
    var inputText: String { searchField.currentEditor()?.string ?? searchField.stringValue }

    override func loadView() {
        let size = compactLayout ? Self.toolbarSize : Self.standardSize
        view = NSView(frame: NSRect(origin: .zero, size: size))
        view.wantsLayer = true
        searchField.placeholderString = "搜索表情"
        searchField.font = .systemFont(ofSize: compactLayout ? 14 : 16)
        searchField.controlSize = compactLayout ? .regular : .large
        searchField.isEditable = true
        searchField.isSelectable = true
        searchField.isBezeled = true
        searchField.drawsBackground = true
        searchField.delegate = self
        searchField.focusRingType = .none
        searchField.sendsSearchStringImmediately = false
        searchField.sendsWholeSearchString = true
        searchField.target = self; searchField.action = #selector(searchNow)
        searchField.setAccessibilityLabel("搜索表情")
        let reconnect = NSButton(image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "重连 QQ")!, target: self, action: #selector(reconnectQQ))
        reconnect.isBordered = false; reconnect.toolTip = "重新连接 QQ"
        allButton.target = self; allButton.action = #selector(showAll)
        composeButton.target = self; composeButton.action = #selector(showCompose)
        recentButton.target = self; recentButton.action = #selector(showRecent)
        for button in [allButton, composeButton, recentButton] { button.isBordered = false; button.font = .systemFont(ofSize: compactLayout ? 14 : 17, weight: .semibold); button.alignment = .left }
        for line in [allLine, composeLine, recentLine] { line.wantsLayer = true; line.layer?.cornerRadius = 1.5; line.layer?.backgroundColor = NSColor.controlAccentColor.cgColor }
        let layout = NSCollectionViewFlowLayout()
        let horizontalInset: CGFloat = compactLayout ? 12 : 16
        let spacing: CGFloat = 10
        let scrollbarAllowance: CGFloat = 16
        let cellSize = floor((size.width - 2 * horizontalInset - 4 * spacing - scrollbarAllowance) / 5)
        layout.itemSize = NSSize(width: cellSize, height: cellSize)
        layout.minimumInteritemSpacing = spacing
        layout.minimumLineSpacing = spacing
        layout.sectionInset = compactLayout
            ? NSEdgeInsets(top: 5, left: 12, bottom: 10, right: 12)
            : NSEdgeInsets(top: 8, left: 16, bottom: 14, right: 16)
        collection.collectionViewLayout = layout
        collection.dataSource = self
        collection.backgroundColors = [.clear]
        collection.frame = NSRect(x: 0, y: 0, width: size.width, height: size.height - 140)
        collection.autoresizingMask = [.width]
        collection.register(StickerItem.self, forItemWithIdentifier: NSUserInterfaceItemIdentifier("Sticker"))
        collection.isSelectable = false
        scroll.documentView = collection
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = false
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrollDidMove),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        emptyTitle.font = .systemFont(ofSize: 21, weight: .semibold); emptyTitle.textColor = .secondaryLabelColor
        emptyTitle.alignment = .center
        emptyDetail.font = .systemFont(ofSize: 12); emptyDetail.textColor = .tertiaryLabelColor; emptyDetail.alignment = .center
        for child in [searchField, reconnect, allButton, composeButton, recentButton, allLine, composeLine, recentLine, scroll, status, spinner, emptyTitle, emptyDetail] { child.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(child) }
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: view.topAnchor, constant: compactLayout ? 12 : 17), searchField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20), searchField.trailingAnchor.constraint(equalTo: reconnect.leadingAnchor, constant: -10), searchField.heightAnchor.constraint(equalToConstant: compactLayout ? 31 : 38),
            reconnect.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -18), reconnect.centerYAnchor.constraint(equalTo: searchField.centerYAnchor), reconnect.widthAnchor.constraint(equalToConstant: 25), reconnect.heightAnchor.constraint(equalToConstant: 28),
            allButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22), allButton.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: compactLayout ? 7 : 15), allButton.heightAnchor.constraint(equalToConstant: 30), allButton.widthAnchor.constraint(equalToConstant: 86),
            composeButton.leadingAnchor.constraint(equalTo: allButton.trailingAnchor, constant: 28), composeButton.topAnchor.constraint(equalTo: allButton.topAnchor), composeButton.heightAnchor.constraint(equalTo: allButton.heightAnchor), composeButton.widthAnchor.constraint(equalToConstant: 100),
            recentButton.leadingAnchor.constraint(equalTo: composeButton.trailingAnchor, constant: 18), recentButton.topAnchor.constraint(equalTo: allButton.topAnchor), recentButton.heightAnchor.constraint(equalTo: allButton.heightAnchor), recentButton.widthAnchor.constraint(equalToConstant: 88),
            recentLine.leadingAnchor.constraint(equalTo: recentButton.leadingAnchor), recentLine.topAnchor.constraint(equalTo: allLine.topAnchor), recentLine.heightAnchor.constraint(equalTo: allLine.heightAnchor), recentLine.widthAnchor.constraint(equalToConstant: 70),
            allLine.leadingAnchor.constraint(equalTo: allButton.leadingAnchor), allLine.topAnchor.constraint(equalTo: allButton.bottomAnchor, constant: 2), allLine.heightAnchor.constraint(equalToConstant: 3), allLine.widthAnchor.constraint(equalToConstant: 70),
            composeLine.leadingAnchor.constraint(equalTo: composeButton.leadingAnchor), composeLine.topAnchor.constraint(equalTo: allLine.topAnchor), composeLine.heightAnchor.constraint(equalTo: allLine.heightAnchor), composeLine.widthAnchor.constraint(equalToConstant: 70),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor), scroll.topAnchor.constraint(equalTo: allLine.bottomAnchor, constant: compactLayout ? 6 : 12), scroll.bottomAnchor.constraint(equalTo: status.topAnchor, constant: -8),
            status.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22), status.trailingAnchor.constraint(equalTo: spinner.leadingAnchor, constant: -10), status.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -13), status.heightAnchor.constraint(equalToConstant: 17),
            spinner.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -22), spinner.centerYAnchor.constraint(equalTo: status.centerYAnchor), spinner.widthAnchor.constraint(equalToConstant: 16), spinner.heightAnchor.constraint(equalToConstant: 16),
            emptyTitle.centerXAnchor.constraint(equalTo: view.centerXAnchor), emptyTitle.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: -16),
            emptyDetail.centerXAnchor.constraint(equalTo: view.centerXAnchor), emptyDetail.topAnchor.constraint(equalTo: emptyTitle.bottomAnchor, constant: 9)
        ])
        stickerPreview.wantsLayer = true
        stickerPreview.layer?.cornerRadius = 10
        stickerPreview.layer?.borderWidth = 1
        stickerPreview.layer?.shadowOpacity = 0.32
        stickerPreview.layer?.shadowRadius = 9
        stickerPreview.layer?.shadowOffset = CGSize(width: 0, height: -3)
        stickerPreview.imageScaling = .scaleProportionallyUpOrDown
        stickerPreview.isHidden = true
        stickerPreview.setAccessibilityLabel("表情放大预览")
        view.addSubview(stickerPreview)
        updateTab()
    }
    @objc private func scrollDidMove() { hideStickerPreview() }
    private func hideStickerPreview(from button: CardButton? = nil) {
        if let button = button, previewSource !== button { return }
        previewTask?.cancel()
        previewTask = nil
        previewDownload?.cancel()
        previewDownload = nil
        previewGeneration += 1
        previewSource = nil
        stickerPreview.animates = false
        stickerPreview.isHidden = true
        stickerPreview.image = nil
    }
    private func previewSticker(_ image: NSImage, sticker: Sticker, text: String?, from button: CardButton) {
        hideStickerPreview()
        previewSource = button
        let ticket = previewGeneration
        let task = DispatchWorkItem { [weak self, weak button] in
            guard let self = self, let button = button, button.isHovered,
                  self.previewGeneration == ticket, self.previewSource === button,
                  button.window === self.view.window else { return }
            let source = button.convert(button.bounds, to: self.view)
            let bounds = self.view.bounds.insetBy(dx: 10, dy: 10)
            let side: CGFloat = self.compactLayout ? 144 : 176
            let right = source.maxX + 8
            let left = source.minX - side - 8
            let x = right + side <= bounds.maxX ? right : max(bounds.minX, left)
            let y = min(max(source.midY - side / 2, bounds.minY), bounds.maxY - side)
            self.stickerPreview.frame = NSRect(x: x, y: y, width: side, height: side)
            self.view.effectiveAppearance.performAsCurrentDrawingAppearance {
                self.stickerPreview.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
                self.stickerPreview.layer?.borderColor = NSColor.separatorColor.cgColor
            }
            self.stickerPreview.image = image
            self.stickerPreview.isHidden = false
            self.loadAnimatedStickerPreview(sticker, text: text, ticket: ticket)
        }
        previewTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: task)
    }
    private func loadAnimatedStickerPreview(_ sticker: Sticker, text: String?, ticket: Int) {
        guard let url = URL(string: sticker.url) else { return }
        let complete: (Data?) -> Void = { [weak self] data in
            guard let data = data, let animation = Render.animatedPreview(data, sticker: sticker, text: text) else { return }
            DispatchQueue.main.async {
                guard let self = self, self.previewGeneration == ticket,
                      self.previewSource?.isHovered == true, !self.stickerPreview.isHidden else { return }
                self.stickerPreview.image = animation
                self.stickerPreview.animates = true
            }
        }
        if url.isFileURL {
            DispatchQueue.global(qos: .userInitiated).async {
                complete(try? Data(contentsOf: url, options: .mappedIfSafe))
            }
        } else if ["http", "https"].contains(url.scheme ?? "") {
            let task = copySession.dataTask(with: url) { data, response, error in
                guard error == nil, (response as? HTTPURLResponse)?.statusCode == 200 else { return }
                complete(data)
            }
            previewDownload = task
            task.resume()
        }
    }
    func open() {
        _ = view
        if let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.count <= 100 {
            if inputText != text { searchField.stringValue = text; searchField.currentEditor()?.string = text; performSearch(); return }
        }
        if result != nil { updateItems() }
        else if !searchField.stringValue.isEmpty { performSearch() }
        else if !RecentStickers.list().isEmpty { showRecent() }
    }
    func closed() {
        hideStickerPreview()
        generation += 1; debounce?.cancel(); debounce = nil; client.cancel(); images.clear(); result = nil
        requestedQuery = nil
        for item in collection.visibleItems() { (item as? StickerItem)?.button.image = nil }
        items = []; collection.reloadData()
        spinner.stopAnimation(nil)
    }
    func focusSearch() { view.window?.makeFirstResponder(searchField) }
    func loadQuery(_ query: String) {
        _ = view
        searchField.stringValue = query
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !RecentStickers.list().isEmpty {
            showRecent()
        } else {
            performSearch()
        }
    }
    func controlTextDidChange(_ obj: Notification) {
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.performSearch() }
        debounce = work; DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) { searchNow(); return true }
        return false
    }
    @objc private func searchNow() { debounce?.cancel(); performSearch() }
    @objc private func reconnectQQ() { client.reconnect(); requestedQuery = nil; performSearch() }
    @objc private func showAll() {
        tab = 0; updateTab()
        if result?.query == inputText.trimmingCharacters(in: .whitespacesAndNewlines) { updateItems() }
        else { performSearch() }
    }
    @objc private func showCompose() { tab = 1; requestedQuery = nil; generation += 1; debounce?.cancel(); client.cancel(); spinner.stopAnimation(nil); updateTab(); updateItems() }
    @objc private func showRecent() {
        tab = 2
        requestedQuery = nil; generation += 1; debounce?.cancel(); client.cancel(); spinner.stopAnimation(nil)
        updateTab(); updateItems()
    }
    private func updateTab() {
        allButton.contentTintColor = tab == 0 ? .labelColor : .secondaryLabelColor
        composeButton.contentTintColor = tab == 1 ? .labelColor : .secondaryLabelColor
        recentButton.contentTintColor = tab == 2 ? .labelColor : .secondaryLabelColor
        allLine.isHidden = tab != 0; composeLine.isHidden = tab != 1; recentLine.isHidden = tab != 2
    }
    private func performSearch(retryConnection: Bool = true) {
        hideStickerPreview()
        let query = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        if tab == 2 {
            guard !query.isEmpty else { updateItems(); return }
            tab = 0; updateTab()
        }
        if requestedQuery == query && tab == 0 { return }
        requestedQuery = nil
        generation += 1; let ticket = generation
        images.clear(); client.cancel()
        guard !query.isEmpty else {
            result = nil; items = []; collection.reloadData(); spinner.stopAnimation(nil)
            emptyTitle.stringValue = "搜一个表情吧"; emptyDetail.stringValue = "输入关键词，或复制文字后点击菜单栏图标"
            emptyTitle.isHidden = false; emptyDetail.isHidden = false; status.stringValue = "点击菜单栏图标，读取剪贴板关键词"; return
        }
        guard query.count <= 100 else { status.stringValue = "关键词最多 100 个字符"; return }
        if tab == 1 { spinner.stopAnimation(nil); updateItems(); return }
        requestedQuery = query
        status.stringValue = "正在搜索…"; spinner.startAnimation(nil)
        emptyTitle.isHidden = true; emptyDetail.isHidden = true
        client.search(query) { [weak self] response in
            guard let self = self, self.generation == ticket else { return }
            self.requestedQuery = nil
            self.spinner.stopAnimation(nil)
            switch response {
            case .success(let value): self.result = value; self.updateItems()
            case .failure(let error):
                if retryConnection {
                    self.client.reconnect()
                    self.performSearch(retryConnection: false)
                    return
                }
                self.items = []; self.collection.reloadData()
                self.emptyTitle.stringValue = "搜索暂时不可用"
                self.emptyDetail.stringValue = "稍后重试，或确认 QQ 已登录后点右上角重连"
                self.emptyTitle.isHidden = false; self.emptyDetail.isHidden = false
                self.status.stringValue = error.localizedDescription
                self.client.reconnect()
            }
        }
    }
    private func updateItems() {
        hideStickerPreview()
        images.clear()
        let query = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        if tab == 0 { items = result?.items ?? [] }
        else if tab == 2 { items = RecentStickers.list() }
        else {
            let remote = result?.query == query ? (result?.templates ?? []) : []
            let identifiers = Set(remote.map { $0.md5 })
            items = remote + bundledTemplates.filter { !identifiers.contains($0.md5) }
        }
        collection.reloadData()
        scroll.contentView.scroll(to: .zero)
        emptyTitle.isHidden = !items.isEmpty; emptyDetail.isHidden = !items.isEmpty
        if tab == 2 {
            emptyTitle.stringValue = "还没有最近表情"
            emptyDetail.stringValue = "复制过的表情会显示在这里"
            status.stringValue = items.isEmpty ? "最多保留 24 个表情" : "\(items.count) 个最近表情 · 点击复制"
            return
        }
        if items.isEmpty {
            emptyTitle.stringValue = tab == 0 ? "没有找到表情" : "这句话暂时没有合成模板"
            emptyDetail.stringValue = tab == 0 ? "换个关键词试试" : "试试更短的文字，比如“开心”或“娃哈哈”"
        }
        if tab == 1 { status.stringValue = "\(items.count) 个模板 · 本地合成，点击复制" }
        else if let result = result { status.stringValue = "“\(result.query)” · \(items.count) 个表情 · 点击复制表情" }
    }
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { items.count }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(withIdentifier: NSUserInterfaceItemIdentifier("Sticker"), for: indexPath) as! StickerItem
        let sticker = items[indexPath.item]
        let text = tab == 1 ? inputText.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let key = sticker.md5 + "|" + (text ?? "")
        cell.key = key
        cell.button.image = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
        let isRecent = tab == 2
        cell.button.setAccessibilityLabel((tab == 1 ? "合成模板 " : "表情 ") + String(indexPath.item + 1))
        cell.action = { [weak self] in
            self?.hideStickerPreview()
            self?.copy(sticker, text: text, isRecent: isRecent)
        }
        cell.button.hoverChanged = { [weak self, weak cell] hovering in
            guard !hovering, let button = cell?.button else { return }
            self?.hideStickerPreview(from: button)
        }
        images.load(sticker, text: text) { [weak self, weak cell] image in
            guard let cell = cell, cell.key == key, let image = image else { return }
            cell.button.image = image
            cell.button.hoverChanged = { [weak self, weak cell] hovering in
                guard let button = cell?.button else { return }
                if hovering { self?.previewSticker(image, sticker: sticker, text: text, from: button) }
                else { self?.hideStickerPreview(from: button) }
            }
            if cell.button.isHovered { self?.previewSticker(image, sticker: sticker, text: text, from: cell.button) }
        }
        return cell
    }
    private func copy(_ sticker: Sticker, text: String?, isRecent: Bool) {
        guard !copying else {
            status.stringValue = "正在复制上一张表情…"
            return
        }
        guard let url = URL(string: sticker.url), url.isFileURL || ["http", "https"].contains(url.scheme ?? "") else {
            status.stringValue = "表情地址无效，请重新搜索。"
            return
        }
        if let text = text, text.isEmpty { status.stringValue = "先输入想放在表情上的文字"; return }
        let afterCopy = didCopy
        copying = true; spinner.startAnimation(nil); status.stringValue = text == nil ? "正在缩小并复制表情…" : "正在合成并复制…"
        let finish: (Data?, Error?) -> Void = { data, error in
            var outcome: Result<URL, Error>
            do {
                if let error = error { throw error }
                guard let data = data, data.count < 20 * 1024 * 1024 else { throw AppError.message("图片暂时无法下载，请重新搜索。") }
                outcome = .success(isRecent ? url : try Render.save(data, sticker: sticker, text: text))
            } catch { outcome = .failure(error) }
            DispatchQueue.main.async {
                self.copying = false; self.spinner.stopAnimation(nil)
                do {
                    let file = try outcome.get()
                    let animated = try Render.copy(file)
                    try? RecentStickers.record(file)
                    self.status.stringValue = animated ? "已复制动图，可直接粘贴" : "已复制图片，可直接粘贴"
                    DispatchQueue.global(qos: .utility).async { Render.trimDiskCache() }
                    let clipboardVersion = NSPasteboard.general.changeCount
                    afterCopy?(clipboardVersion)
                } catch {
                    self.status.stringValue = "复制失败：" + error.localizedDescription
                    try? self.status.stringValue.write(to: Render.cache.appendingPathComponent("last-action.txt"), atomically: true, encoding: .utf8)
                }
            }
        }
        if url.isFileURL {
            DispatchQueue.global(qos: .userInitiated).async {
                do { finish(try Data(contentsOf: url), nil) } catch { finish(nil, error) }
            }
        } else {
            copySession.dataTask(with: url) { data, response, error in
                if let error = error { finish(nil, error) }
                else if (response as? HTTPURLResponse)?.statusCode == 200 { finish(data, nil) }
                else { finish(nil, AppError.message("图片暂时无法下载，请重新搜索。")) }
            }.resume()
        }
    }
}

final class FeishuContextMenu: NSObject {
    var search: ((String, NSPoint, PasteDestination?) -> Void)?
    private let selectionQueue = DispatchQueue(label: "stickerbox.selection", qos: .userInitiated)
    private var capturedDestination: PasteDestination?
    private var capturedText = ""
    private var captureReady = false
    private var pendingSearch = false
    private var captureGeneration = 0
    private var startedCapture: Int?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var permissionObserver: NSObjectProtocol?
    private var tappedApplication: NSRunningApplication?
    private var suppressUp = false
    private var menuOpen = false
    private var target: NSRunningApplication?
    private var point = NSPoint.zero
    private var click = CGPoint.zero
    private let replayTag: Int64 = 0x53544258
    var isRunning: Bool { tap != nil }
    var sourceApplication: NSRunningApplication? { target }

    func start() {
        install()
        guard permissionObserver == nil else { return }
        permissionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.install() }
    }
    func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        install()
    }
    private func install() {
        let trusted = AXIsProcessTrusted()
        let app = NSWorkspace.shared.runningApplications.first {
            ["com.electron.lark", "com.electron.feishu"].contains($0.bundleIdentifier ?? "") && !$0.isTerminated
        }
        if trusted, let app = app, tappedApplication?.processIdentifier == app.processIdentifier,
           let tap = tap, CFMachPortIsValid(tap), CGEvent.tapIsEnabled(tap: tap) { return }
        if let source = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap = tap { CFMachPortInvalidate(tap) }
        tap = nil; source = nil; tappedApplication = nil; suppressUp = false
        let diagnosticPath = NSTemporaryDirectory() + "stickerbox-menu-status.txt"
        guard trusted, let app = app else {
            try? "accessibility=\(trusted) feishuRunning=\(app != nil) eventTap=false\n".write(toFile: diagnosticPath, atomically: true, encoding: .utf8)
            return
        }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context = context else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<FeishuContextMenu>.fromOpaque(context).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                owner.suppressUp = false
                if let tap = owner.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            if event.getIntegerValueField(.eventSourceUserData) == owner.replayTag { return Unmanaged.passUnretained(event) }
            if type == .rightMouseUp, owner.suppressUp {
                owner.suppressUp = false
                let ticket = owner.captureGeneration
                DispatchQueue.main.async {
                    guard ticket == owner.captureGeneration else { return }
                    owner.captureSelectionAndShowMenu()
                }
                return nil
            }
            guard type == .rightMouseDown, !owner.menuOpen,
                  let app = owner.tappedApplication else {
                return Unmanaged.passUnretained(event)
            }
            let point = NSPoint(x: event.location.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - event.location.y)
            owner.captureGeneration += 1
            owner.suppressUp = true
            owner.target = app; owner.click = event.location; owner.point = point
            let ticket = owner.captureGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                guard ticket == owner.captureGeneration else { return }
                owner.captureSelectionAndShowMenu()
            }
            return nil
        }
        let mask = CGEventMask((1 << CGEventType.rightMouseDown.rawValue) | (1 << CGEventType.rightMouseUp.rawValue))
        tap = CGEvent.tapCreateForPid(pid: app.processIdentifier, place: .headInsertEventTap, options: .defaultTap,
                                     eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque())
        try? "accessibility=true feishuPID=\(app.processIdentifier) eventTap=\(tap != nil)\n".write(toFile: diagnosticPath, atomically: true, encoding: .utf8)
        if let tap = tap {
            tappedApplication = app
            source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }
    private func captureSelectionAndShowMenu() {
        guard startedCapture != captureGeneration else { return }
        startedCapture = captureGeneration
        let ticket = captureGeneration, location = click, anchor = point
        let application = target
        capturedDestination = nil; capturedText = ""; captureReady = false; pendingSearch = false
        // Resolve the clicked editor before replacing the native menu; never use focus as a hit-test fallback.
        selectionQueue.async {
            let started = CFAbsoluteTimeGetCurrent()
            let destination = PasteDestination(application, screenPoint: location, requireClickedEditor: true)
            let selected = destination?.editor.flatMap { PasteDestination.attribute($0, kAXSelectedTextAttribute) as? String } ?? ""
            let captureMillis = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
            DispatchQueue.main.async {
                guard ticket == self.captureGeneration,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == application?.processIdentifier else { return }
                let diagnostic = "capture_ms=\(captureMillis) editor=\(destination?.editor != nil) selected=\(selected.count) time=\(Date().timeIntervalSince1970)"
                try? diagnostic.write(to: Render.cache.appendingPathComponent("last-context.txt"), atomically: true, encoding: .utf8)
                guard destination?.editor != nil else {
                    self.replayRightClick(at: location, in: application)
                    return
                }
                self.capturedDestination = destination
                self.capturedText = selected.trimmingCharacters(in: .whitespacesAndNewlines)
                self.captureReady = true
                self.point = anchor
                self.showMenu()
                if self.pendingSearch { self.pendingSearch = false; self.searchText() }
            }
        }
    }
    private func showMenu() {
        guard !menuOpen else { return }
        menuOpen = true
        let menu = NSMenu()
        for (title, action) in [("复制", #selector(copyText)), ("剪切", #selector(cutText)), ("粘贴", #selector(pasteText))] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: ""); item.target = self
        }
        menu.addItem(.separator())
        let searchItem = menu.addItem(withTitle: "表情搜索", action: #selector(searchText), keyEquivalent: "")
        searchItem.target = self
        menu.addItem(.separator())
        let original = menu.addItem(withTitle: "飞书原右键菜单", action: #selector(originalMenu), keyEquivalent: "")
        original.target = self
        menu.popUp(positioning: nil, at: point, in: nil)
        menuOpen = false
    }
    private func sendCommand(_ key: CGKeyCode, completion: (() -> Void)? = nil) {
        guard let app = target, !app.isTerminated else { return }
        app.activate(options: [.activateIgnoringOtherApps])
        let delay = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier ? 0.02 : 0.12
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return }
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
                event?.flags = .maskCommand
                event?.postToPid(app.processIdentifier)
            }
            completion?()
        }
    }
    @objc private func copyText() { sendCommand(8) }
    @objc private func cutText() { sendCommand(7) }
    @objc private func pasteText() { sendCommand(9) }
    @objc private func originalMenu() {
        replayRightClick(at: click, in: target)
    }
    private func replayRightClick(at location: CGPoint, in application: NSRunningApplication?) {
        guard let application = application else { return }
        DispatchQueue.main.async {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier else { return }
            for type in [CGEventType.rightMouseDown, .rightMouseUp] {
                let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: location, mouseButton: .right)
                event?.setIntegerValueField(.eventSourceUserData, value: self.replayTag)
                event?.postToPid(application.processIdentifier)
            }
        }
    }
    @objc private func searchText() {
        guard captureReady else { pendingSearch = true; return }
        let anchor = point
        if !capturedText.isEmpty, capturedText.count <= 100 {
            search?(capturedText, anchor, capturedDestination)
            return
        }
        // AX is the fast path. Legacy Copy fallback snapshots only original clipboard formats,
        // avoiding lazily generated TIFF/PNG conversions of an existing GIF.
        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let snapshot = NSPasteboardItem()
            let hasFile = item.types.contains(.fileURL)
            for type in item.types {
                if hasFile && (type == .tiff || type.rawValue.hasPrefix("dyn.") || type.rawValue.hasPrefix("CorePasteboardFlavorType")) { continue }
                if let data = item.data(forType: type) { snapshot.setData(data, forType: type) }
            }
            return snapshot
        }
        let before = board.changeCount
        let ticket = captureGeneration
        sendCommand(8) { self.waitForCopy(previous: before, saved: saved, anchor: anchor, attempts: 10, ticket: ticket) }
    }
    private func waitForCopy(previous: Int, saved: [NSPasteboardItem], anchor: NSPoint, attempts: Int, ticket: Int) {
        let board = NSPasteboard.general
        if board.changeCount != previous {
            let copiedVersion = board.changeCount
            let text = board.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if board.changeCount == copiedVersion {
                board.clearContents()
                if !saved.isEmpty { board.writeObjects(saved) }
            }
            // Empty / oversized selections open an editable search field without sending a query.
            if ticket == captureGeneration { search?(text.count <= 100 ? text : "", anchor, capturedDestination) }
        } else if attempts > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                self.waitForCopy(previous: previous, saved: saved, anchor: anchor, attempts: attempts - 1, ticket: ticket)
            }
        } else if ticket == captureGeneration { search?("", anchor, capturedDestination) }
    }
}

struct ComposerState: Equatable {
    let text: String
    let selectedText: String
    let images: Int
    let complete: Bool
    var imageReferences: [String] = []
    static func imagePath(_ reference: String) -> String? {
        if let url = URL(string: reference), url.isFileURL { return url.standardizedFileURL.path }
        guard let components = URLComponents(string: reference),
              let path = components.queryItems?.first(where: { $0.name == "path" })?.value else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }
    func containsImage(at file: URL) -> Bool {
        containsOnlyInsertedImage && imageReferences.contains { Self.imagePath($0) == file.standardizedFileURL.path }
    }
    static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{200b}", with: "").replacingOccurrences(of: "\u{fffc}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var mayReplace: Bool { complete && images == 0 && (text.isEmpty || (!selectedText.isEmpty && selectedText == text)) }
    var containsOnlyInsertedImage: Bool { complete && text.isEmpty && images == 1 }
    static func resourceReference(_ node: AXUIElement) -> String? {
        let labels = [kAXURLAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXTitleAttribute].compactMap { name -> String? in
            let value = PasteDestination.attribute(node, name)
            if let url = value as? URL { return url.absoluteString }
            return value as? String
        }
        return labels.first { $0.contains("/image?") || $0.hasPrefix("file:") || $0.hasPrefix("blob:") || $0.hasPrefix("data:image/") || $0.hasPrefix("https:") }
    }
    static func read(_ editor: AXUIElement) -> ComposerState {
        guard let raw = PasteDestination.attribute(editor, kAXValueAttribute) as? String else {
            return ComposerState(text: "", selectedText: "", images: 0, complete: false)
        }
        var nodes = [editor], index = 0, images = 0, complete = true
        var references: [String] = []
        while index < nodes.count && index < 80 {
            let node = nodes[index]; index += 1
            let role = PasteDestination.attribute(node, kAXRoleAttribute) as? String
            if role == kAXImageRole {
                if let reference = Self.resourceReference(node) {
                    images += 1; references.append(reference)
                } else {
                    // Ignore a decorative sibling only when its actual image is identifiable.
                    let parent = PasteDestination.element(node, kAXParentAttribute)
                    let siblings = parent.flatMap { PasteDestination.attribute($0, kAXChildrenAttribute) as? [AXUIElement] } ?? []
                    let hasImageSibling = siblings.prefix(12).contains { sibling in
                        !CFEqual(sibling, node) && PasteDestination.attribute(sibling, kAXRoleAttribute) as? String == kAXImageRole && Self.resourceReference(sibling) != nil
                    }
                    if !hasImageSibling { complete = false }
                }
            }
            var children: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &children)
            if error == .success, let children = children as? [AXUIElement] {
                if nodes.count + children.count > 80 { complete = false }
                nodes.append(contentsOf: children.prefix(max(0, 80 - nodes.count)))
            } else if error != .success && error != .attributeUnsupported && error != .noValue { complete = false }
        }
        return ComposerState(text: normalized(raw), selectedText: normalized(PasteDestination.attribute(editor, kAXSelectedTextAttribute) as? String ?? ""), images: images, complete: complete, imageReferences: references)
    }
}

struct PasteDestination {
    let application: NSRunningApplication
    let window: AXUIElement?
    let editor: AXUIElement?
    let selectedRange: AXValue?
    let originalText: String?
    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
    static func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    static func isEditor(_ element: AXUIElement) -> Bool {
        let role = attribute(element, kAXRoleAttribute) as? String
        return role == kAXTextAreaRole || role == kAXTextFieldRole || (attribute(element, "AXEditable") as? Bool == true)
    }
    static func isComposer(_ element: AXUIElement) -> Bool {
        let role = attribute(element, kAXRoleAttribute) as? String
        return role == kAXTextAreaRole || (role == kAXTextFieldRole && attribute(element, "AXMultiline") as? Bool == true)
    }
    static func chatComposer(in window: AXUIElement, windowFrame: CGRect) -> AXUIElement? {
        let deadline = CFAbsoluteTimeGetCurrent() + 0.20
        var pending = [window]
        var visited = 0
        var match: AXUIElement?
        while let node = pending.popLast(), visited < 350, CFAbsoluteTimeGetCurrent() < deadline {
            visited += 1
            let role = attribute(node, kAXRoleAttribute) as? String
            if role == kAXTextAreaRole || role == kAXTextFieldRole {
                guard isComposer(node), let frame = frame(of: node), frame.width >= 180,
                      frame.maxY >= windowFrame.maxY - 210, windowFrame.intersects(frame) else { continue }
                let label = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
                    .compactMap { attribute(node, $0) as? String }.joined(separator: " ")
                if label.contains("发送给") || label.contains("Send to") { return node }
                if match != nil { return nil }
                match = node
                continue
            }
            if role == kAXButtonRole || role == kAXImageRole || role == kAXStaticTextRole { continue }
            if let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                pending.append(contentsOf: children.suffix(max(0, 350 - pending.count)))
            }
        }
        return match
    }
    static func containsComposerPoint(_ element: AXUIElement, _ point: CGPoint) -> Bool {
        frame(of: element)?.contains(point) == true
    }
    static func frame(of element: AXUIElement) -> CGRect? {
        guard let position = attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = attribute(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
              dimensions.width > 0, dimensions.height > 0 else { return nil }
        return CGRect(origin: origin, size: dimensions)
    }
    static func focusedEditor(_ root: AXUIElement, expected: AXUIElement?) -> AXUIElement? {
        if let focused = element(root, kAXFocusedUIElementAttribute), isEditor(focused) { return focused }
        if let expected = expected, attribute(expected, kAXFocusedAttribute) as? Bool == true { return expected }
        return nil
    }
    init?(_ application: NSRunningApplication?, screenPoint: CGPoint? = nil, requireClickedEditor: Bool = false,
          composer: AXUIElement? = nil) {
        guard let application = application,
              ["com.electron.lark", "com.electron.feishu"].contains(application.bundleIdentifier ?? "") else { return nil }
        self.application = application
        let root = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        let focused = Self.element(root, kAXFocusedUIElementAttribute)
        var found = composer
        if found == nil, !requireClickedEditor, let focused = focused, Self.isEditor(focused) { found = focused }
        if found == nil, let location = screenPoint {
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(root, Float(location.x), Float(location.y), &hit) == .success {
                for _ in 0..<14 {
                    guard let node = hit else { break }
                    // Chat composers are multiline text areas. Do not intercept search fields.
                    if requireClickedEditor ? Self.isComposer(node) : Self.isEditor(node) {
                        found = node; break
                    }
                    hit = Self.element(node, kAXParentAttribute)
                }
            }
        }
        // Electron may hit-test to the web document instead of the composer.
        // Recover only a multiline editor whose actual screen bounds contain the click.
        // Never accept a focused editor elsewhere in the window.
        if requireClickedEditor, found == nil, let location = screenPoint {
            if let focused = focused, Self.isComposer(focused), Self.containsComposerPoint(focused, location) {
                found = focused
            } else if let focusedWindow = Self.element(root, kAXFocusedWindowAttribute) {
                let deadline = CFAbsoluteTimeGetCurrent() + 0.45
                var pending = [focusedWindow], visited = 0
                var candidates: [AXUIElement] = []
                while !pending.isEmpty, visited < 400, CFAbsoluteTimeGetCurrent() < deadline {
                    let current = pending.removeLast()
                    visited += 1
                    let role = Self.attribute(current, kAXRoleAttribute) as? String
                    if Self.isComposer(current) {
                        if Self.containsComposerPoint(current, location) { candidates.append(current) }
                        continue
                    }
                    if role == kAXButtonRole || role == kAXImageRole || role == kAXStaticTextRole { continue }
                    if let children = Self.attribute(current, kAXChildrenAttribute) as? [AXUIElement] {
                        let capacity = max(0, 400 - visited - pending.count)
                        pending.append(contentsOf: children.suffix(capacity))
                    }
                }
                if candidates.count == 1 { found = candidates[0] }
            }
        }
        if requireClickedEditor, found == nil { return nil }
        if found == nil, screenPoint != nil, let focused = focused {
            let deadline = CFAbsoluteTimeGetCurrent() + 0.2
            var pending = [focused], visited = 0
            while let current = pending.popLast(), visited < 40, CFAbsoluteTimeGetCurrent() < deadline {
                visited += 1
                if Self.isEditor(current) { found = current; break }
                let role = Self.attribute(current, kAXRoleAttribute) as? String
                if role == kAXButtonRole || role == kAXImageRole || role == kAXStaticTextRole { continue }
                if let children = Self.attribute(current, kAXChildrenAttribute) as? [AXUIElement] {
                    pending.append(contentsOf: children.suffix(max(0, 40 - pending.count)))
                }
            }
        }
        // Electron can expose the document as focused while its composer is a
        // descendant of the window. Resolve only an unambiguous text area in
        // that window; toolbar search fields must never become paste targets.
        if found == nil, let focusedWindow = Self.element(root, kAXFocusedWindowAttribute) {
            let deadline = CFAbsoluteTimeGetCurrent() + 0.6
            var pending = [focusedWindow], visited = 0
            var candidates: [AXUIElement] = []
            while !pending.isEmpty, visited < 300, CFAbsoluteTimeGetCurrent() < deadline {
                let current = pending.removeFirst()
                visited += 1
                let role = Self.attribute(current, kAXRoleAttribute) as? String
                if role == kAXTextAreaRole {
                    candidates.append(current)
                    continue
                }
                if role == kAXButtonRole || role == kAXImageRole || role == kAXStaticTextRole { continue }
                if let children = Self.attribute(current, kAXChildrenAttribute) as? [AXUIElement] {
                    pending.append(contentsOf: children.prefix(max(0, 300 - visited - pending.count)))
                }
            }
            // A partial traversal cannot establish that the composer is unique.
            if pending.isEmpty, candidates.count == 1 { found = candidates[0] }
        }
        // Keep the captured editor and window together; an AX document is never a paste target.
        editor = found
        originalText = found.flatMap { Self.attribute($0, kAXValueAttribute) as? String }.map { ComposerState.normalized($0) }
        if let value = found.flatMap({ Self.attribute($0, kAXSelectedTextRangeAttribute) }), CFGetTypeID(value) == AXValueGetTypeID() {
            selectedRange = (value as! AXValue)
        } else { selectedRange = nil }
        var enclosing = found
        var foundWindow: AXUIElement?
        for _ in 0..<10 {
            guard let node = enclosing else { break }
            if Self.attribute(node, kAXRoleAttribute) as? String == kAXWindowRole { foundWindow = node; break }
            enclosing = Self.element(node, kAXParentAttribute)
        }
        window = foundWindow ?? Self.element(root, kAXFocusedWindowAttribute)
    }

}

final class FeishuShortcutServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "stickerbox.feishu-shortcut")

    init?(open: @escaping () -> Void) {
        guard let resource = Bundle.main.url(forResource: "feishu-shortcut-key", withExtension: "txt"),
              let key = try? String(contentsOf: resource, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              key.count == 64, let port = NWEndpoint.Port(rawValue: 47231) else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        self.listener = listener
        let queue = self.queue
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 2) { connection.cancel() }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let header = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let authorized = header.hasPrefix("POST /open/\(key) HTTP/1.1\r\n")
                if authorized { DispatchQueue.main.async(execute: open) }
                let status = authorized ? "204 No Content" : "404 Not Found"
                let response = Data("HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
    }

    deinit { listener?.cancel() }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover?
    private var panel: PanelController?
    private var previewWindow: NSWindow?
    private var selectionWindow: NSPanel?
    private var selectionController: PanelController?
    private let feishuMenu = FeishuContextMenu()
    private var feishuShortcutServer: FeishuShortcutServer?
    private var autoSendEnabled: Bool { UserDefaults.standard.bool(forKey: "autoSendSelectedSticker") }
    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["autoSendSelectedSticker": true])
        NSApp.setActivationPolicy(.accessory)
        feishuMenu.search = { [weak self] text, point, destination in
            guard let self = self else { return }
            self.showSelection(text, at: point, source: self.feishuMenu.sourceApplication, captured: destination)
        }
        feishuMenu.start()
        feishuShortcutServer = FeishuShortcutServer { [weak self] in
            guard let self = self, let feishu = NSWorkspace.shared.runningApplications.first(where: {
                ["com.electron.lark", "com.electron.feishu"].contains($0.bundleIdentifier ?? "")
            }) else { return }
            self.openFeishuShortcut(feishu, attempts: 3)
        }
        if CommandLine.arguments.contains("--enable-feishu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.feishuMenu.requestPermission() }
        }
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "face.smiling", accessibilityDescription: "表情匣")
            button.toolTip = "表情匣：读取剪贴板并搜索表情"
            button.target = self; button.action = #selector(toggle)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("表情匣")
        }
        if CommandLine.arguments.contains("--preview") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let controller = PanelController()
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 624, height: 560), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
                window.title = "表情匣"
                window.contentViewController = controller
                let accessory = NSTitlebarAccessoryViewController()
                accessory.layoutAttribute = .right
                let testButton = NSButton(title: "菜单弹窗", target: self, action: #selector(self.previewClipboard))
                testButton.frame = NSRect(x: 0, y: 0, width: 88, height: 26)
                accessory.view = testButton
                window.addTitlebarAccessoryViewController(accessory)
                window.center(); window.makeKeyAndOrderFront(nil)
                self.previewWindow = window
                NSApp.activate(ignoringOtherApps: true)
                controller.loadQuery("娃哈哈")
            }
        } else if CommandLine.arguments.contains("--show") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.show() } }
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        guard urls.contains(where: { $0.scheme == "stickerbox" && $0.host == "feishu" && $0.path == "/search" }) else { return }
        let apps = NSWorkspace.shared.runningApplications
        guard let feishu = apps.first(where: { ["com.electron.lark", "com.electron.feishu"].contains($0.bundleIdentifier ?? "") }) else { return }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if front == ProcessInfo.processInfo.processIdentifier {
            feishu.activate(options: [.activateIgnoringOtherApps])
        }
        openFeishuShortcut(feishu, attempts: 6)
    }
    private func openFeishuShortcut(_ feishu: NSRunningApplication, attempts: Int) {
        guard !feishu.isTerminated else { return }
        let root = AXUIElementCreateApplication(feishu.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.12)
        var composer = PasteDestination.focusedEditor(root, expected: nil).flatMap {
            PasteDestination.isComposer($0) ? $0 : nil
        }
        let window = PasteDestination.element(root, kAXFocusedWindowAttribute)
            ?? PasteDestination.element(root, kAXMainWindowAttribute)
        let windowFrame = window.flatMap { PasteDestination.frame(of: $0) } ?? visibleFeishuFrame(feishu)
        if composer == nil, let window = window, let frame = windowFrame {
            composer = PasteDestination.chatComposer(in: window, windowFrame: frame)
        }
        if composer == nil, attempts > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
                self?.openFeishuShortcut(feishu, attempts: attempts - 1)
            }
            return
        }
        let candidate = composer.flatMap { PasteDestination(feishu, composer: $0) } ?? PasteDestination(feishu)
        let destination = candidate.flatMap { target in
            target.editor.map { PasteDestination.isComposer($0) } == true ? target : nil
        }
        let text = (composer.flatMap { PasteDestination.attribute($0, kAXSelectedTextAttribute) as? String } ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let point = feishuToolbarAnchor(composer: composer, windowFrame: windowFrame) else { return }
        showSelection(text.count <= 100 ? text : "", at: point, source: nil, captured: destination, aboveToolbar: true)
    }
    private func visibleFeishuFrame(_ app: NSRunningApplication) -> CGRect? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.compactMap { window -> CGRect? in
            guard window[kCGWindowOwnerPID as String] as? Int32 == app.processIdentifier,
                  window[kCGWindowLayer as String] as? Int == 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.width >= 350, frame.height >= 300 else { return nil }
            return frame
        }.max { $0.width * $0.height < $1.width * $1.height }
    }
    private func feishuToolbarAnchor(composer: AXUIElement?, windowFrame: CGRect?) -> NSPoint? {
        guard let primaryScreen = NSScreen.screens.first else { return nil }
        if let composer = composer, let editorFrame = PasteDestination.frame(of: composer) {
            var branch = composer
            for _ in 0..<5 {
                guard let parent = PasteDestination.element(branch, kAXParentAttribute) else { break }
                let children = PasteDestination.attribute(parent, kAXChildrenAttribute) as? [AXUIElement] ?? []
                var pending = Array(children.suffix(30).filter { !CFEqual($0, branch) })
                var visited = 0
                while let node = pending.popLast(), visited < 45 {
                    visited += 1
                    if PasteDestination.attribute(node, kAXRoleAttribute) as? String == kAXButtonRole,
                       PasteDestination.attribute(node, kAXDescriptionAttribute) as? String == "打开表情匣",
                       let frame = PasteDestination.frame(of: node),
                       abs(frame.midY - editorFrame.maxY) < 72 {
                        return NSPoint(x: frame.midX, y: primaryScreen.frame.maxY - frame.midY)
                    }
                    let descendants = PasteDestination.attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
                    pending.append(contentsOf: descendants.suffix(max(0, 45 - pending.count)))
                }
                branch = parent
            }
            let y = windowFrame.map { min(editorFrame.maxY + 12, $0.maxY - 15) } ?? editorFrame.maxY
            let x = windowFrame.map { min(editorFrame.maxX + 36, $0.maxX - 180) } ?? editorFrame.maxX
            return NSPoint(x: x, y: primaryScreen.frame.maxY - y)
        }
        guard let frame = windowFrame else { return nil }
        return NSPoint(x: frame.maxX - 240, y: primaryScreen.frame.maxY - frame.maxY + 48)
    }
    @objc private func toggle() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: "打开表情匣", action: #selector(showMenu), keyEquivalent: "")
            menu.addItem(withTitle: "打开 QQ 调试副本", action: #selector(openQQ), keyEquivalent: "")
            menu.addItem(withTitle: feishuMenu.isRunning ? "飞书右键菜单已启用" : "启用飞书右键菜单…", action: #selector(enableFeishuMenu), keyEquivalent: "")
            let autoSend = menu.addItem(withTitle: "选择表情后自动发送（Enter）", action: #selector(toggleAutoSend), keyEquivalent: "")
            autoSend.state = autoSendEnabled ? .on : .off
            menu.addItem(NSMenuItem.separator())
            menu.addItem(withTitle: "退出表情匣", action: #selector(quit), keyEquivalent: "q")
            menu.items.forEach { $0.target = self }
            statusItem.popUpMenu(menu)
        } else if popover?.isShown == true { popover?.performClose(nil) }
        else { show() }
    }
    @objc private func toggleAutoSend() {
        UserDefaults.standard.set(!autoSendEnabled, forKey: "autoSendSelectedSticker")
        pasteGeneration += 1
        pasteStatus(autoSendEnabled ? "选择表情后自动发送（Enter）已开启" : "自动发送已关闭，点击后复制并粘贴")
    }
    @objc private func enableFeishuMenu() { feishuMenu.requestPermission() }
    @objc private func showMenu() { show() }
    @objc private func previewClipboard() {
        if let controller = previewWindow?.contentViewController as? PanelController {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(controller.inputText, forType: .string)
        }
        show()
    }
    @objc private func openQQ() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/StickerBox/QQ-debug.app")
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    }
    @objc func searchEmoji(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let raw = pasteboard.string(forType: .string) else {
            error.pointee = "请先选中文字。"; return
        }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 100 else {
            error.pointee = "请选择 1 到 100 字的搜索关键词。"; return
        }
        let point = NSEvent.mouseLocation
        let source = NSWorkspace.shared.frontmostApplication
        DispatchQueue.main.async { [weak self] in self?.showSelection(text, at: point, source: source) }
    }
    private var pasteGeneration = 0
    private func pasteStatus(_ message: String) {
        statusItem.button?.toolTip = "表情匣：" + message
        try? message.write(to: Render.cache.appendingPathComponent("last-action.txt"), atomically: true, encoding: .utf8)
    }
    private func finishCopy(to destination: PasteDestination?, clipboardVersion: Int) {
        pasteGeneration += 1
        let ticket = pasteGeneration
        let front = NSWorkspace.shared.frontmostApplication
        let mayReturn = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier || front?.processIdentifier == destination?.application.processIdentifier
        // Render.copy has already written the original image, PNG and file URL.
        // Returning to the chat never clears or restores that clipboard.
        closeSelection(); popover?.performClose(nil)
        pasteStatus("表情已复制，可手动粘贴")
        guard mayReturn else { pasteStatus("表情已复制，前台应用已改变，未自动粘贴"); return }
        guard AXIsProcessTrusted() else { pasteStatus("表情已复制，辅助功能权限未生效，未自动粘贴"); return }
        guard let destination = destination, destination.editor != nil,
              !destination.application.isTerminated else { pasteStatus("表情已复制，未定位到原输入框，请手动粘贴"); return }
        destination.application.activate(options: [.activateIgnoringOtherApps])
        restoreAndPaste(destination, clipboardVersion: clipboardVersion, ticket: ticket, attempts: 24, restored: false, stable: 0)
    }
    private func restoreAndPaste(_ destination: PasteDestination, clipboardVersion: Int, ticket: Int,
                                 attempts: Int, restored: Bool, stable: Int) {
        guard ticket == pasteGeneration, NSPasteboard.general.changeCount == clipboardVersion,
              !destination.application.isTerminated else { return }
        guard attempts > 0 else { pasteStatus("表情已复制，输入框未就绪，请手动粘贴"); return }
        let app = destination.application
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.1)
        let active = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        let currentWindow = active
            ? (PasteDestination.element(root, kAXFocusedWindowAttribute) ?? PasteDestination.element(root, kAXMainWindowAttribute))
            : nil
        let sameWindow = destination.window.map { expected in currentWindow.map { CFEqual(expected, $0) } ?? false } ?? true
        var focused = active ? PasteDestination.focusedEditor(root, expected: destination.editor) : nil
        if active && sameWindow && !restored, let editor = destination.editor,
           focused.map({ CFEqual($0, editor) }) != true {
            AXUIElementSetAttributeValue(root, kAXFocusedUIElementAttribute as CFString, editor)
            AXUIElementSetAttributeValue(editor, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            focused = PasteDestination.focusedEditor(root, expected: editor)
        }
        let didRestore = active && sameWindow && destination.editor.map { editor in
            focused.map { CFEqual($0, editor) } == true
        } == true
        let ready = focused.map { current in
            PasteDestination.isEditor(current) && (destination.editor.map { CFEqual($0, current) } ?? true)
        } ?? false
        let nextStable = active && sameWindow && ready ? stable + 1 : 0
        if nextStable >= 2 {
            if let editor = focused, let range = destination.selectedRange,
               let original = destination.originalText,
               let current = PasteDestination.attribute(editor, kAXValueAttribute) as? String,
               ComposerState.normalized(current) == original {
                // Opening the search window can collapse Chromium's text selection.
                // Restore it only while the original editor content is unchanged.
                AXUIElementSetAttributeValue(editor, kAXSelectedTextRangeAttribute as CFString, range)
            }
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: down)
                event?.flags = .maskCommand
                event?.postToPid(app.processIdentifier)
            }
            pasteStatus("表情已复制，已向飞书输入框执行粘贴")
            if autoSendEnabled, let editor = focused {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.confirmImageAndSend(destination, editor: editor, clipboardVersion: clipboardVersion,
                                              ticket: ticket, attempts: 24, previous: nil, stable: 0)
                }
            }
            return
        }
        // Short bounded wait only after a click; no background polling or repeated pastes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.restoreAndPaste(destination, clipboardVersion: clipboardVersion, ticket: ticket,
                                  attempts: attempts - 1, restored: didRestore, stable: nextStable)
        }
    }
    private func confirmImageAndSend(_ destination: PasteDestination, editor: AXUIElement, clipboardVersion: Int,
                                     ticket: Int, attempts: Int, previous: ComposerState?, stable: Int) {
        guard autoSendEnabled, ticket == pasteGeneration, NSPasteboard.general.changeCount == clipboardVersion,
              !destination.application.isTerminated else { return }
        let root = AXUIElementCreateApplication(destination.application.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.1)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == destination.application.processIdentifier,
              let focused = PasteDestination.focusedEditor(root, expected: editor), CFEqual(focused, editor),
              let expectedWindow = destination.window,
              let currentWindow = PasteDestination.element(root, kAXFocusedWindowAttribute), CFEqual(expectedWindow, currentWindow) else {
            pasteStatus("表情已复制，聊天焦点已改变，请手动发送"); return
        }
        let state = ComposerState.read(editor)
        let copiedFile = NSPasteboard.general.string(forType: .fileURL).flatMap { URL(string: $0) }
        let matchesCopiedImage = copiedFile.map { state.containsImage(at: $0) } ?? false
        let nextStable = matchesCopiedImage && state == previous ? stable + 1 : 0
        if nextStable >= 2 {
            // Explicit user-selected shortcut: trigger exactly once after the image-only check.
            guard ComposerState.read(editor) == state, ticket == pasteGeneration,
                  NSPasteboard.general.changeCount == clipboardVersion, autoSendEnabled,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == destination.application.processIdentifier else { return }
            pasteGeneration += 1
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: down)
                event?.flags = []
                event?.postToPid(destination.application.processIdentifier)
            }
            pasteStatus("表情已复制，已执行一次 Enter 发送")
            return
        }

        if state.images > 1 || (!state.text.isEmpty && state.images > 0) {
            pasteStatus("表情已复制，输入框有其他内容，请手动发送"); return
        }
        guard attempts > 0 else {
            let diagnostic = "表情已复制，未确认本次图片，请手动发送（文字\(state.text.count)字，图片\(state.images)，可读取\(state.complete)）"
            pasteStatus(diagnostic); return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.confirmImageAndSend(destination, editor: editor, clipboardVersion: clipboardVersion,
                                      ticket: ticket, attempts: attempts - 1, previous: state, stable: nextStable)
        }
    }
    private func closeSelection() {
        selectionWindow?.delegate = nil
        selectionWindow?.orderOut(nil)
        selectionController?.closed()
        selectionWindow?.contentViewController = nil
        selectionController = nil; selectionWindow = nil
    }
    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === selectionWindow else { return }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self = self, let window = window, window === self.selectionWindow, !window.isKeyWindow,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            self.closeSelection()
        }
    }
    private func showSelection(_ text: String, at point: NSPoint, source: NSRunningApplication?,
                               captured: PasteDestination? = nil, aboveToolbar: Bool = false) {
        let destination = captured ?? PasteDestination(source)
        popover?.performClose(nil)
        if let controller = selectionController, controller.compactLayout != aboveToolbar { closeSelection() }
        if selectionWindow == nil {
            let controller = PanelController()
            controller.compactLayout = aboveToolbar
            let size = aboveToolbar ? PanelController.toolbarSize : PanelController.standardSize
            let window = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                                 styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "表情匣"; window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true; window.isMovableByWindowBackground = true
            window.level = .popUpMenu; window.delegate = self
            window.contentViewController = controller
            selectionWindow = window; selectionController = controller
        }
        selectionController?.didCopy = { [weak self] version in self?.finishCopy(to: destination, clipboardVersion: version) }
        guard let window = selectionWindow else { return }
        let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main
        let bounds = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 8, dy: 8)
        let size = window.frame.size
        let preferredX = aboveToolbar ? point.x - size.width / 2 - 32 : point.x + 8
        let belowY = point.y - size.height - 8
        let aboveY = point.y + 27
        let preferredY = aboveToolbar && (aboveY + size.height <= bounds.maxY || belowY < bounds.minY) ? aboveY : belowY
        let x = min(max(preferredX, bounds.minX), max(bounds.minX, bounds.maxX - size.width))
        let y = min(max(preferredY, bounds.minY), max(bounds.minY, bounds.maxY - size.height))
        window.setFrameOrigin(NSPoint(x: x, y: y))
        if aboveToolbar {
            let layout = "anchor=\(Int(point.x)),\(Int(point.y)) frame=\(Int(x)),\(Int(y)),\(Int(size.width)),\(Int(size.height))"
            try? layout.write(to: Render.cache.appendingPathComponent("last-toolbar-layout.txt"), atomically: true, encoding: .utf8)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        selectionController?.loadQuery(text); selectionController?.focusSearch()
    }
    private func show() {
        let source = NSWorkspace.shared.frontmostApplication
        let destination = PasteDestination(source)
        closeSelection()
        guard let button = statusItem.button else { return }
        if panel == nil {
            let controller = PanelController(); controller.didCopy = { [weak self] version in
                self?.finishCopy(to: destination, clipboardVersion: version)
                self?.statusItem.button?.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "已复制")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self?.statusItem.button?.image = NSImage(systemSymbolName: "face.smiling", accessibilityDescription: "表情匣") }
            }
            let popup = NSPopover(); popup.behavior = .transient; popup.animates = false; popup.delegate = self; popup.contentViewController = controller; popup.contentSize = NSSize(width: 624, height: 560)
            panel = controller; popover = popup
        }
        panel?.didCopy = { [weak self] version in self?.finishCopy(to: destination, clipboardVersion: version) }
        NSApp.activate(ignoringOtherApps: true)
        popover?.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        panel?.open(); panel?.focusSearch()
        if CommandLine.arguments.contains("--preview") { fputs("POPOVER_VISIBLE \(popover?.isShown == true) STATUS_VISIBLE \(statusItem.isVisible)\n", stderr) }
    }
    func popoverDidClose(_ notification: Notification) {
        panel?.closed()
        popover?.contentViewController = nil
        panel = nil; popover = nil
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if selectionWindow?.isVisible != true { show() }
        return true
    }
    @objc private func quit() { NSApp.terminate(nil) }
}

func selfTest() -> Int32 {
    do {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--self-test"), arguments.count > index + 2 else { return 2 }
        let input = URL(fileURLWithPath: arguments[index + 1]), output = URL(fileURLWithPath: arguments[index + 2])
        let info = Composition(bBox: TextBox(topLeft: XY(x: 0.05, y: 0.73), bottomRight: XY(x: 0.95, y: 0.98)), textColor: RGBA(red: 0, green: 0, blue: 0, alpha: 255), shadowColor: RGBA(red: 255, green: 255, blue: 255, alpha: 255))
        let sticker = Sticker(id: "self-test", md5: Render.hash(input.path), width: 240, height: 240, url: input.absoluteString, thumbnailUrl: input.absoluteString, composition: info)
        let result = try Render.save(Data(contentsOf: input), sticker: sticker, text: "娃哈哈")
        try? FileManager.default.removeItem(at: output)
        try FileManager.default.copyItem(at: result, to: output)
        let animated = try Render.copy(result)
        print("COPY_OK animated=\(animated) types=\(NSPasteboard.general.types?.map { $0.rawValue } ?? [])")
        return 0
    } catch { fputs("\(error)\n", stderr); return 1 }
}

if let index = CommandLine.arguments.firstIndex(of: "--test-hover-gif"), CommandLine.arguments.count > index + 1 {
    let file = URL(fileURLWithPath: CommandLine.arguments[index + 1])
    guard let data = try? Data(contentsOf: file),
          let image = Render.animatedPreview(data),
          let frames = image.representations.first as? NSBitmapImageRep,
          let count = frames.value(forProperty: .frameCount) as? Int, count > 1 else { exit(1) }
    print("HOVER_GIF_OK frames=\(count)")
    exit(0)
}

if CommandLine.arguments.contains("--test-auto-send-guard") {
    func state(_ text: String = "", _ images: Int = 0, _ selected: String = "", _ complete: Bool = true) -> ComposerState {
        ComposerState(text: ComposerState.normalized(text), selectedText: ComposerState.normalized(selected), images: images, complete: complete)
    }
    let checks = [state().mayReplace, state("开心", 0, "开心").mayReplace,
                  !state("草稿开心", 0, "开心").mayReplace, !state("", 1).mayReplace,
                  state("\u{fffc}\u{200b}", 1).containsOnlyInsertedImage,
                  !state("草稿", 1).containsOnlyInsertedImage, !state("", 2).containsOnlyInsertedImage,
                  !state("", 1, "", false).containsOnlyInsertedImage, !state().containsOnlyInsertedImage]
    let reference = "/image?resource_type=image&path=%2Ftmp%2Fsticker.gif&_uuid=abc"
    let attachment = ComposerState(text: "", selectedText: "", images: 1, complete: true, imageReferences: [reference])
    let pathChecks = [attachment.containsImage(at: URL(fileURLWithPath: "/tmp/sticker.gif")),
                      !attachment.containsImage(at: URL(fileURLWithPath: "/tmp/other.gif")),
                      ComposerState.imagePath("/image?resource_type=image&key=remote") == nil]
    guard pathChecks.allSatisfy({ $0 }) else { print("IMAGE_IDENTITY_FAILED"); exit(1) }
    print("IMAGE_IDENTITY 3/3")
    print("AUTO_SEND_GUARD \(checks.filter { $0 }.count)/\(checks.count)")
    exit(checks.allSatisfy { $0 } ? 0 : 1)
}
if let index = CommandLine.arguments.firstIndex(of: "--test-chat-size"), CommandLine.arguments.count > index + 1 {
    do {
        let input = URL(fileURLWithPath: CommandLine.arguments[index + 1])
        let output = try Render.forChat(input)
        let original = CGImageSourceCreateWithURL(input as CFURL, nil)!
        let resized = CGImageSourceCreateWithURL(output as CFURL, nil)!
        guard CGImageSourceGetCount(original) == CGImageSourceGetCount(resized) else { exit(1) }
        for frame in 0..<CGImageSourceGetCount(resized) {
            let before = CGImageSourceCopyPropertiesAtIndex(original, frame, nil) as! [CFString: Any]
            let after = CGImageSourceCopyPropertiesAtIndex(resized, frame, nil) as! [CFString: Any]
            let width = after[kCGImagePropertyPixelWidth] as! Int, height = after[kCGImagePropertyPixelHeight] as! Int
            guard max(width, height) <= Render.chatMaxPixels else { exit(1) }
            let beforeGIF = before[kCGImagePropertyGIFDictionary] as? NSDictionary
            let afterGIF = after[kCGImagePropertyGIFDictionary] as? NSDictionary
            if CGImageSourceGetCount(original) > 1 {
                for key in [kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFUnclampedDelayTime] {
                    guard beforeGIF?[key] as? Double == afterGIF?[key] as? Double else { exit(1) }
                }
            }
        }
        print("CHAT_SIZE_OK frames=\(CGImageSourceGetCount(resized)) output=\(output.path)")
        exit(0)
    } catch { print(error); exit(1) }
}
if CommandLine.arguments.contains("--self-test") { exit(selfTest()) }
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
