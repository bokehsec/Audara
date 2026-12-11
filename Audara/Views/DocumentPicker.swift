//
//  DocumentPicker.swift
//  Audara
//

import SwiftUI
import UIKit

struct DocumentPicker: UIViewControllerRepresentable {
    @ObservedObject var viewModel: LibraryViewModel

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: LibraryViewModel.supportedTypes)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = true // Enable multiple file selection
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModel: viewModel)
    }

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let viewModel: LibraryViewModel

        init(viewModel: LibraryViewModel) {
            self.viewModel = viewModel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            // Support batch import
            viewModel.importAudiobooks(from: urls)
        }
    }
}
