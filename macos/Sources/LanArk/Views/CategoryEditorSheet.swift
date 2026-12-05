import SwiftUI

struct CategoryEditorSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    let editingCategory: CategoryItem?

    @State private var name: String = ""
    @State private var isDynamic: Bool = false
    @State private var searchQuery: String = ""
    @State private var pinned: Bool = false
    @State private var setAsBookmark: Bool = false
    @State private var isSaving: Bool = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(editingCategory == nil ? "新建分类" : "编辑分类")
                    .font(.headline)
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()

            Divider()

            Form {
                TextField("分类名称", text: $name, prompt: Text("例如：收藏夹 / 最爱画师"))

                Toggle("动态搜索分类", isOn: $isDynamic)
                    .disabled(editingCategory != nil)

                if isDynamic {
                    TextField("搜索规则", text: $searchQuery, prompt: Text("例如：artist:xxx, language:chinese"))
                } else {
                    Toggle("设为收藏夹（书签分类）", isOn: $setAsBookmark)
                }

                Toggle("置顶分类", isOn: $pinned)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button(isSaving ? "保存中…" : "保存") {
                    Task { await save() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (isDynamic && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 420, height: 320)
        .onAppear {
            if let cat = editingCategory {
                name = cat.name
                isDynamic = cat.isDynamic
                searchQuery = cat.search
                pinned = cat.pinned
                setAsBookmark = (appState.bookmarkCategoryId == cat.id)
            }
        }
    }

    private func save() async {
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSearch = isDynamic ? searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) : ""

        do {
            if let existing = editingCategory {
                try await appState.updateCategory(
                    id: existing.id,
                    name: trimmedName,
                    search: trimmedSearch,
                    pinned: pinned
                )
                if !isDynamic {
                    if setAsBookmark && appState.bookmarkCategoryId != existing.id {
                        try await appState.setBookmarkCategory(existing.id)
                    } else if !setAsBookmark && appState.bookmarkCategoryId == existing.id {
                        try await appState.setBookmarkCategory(nil)
                    }
                }
            } else {
                try await appState.createCategory(
                    name: trimmedName,
                    search: trimmedSearch,
                    pinned: pinned,
                    setAsBookmark: !isDynamic && setAsBookmark
                )
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
