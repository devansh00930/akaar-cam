import AVKit
import Photos
import SwiftUI
import UIKit

/// Shows the newest clip or photo from the photo library.
struct ShotViewer: View {
    let shot: Shot
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var asset: PHAsset?
    @State private var player: AVPlayer?
    @State private var photo: UIImage?
    @State private var problem: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player {
                VideoPlayer(player: player).ignoresSafeArea(edges: .bottom)
            } else if let photo {
                Image(uiImage: photo).resizable().scaledToFit()
            } else if let problem {
                VStack(spacing: 16) {
                    Text(problem).multilineTextAlignment(.center)
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
                .padding(32)
            } else {
                ProgressView()
            }
        }
        .safeAreaInset(edge: .top) {
            HStack {
                Button("Done") { dismiss() }.fontWeight(.semibold)
                Spacer()
                if asset != nil {
                    Button(role: .destructive, action: delete) { Image(systemName: "trash") }
                        .accessibilityLabel("Delete")
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 44)
            .background(Color.black)
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .onAppear(perform: load)
        .onDisappear { player?.pause() }
    }

    private func load() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            DispatchQueue.main.async {
                guard status == .authorized || status == .limited,
                      let found = PHAsset.fetchAssets(withLocalIdentifiers: [shot.id], options: nil).firstObject else {
                    problem = "Allow full Photos access to see your shots here. They are saved in the Photos app."
                    return
                }
                asset = found
                if shot.isVideo { loadVideo(found) } else { loadPhoto(found) }
            }
        }
    }

    private func loadVideo(_ asset: PHAsset) {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, _ in
            DispatchQueue.main.async {
                guard let item else {
                    problem = "This clip could not be opened."
                    return
                }
                try? AVAudioSession.sharedInstance().setCategory(.playback)
                try? AVAudioSession.sharedInstance().setActive(true)
                let player = AVPlayer(playerItem: item)
                self.player = player
                player.play()
            }
        }
    }

    private func loadPhoto(_ asset: PHAsset) {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 1600, height: 1600),
                                              contentMode: .aspectFit, options: options) { image, _ in
            DispatchQueue.main.async {
                photo = image
                if image == nil { problem = "This photo could not be opened." }
            }
        }
    }

    /// iOS asks for confirmation by itself.
    private func delete() {
        guard let asset else { return }
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.deleteAssets([asset] as NSArray)
        }, completionHandler: { success, _ in
            guard success else { return }
            DispatchQueue.main.async {
                onDelete()
                dismiss()
            }
        })
    }
}
