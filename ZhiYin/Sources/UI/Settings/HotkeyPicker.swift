import SwiftUI

// MARK: - Hotkey Picker

/// Menu-style picker for HotkeyOption.
struct HotkeyPicker: View {
    @Binding var selection: HotkeyOption

    var body: some View {
        Menu {
            ForEach(HotkeyOption.allCases) { option in
                Button {
                    selection = option
                } label: {
                    HStack {
                        if selection == option {
                            Image(systemName: "checkmark")
                        }
                        Text("\(option.symbol) \(option.displayName)")
                    }
                }
            }
        } label: {
            HStack {
                Text("\(selection.symbol) \(selection.displayName)")
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
    }
}