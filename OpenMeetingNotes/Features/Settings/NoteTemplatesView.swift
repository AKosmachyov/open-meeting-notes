import AppKit
import SwiftUI

struct NoteTemplatesView: View {
    private let actionStyle = MeetingSettingsSecondaryStyle(height: 39)
    @State private var model = NoteTemplatesModel()
    @State private var draft = NotePromptTemplate.builtIns[0]
    @State private var useAsDefault = true
    @State private var showSymbols = false
    @State private var showDelete = false
    @State private var showUnsaved = false
    @State private var pending: NotePromptTemplate?
    @State private var savedMessage = false

    private var original: NotePromptTemplate? {
        model.library.templates.first { $0.id == draft.id }
    }
    private var hasChanges: Bool {
        draft != original || (useAsDefault && model.library.defaultID != draft.id)
    }
    private var canSave: Bool {
        model.available && draft.isValid
            && NSImage(systemSymbolName: draft.symbol, accessibilityDescription: nil) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Customize prompts and choose a default for new notes.")
                .foregroundStyle(.secondary)
            Divider().overlay(NotebookStyle.edge.opacity(0.3))
            if let error = model.error {
                HStack {
                    Text(error).foregroundStyle(.red)
                    Button("Retry") { model.reload() }
                        .buttonStyle(actionStyle)
                }
            }
            HStack(alignment: .top, spacing: 24) {
                templateList.frame(width: 260)
                Divider()
                editor.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .disabled(!model.available)
        }
        .padding(.horizontal, 22).padding(.top, 8).padding(.bottom, 18)
        .onAppear {
            model.reload()
            load(model.library.templates.first { $0.id == model.library.defaultID } ?? model.library.templates[0])
        }
        .confirmationDialog("Save changes to \(draft.name)?", isPresented: $showUnsaved, titleVisibility: .visible) {
            Button("Save and Continue") {
                if save(), let next = pending { load(next); pending = nil }
            }.disabled(!canSave)
            Button("Discard Changes", role: .destructive) {
                if let next = pending { load(next); pending = nil }
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text("This template has unsaved changes.")
        }
        .confirmationDialog("Delete \(draft.name)?", isPresented: $showDelete, titleVisibility: .visible) {
            Button("Delete Template", role: .destructive) {
                if model.delete(draft.id) {
                    load(model.library.templates.first { $0.id == model.library.defaultID } ?? model.library.templates[0])
                }
            }
        } message: {
            Text("Existing notes keep their original template. If this is your default, the first remaining template becomes the default.")
        }
    }

    private var templateList: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(model.library.templates) { template in
                        Button { select(template) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: template.symbol).font(.system(size: 23)).frame(width: 30)
                                Text(template.name).font(.system(size: 19, weight: .semibold, design: .serif))
                                    .lineLimit(2)
                                Spacer(minLength: 0)
                                if template.id == model.library.defaultID {
                                    Text("Default").font(.caption)
                                        .padding(5).background(NotebookStyle.edge.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                                }
                            }
                            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                            .background(draft.id == template.id ? NotebookStyle.highlight : .clear,
                                        in: RoundedRectangle(cornerRadius: 9))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(draft.id == template.id ? .isSelected : [])
                        Divider().overlay(NotebookStyle.edge.opacity(0.2))
                    }
                }
            }
            Button {
                select(.init(id: UUID(), name: "New template", symbol: "doc.text", prompt: ""))
            } label: {
                Label("Add template", systemImage: "plus")
            }
            .buttonStyle(actionStyle)
            .disabled(model.library.templates.count >= 200)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                editorFields
            }
            Divider().overlay(NotebookStyle.edge.opacity(0.3))
            editorActions
            if savedMessage && !hasChanges {
                Label("Template saved", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var editorFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                Text("Icon").font(.headline)
                Button { showSymbols = true } label: {
                    Label("Choose symbol…", systemImage: draft.symbol)
                }
                .buttonStyle(actionStyle)
                .accessibilityLabel("Choose template icon")
                .popover(isPresented: $showSymbols) {
                    NoteTemplateSymbolPicker(selection: $draft.symbol)
                }
            }
            Text("Name").font(.headline)
            TextField("Template name", text: $draft.name).notebookInput()
                .accessibilityLabel("Template name")
            Text("Prompt").font(.headline)
            TextEditor(text: $draft.prompt)
                .font(.system(size: 16)).frame(height: 135)
                .notebookInput().accessibilityLabel("Template prompt")
            HStack {
                Text("Guide the notes using details from the transcript.")
                Spacer()
                Text("\(draft.prompt.count) / 12,000")
                    .foregroundStyle(draft.prompt.count > 12_000 ? .red : .secondary)
            }.font(.caption).foregroundStyle(.secondary)
            Toggle("Use as default", isOn: $useAsDefault)
                .disabled(draft.id == model.library.defaultID)
        }
        .padding(.trailing, 4)
    }

    private var editorActions: some View {
        HStack(spacing: 14) {
            Button("Save template") { _ = save() }
                .buttonStyle(MeetingSettingsDoneStyle(horizontalPadding: 18))
                .disabled(!canSave || !hasChanges)
            Button("Duplicate", systemImage: "doc.on.doc") {
                select(.init(id: UUID(), name: String((draft.name + " copy").prefix(100)),
                             symbol: draft.symbol, prompt: draft.prompt))
            }
            .buttonStyle(actionStyle)
            Spacer()
            Button("Delete template", systemImage: "trash", role: .destructive) { showDelete = true }
                .labelStyle(.iconOnly).help("Delete template")
                .buttonStyle(actionStyle)
                .disabled(original == nil || model.library.templates.count <= 1)
        }
    }

    private func select(_ template: NotePromptTemplate) {
        guard template.id != draft.id else { return }
        if hasChanges { pending = template; showUnsaved = true }
        else { load(template) }
    }

    private func load(_ template: NotePromptTemplate) {
        draft = template
        useAsDefault = template.id == model.library.defaultID
        savedMessage = false
    }

    @discardableResult private func save() -> Bool {
        guard canSave else { return false }
        draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.prompt = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = model.save(draft, useAsDefault: useAsDefault)
        if result { useAsDefault = draft.id == model.library.defaultID; savedMessage = true }
        return result
    }
}
