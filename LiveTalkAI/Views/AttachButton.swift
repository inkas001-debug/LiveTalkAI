import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

/// 사진 찍기 / 앨범 / 파일에서 사진 넣기 메뉴
struct AttachButton<Content: View>: View {
    var maxCount: Int = 5
    var onImages: ([UIImage]) -> Void
    @ViewBuilder var content: () -> Content

    @State private var showCamera = false
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var items: [PhotosPickerItem] = []

    var body: some View {
        Menu {
            Button {
                showCamera = true
            } label: {
                Label("사진 찍기", systemImage: "camera")
            }
            .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))

            Button {
                showPhotos = true
            } label: {
                Label("앨범에서 선택", systemImage: "photo.on.rectangle")
            }

            Button {
                showFiles = true
            } label: {
                Label("파일에서 가져오기", systemImage: "folder")
            }
        } label: {
            content()
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker(isPresented: $showCamera) { image in
                onImages([image])
            }
            .ignoresSafeArea()
        }
        .photosPicker(isPresented: $showPhotos, selection: $items, maxSelectionCount: maxCount, matching: .images)
        .onChange(of: items) {
            let picked = items
            guard !picked.isEmpty else { return }
            items = []
            Task {
                var images: [UIImage] = []
                for item in picked {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let img = UIImage(data: data) {
                        images.append(img)
                    }
                }
                if !images.isEmpty { onImages(images) }
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            var images: [UIImage] = []
            for url in urls.prefix(maxCount) {
                let ok = url.startAccessingSecurityScopedResource()
                defer { if ok { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
                    images.append(img)
                }
            }
            if !images.isEmpty { onImages(images) }
        }
    }
}

/// 아이폰 기본 카메라
struct CameraPicker: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    var onImage: (UIImage) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                parent.onImage(image)
            }
            parent.isPresented = false
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.isPresented = false
        }
    }
}
