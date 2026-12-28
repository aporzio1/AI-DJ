import SwiftUI

/// Sheet for creating a new custom persona or editing an existing one.
/// Built-ins never reach this view — callers duplicate first via
/// `SettingsViewModel.duplicatePersona(_:)` and edit the copy.
struct PersonaEditorView: View {
    @Bindable var vm: SettingsViewModel

    /// The persona being edited. `nil` means "create new."
    let editing: DJPersona?

    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var styleDescriptor: String = ""
    /// Explicit Caramel 2 tone choice. `nil` = automatic (keyword guess).
    @State private var caramelTone: CaramelTone?

    private var autoTone: CaramelTone { CaramelTone.guess(forDescriptor: styleDescriptor) }
    private var characterCount: Int { styleDescriptor.count }
    private var isOverLimit: Bool { characterCount > SettingsViewModel.maxStyleDescriptorLength }
    private var isValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && !isOverLimit
    }

    private var navTitle: String {
        editing == nil ? "New Persona" : "Edit Persona"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .textFieldStyle(.roundedBorder)
                } header: {
                    Text("Name")
                } footer: {
                    Text("Shown in Settings. Not spoken aloud unless the instructions ask the DJ to use it.")
                }

                Section {
                    TextEditor(text: $styleDescriptor)
                        .frame(minHeight: 180)
                        .font(.body)
                } header: {
                    HStack {
                        Text("Instructions")
                        Spacer()
                        Text("\(characterCount)/\(SettingsViewModel.maxStyleDescriptorLength)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(isOverLimit ? Color.red : Color.secondary)
                    }
                } footer: {
                    Text("Prompt injected into every DJ segment. Describe tone, personality, and any do's/don'ts. Keep it under \(SettingsViewModel.maxStyleDescriptorLength) characters — longer instructions tend to drift the DJ off-topic.")
                }

                Section {
                    Picker("Tone", selection: $caramelTone) {
                        Text("Automatic (\(autoTone.displayName))").tag(CaramelTone?.none)
                        ForEach(CaramelTone.allCases, id: \.self) { tone in
                            Text(tone.displayName).tag(Optional(tone))
                        }
                    }
                } header: {
                    Text("Caramel 2 Voice Tone")
                } footer: {
                    Text("Delivery tone for the on-device Caramel 2 voice. Automatic picks a tone from the instructions above (\(autoTone.displayName) right now). Other voices ignore this setting.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle(navTitle)
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(!isValid)
                }
            }
            .onAppear {
                if let editing {
                    name = editing.name
                    styleDescriptor = editing.styleDescriptor
                    caramelTone = editing.caramelTone
                }
            }
#if os(macOS)
            .frame(minWidth: 520, minHeight: 480)
#endif
        }
    }

    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty, !isOverLimit else { return }
        if let editing {
            vm.updateCustomPersona(id: editing.id, name: trimmedName, styleDescriptor: styleDescriptor, caramelTone: caramelTone)
        } else {
            vm.addCustomPersona(name: trimmedName, styleDescriptor: styleDescriptor, caramelTone: caramelTone)
        }
        dismiss()
    }
}
