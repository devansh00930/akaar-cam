import CoreImage
import CoreML
import Foundation
import Vision

/// What a photo is about. Decides how far the AI may go.
enum PhotoSubject: String {
    case person = "Person"
    case plant = "Flower or plant"
    case food = "Food"
    case landscape = "Outdoor"
    case document = "Text"
    case other = "Photo"

    /// How much of the AI's light and colour is used.
    var tone: Float {
        switch self {
        case .person: return 0.5
        case .plant: return 0.75
        case .food, .landscape: return 0.7
        case .document: return 0.35
        case .other: return 0.55
        }
    }

    /// How much of the AI's detail is used. More than this looks painted. It never writes over text, there it would make up letters.
    var detail: Float {
        switch self {
        case .person: return 0.4
        case .plant: return 0.5
        case .food: return 0.45
        case .landscape: return 0.4
        case .document: return 0
        case .other: return 0.42
        }
    }
}

struct PhotoInsight {
    var subject = PhotoSubject.other
    var faces: [CGRect] = []        // 0...1 from the bottom left corner of the upright photo
    var text: [CGRect] = []
    var salient: [CGRect] = []      // the important part, for the fast AI detail
    var labels: [String] = []
    /// A lamp in a room must not be taken for the sun.
    var isInside = false
}

/// Looks at a photo with Apple's own on-device models. Nothing leaves the phone.
enum PhotoBrain {
    private static let subjects: [(PhotoSubject, [String])] = [
        (.document, ["document", "printed_page", "receipt", "handwriting", "screenshot", "book", "newspaper", "whiteboard", "chalkboard"]),
        (.food, ["food", "meal", "dish", "fruit", "vegetable", "dessert", "bread", "curry", "rice", "drink"]),
        (.plant, ["flower", "plant", "leaf", "foliage", "blossom", "rose", "shrub", "garden", "houseplant", "tree", "grass"]),
        (.landscape, ["sky", "cloud", "mountain", "land", "outdoor", "ocean", "beach", "water_body", "sunset_sunrise", "road", "street", "building", "structure"])
    ]

    /// iOS gives no graphics chip to an app that is closed, so Vision takes the Neural Engine or the processor.
    static func avoidGraphics(_ request: VNRequest, _ isWanted: Bool = true) {
        guard isWanted, let stages = try? request.supportedComputeStageDevices else { return }
        for (stage, devices) in stages {
            var engine: MLComputeDevice?, processor: MLComputeDevice?
            for device in devices {
                if case .neuralEngine = device { engine = device }
                if case .cpu = device { processor = device }
            }
            if let device = engine ?? processor { request.setComputeDevice(device, for: stage) }
        }
    }

    /// `photo` is upright.
    static func look(at photo: CIImage, context: CIContext) -> PhotoInsight {
        var insight = PhotoInsight()
        let e = photo.extent
        let k = min(1, 2000 / max(e.width, e.height))
        let small = photo.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)).transformed(by: CGAffineTransform(scaleX: k, y: k))
        guard let image = context.createCGImage(small, from: CGRect(x: 0, y: 0, width: (e.width * k).rounded(.down), height: (e.height * k).rounded(.down))) else {
            return insight
        }
        let classify = VNClassifyImageRequest(), faces = VNDetectFaceRectanglesRequest()
        let read = VNRecognizeTextRequest(), lines = VNDetectTextRectanglesRequest()
        read.recognitionLevel = .accurate
        read.usesLanguageCorrection = false
        // One by one: when one of them is not available, the others still work.
        let handler = VNImageRequestHandler(cgImage: image)
        for request in [classify, faces, read, lines] as [VNRequest] {
            avoidGraphics(request)
            try? handler.perform([request])
        }

        insight.faces = (faces.results ?? []).map(\.boundingBox).filter { $0.width > 0.03 }
        // The line finder also sees lines in leaves and cloth, so it only counts where something can be read.
        let words = (read.results ?? []).filter { $0.confidence > 0.25 }.map(\.boundingBox)
        insight.text = words.isEmpty ? [] : words + (lines.results ?? []).map(\.boundingBox)
        let seen = (classify.results ?? []).filter { $0.confidence > 0.2 }.sorted { $0.confidence > $1.confidence }
        insight.labels = seen.prefix(8).map { "\($0.identifier) \(Int($0.confidence * 100))" }

        func surest(_ words: [String]) -> Float { seen.filter { words.contains($0.identifier) }.map(\.confidence).max() ?? 0 }
        insight.isInside = surest(["interior_room", "indoor", "ceiling", "lamp", "light_fixture"]) > max(surest(["outdoor", "sky", "sunset_sunrise", "land", "cloudy"]), 0.3)

        let textArea = insight.text.reduce(0) { $0 + $1.width * $1.height }
        if insight.faces.contains(where: { $0.width > 0.06 }) {
            insight.subject = .person
        } else if textArea > 0.22 {
            insight.subject = .document
        } else {
            // The surest word decides.
            var best: Float = 0.3
            for (subject, list) in subjects {
                for word in seen where list.contains(word.identifier) && word.confidence > best {
                    if subject == .document, textArea < 0.06 { continue }
                    best = word.confidence
                    insight.subject = subject
                }
            }
        }
        // Where the detail is worth the time. A face or a document does not need it.
        if insight.subject != .document, !insight.faces.contains(where: { $0.width > 0.06 }) {
            let salient = VNGenerateAttentionBasedSaliencyImageRequest()
            avoidGraphics(salient)
            try? handler.perform([salient])
            if let objects = (salient.results?.first as? VNSaliencyImageObservation)?.salientObjects {
                insight.salient = objects.map(\.boundingBox).filter { $0.width * $0.height > 0.01 }
            }
        }
        return insight
    }
}
