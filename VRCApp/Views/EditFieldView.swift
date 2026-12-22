import SwiftUI

enum EditField: String, Identifiable {
    case message, bio

    var id: String { rawValue }
    var title: String { self == .message ? "Status Message" : "Bio" }
    var limit: Int { self == .message ? 32 : 512 }
}

struct EditFieldView: View {
    let field: EditField
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var original: String?
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var isSaving = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if original != nil {
                        TextField(field.title, text: $text, axis: field == .bio ? .vertical : .horizontal)
                            .lineLimit(field == .bio ? 4...12 : 1...1)
                            .focused($focused)
                            .onAppear { focused = true }
                    } else if let loadError {
                        Text(loadError).foregroundStyle(.red)
                        Button("Try Again") { Task { await load() } }
                    } else {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                } footer: {
                    if original != nil {
                        HStack(alignment: .firstTextBaseline) {
                            if let saveError { Text(saveError).foregroundStyle(.red) }
                            Spacer()
                            Text("\(length)/\(field.limit)")
                                .monospacedDigit()
                                .foregroundStyle(length > field.limit ? .red : .secondary)
                        }
                    }
                }
            }
            .disabled(isSaving)
            .navigationTitle(field.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Save") { Task { await save() } }.disabled(!hasChanges || length > field.limit)
                    }
                }
            }
            .interactiveDismissDisabled(hasChanges || isSaving)
            .task { await load() }
        }
        .presentationDetents(field == .message ? [.medium] : [.medium, .large])
    }

    private var length: Int { text.utf16.count }
    private var hasChanges: Bool { original.map { $0 != text } ?? false }

    private func load() async {
        loadError = nil
        do {
            let current = field == .bio ? try await model.loadMyBio() : model.me?.statusDescription ?? ""
            text = current
            original = current
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func save() async {
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        do {
            switch field {
            case .message: try await model.setStatus(nil, description: text)
            case .bio: try await model.setBio(text)
            }
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
