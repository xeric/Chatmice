//
//  MessageCell.swift
//  Chatmice
//
//  Created by Renat Notfullin on 25.03.2023.
//

import CoreData
import SwiftUI

struct MessageCell: View, Equatable {

    static func == (lhs: MessageCell, rhs: MessageCell) -> Bool {
        lhs.chatObjectID == rhs.chatObjectID &&
        lhs.presentation == rhs.presentation &&
        lhs.showsAttentionIndicator == rhs.showsAttentionIndicator &&
        lhs.activitySnapshot == rhs.activitySnapshot &&
        lhs.isRegeneratingChatName == rhs.isRegeneratingChatName &&
        lhs.isActive == rhs.isActive &&
        lhs.searchText == rhs.searchText
    }

    let chatObjectID: NSManagedObjectID
    let presentation: SidebarConversationPresentation
    let showsAttentionIndicator: Bool
    let activitySnapshot: ChatActivitySnapshot?
    let isRegeneratingChatName: Bool
    let isActive: Bool
    let searchText: String
    let onSelect: () -> Void
    @State private var isHovered = false
    @Environment(\.colorScheme) var colorScheme


    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                PersonaIconView(
                    color: Color(hex: presentation.color ?? PersonaAppearance.defaultColor) ?? .red,
                    symbolName: presentation.symbolName ?? PersonaAppearance.defaultSymbol,
                    overlaySymbolName: presentation.overlaySymbolName,
                    size: 22
                )
                .padding(.leading, 8)

                VStack(alignment: .leading, spacing: 4) {

                    HStack(spacing: 6) {
                        if !presentation.title.isEmpty {
                            HighlightedText(presentation.title, highlight: searchText, elementType: "chatlist")
                                .font(.headline)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        if isRegeneratingChatName {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.62)
                                .frame(width: 10, height: 10)
                                .accessibilityLabel("Generating conversation name")
                        }
                    }

                    if !presentation.preview.isEmpty {
                        if presentation.isImagePreview {
                            Text("🖼️ Image")
                                .lineLimit(1)
                                .truncationMode(.tail)
                        } else {
                            HighlightedText(presentation.preview, highlight: searchText, elementType: "chatlist")
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
                .padding(.vertical, 6)
                Spacer()
                
                HStack(spacing: 6) {
                    if let activitySnapshot, activitySnapshot.phase.isActive {
                        SidebarActivityBadge(phase: activitySnapshot.phase)
                    } else if showsAttentionIndicator && !isActive {
                        ChatCompletionBadge()
                    }
                    if presentation.isPinned {
                        Image(systemName: "pin.fill")
                            .foregroundColor(self.isActive ? .white : .gray)
                            .font(.caption)
                    }
                }
                .padding(.trailing, 8)
            }
            .frame(maxWidth: .infinity)
            .foregroundColor(self.isActive ? .white : .primary)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(
                        self.isActive
                            ? Color.accentColor
                            : self.isHovered
                                ? (colorScheme == .dark ? Color(hex: "#666666")! : Color(hex: "#CCCCCC")!) : Color.clear
                    )
            )
            .onHover { hovering in
                isHovered = hovering
            }
        }
        .buttonStyle(.borderless)
        .background(Color.clear)
    }
}

struct MessageCell_Previews: PreviewProvider {
    static var previews: some View {
        Group {
            previewCell(
                name: "Regular Chat",
                message: "Hello, how are you?",
                showsAttentionIndicator: false,
                isActive: false,
                isPinned: false
            )

            previewCell(
                name: "Selected Chat",
                message: "This is a selected chat preview",
                showsAttentionIndicator: false,
                isActive: true,
                isPinned: true
            )

            previewCell(
                name: "Long Message",
                message: "This is a very long message that should be truncated when displayed in the preview cell of our chat application",
                showsAttentionIndicator: true,
                isActive: false,
                isPinned: false
            )

            previewCell(
                name: "Generating Name",
                message: "The conversation remains available while naming",
                showsAttentionIndicator: false,
                isActive: false,
                isPinned: false,
                isRegeneratingChatName: true
            )

            previewCell(
                name: "Selected Conversation With a Long Title",
                message: "Generating a new name",
                showsAttentionIndicator: false,
                isActive: true,
                isPinned: true,
                isRegeneratingChatName: true
            )
        }
        .previewLayout(.fixed(width: 300, height: 100))
    }

    static func previewCell(
        name: String,
        message: String,
        showsAttentionIndicator: Bool,
        isActive: Bool,
        isPinned: Bool,
        isRegeneratingChatName: Bool = false
    ) -> some View {
        let chat = createPreviewChat(name: name, isPinned: isPinned)
        return MessageCell(
            chatObjectID: chat.objectID,
            presentation: SidebarConversationPresentation(
                chatName: chat.name, personaColor: chat.persona?.color,
                personaSymbolName: chat.persona?.symbolName,
                personaOverlaySymbolName: chat.persona?.symbolOverlayName,
                timestamp: Date(), preview: message, isPinned: isPinned
            ),
            showsAttentionIndicator: showsAttentionIndicator,
            activitySnapshot: nil,
            isRegeneratingChatName: isRegeneratingChatName,
            isActive: isActive,
            searchText: "",
            onSelect: {}
        )
    }

    static func createPreviewChat(name: String, isPinned: Bool) -> ChatEntity {
        let context = PersistenceController.preview.container.viewContext
        let chat = ChatEntity(context: context)
        chat.id = UUID()
        chat.name = name
        chat.isPinned = isPinned
        chat.createdDate = Date()
        chat.updatedDate = Date()
        chat.systemMessage = AppConstants.chatGptSystemMessage
        chat.gptModel = AppConstants.defaultPrimaryModel
        chat.lastSequence = 0
        return chat
    }
}

private struct ChatCompletionBadge: View {
    var body: some View {
        Label("Done", systemImage: "checkmark")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.green)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.green.opacity(0.14), in: Capsule())
            .accessibilityLabel("New response completed")
    }
}

private struct SidebarActivityBadge: View {
    let phase: ChatActivityPhase

    var body: some View {
        HStack(spacing: 4) {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.62)
                .frame(width: 10, height: 10)
            Text(phase.compactTitle)
                .lineLimit(1)
        }
        .font(.system(size: 9, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Color.secondary.opacity(0.12), in: Capsule())
        .accessibilityLabel(phase.title)
    }
}
