import SwiftUI
import CanonTetherCore

/// The shot assistant's advice for the newest capture, at the top of the inspector: what is wrong,
/// what the light needs, and — when settings can fix it — the exact change, with Apply and Undo.
struct AssistantCard: View {
    @ObservedObject var assistant: ShotAssistant
    let isConnected: Bool

    var body: some View {
        if assistant.shotURL != nil {
            SettingsSection(title: "Shot Assistant", footer: assistant.shotSummary.map { "Latest shot: \($0)" }) {
                VStack(alignment: .leading, spacing: 10) {
                    content
                    if let action = assistant.lastAction { actionRow(action) }
                }
                .padding(14)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let advice = assistant.advice {
            if advice.isEmpty {
                Label("Looks good — nothing to change.", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.green)
            } else {
                ForEach(advice.notes) { note in noteRow(note) }
                if !advice.changes.isEmpty { changeRow(advice.changes) }
            }
        } else {
            Text("Checking the latest shot…")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    private func noteRow(_ note: ShotAdvisor.Note) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon(note.topic))
                .foregroundStyle(tint(note.severity))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(note.title).font(.system(size: 13, weight: .semibold))
                Text(note.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func changeRow(_ changes: [ShotAdvisor.Change]) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(changes) { change in
                    Text("\(ShotAssistant.shortLabel(change.path).capitalizedFirst)  \(ShotAssistant.display(change.from, change.path)) → \(ShotAssistant.display(change.to, change.path))")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                }
            }
            Spacer(minLength: 4)
            Button("Apply") { assistant.apply() }
                .disabled(!isConnected || assistant.isApplying)
                .help("Set the camera to these values. Each one is read back from the camera to confirm it took.")
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func actionRow(_ action: ShotAssistant.Action) -> some View {
        HStack(spacing: 8) {
            Image(systemName: action.failed ? "exclamationmark.triangle.fill" : "checkmark")
                .foregroundStyle(action.failed ? Color.orange : Color.secondary)
            Text(action.message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if !action.undo.isEmpty {
                Button("Undo") { assistant.undo() }
                    .controlSize(.small)
                    .disabled(!isConnected || assistant.isApplying)
            }
        }
    }

    private func icon(_ topic: ShotAdvisor.Topic) -> String {
        switch topic {
        case .exposure: return "plusminus.circle"
        case .motion: return "figure.walk"
        case .focus: return "scope"
        case .noise: return "aqi.medium"
        case .light: return "lightbulb"
        case .contrast: return "circle.lefthalf.filled"
        }
    }

    private func tint(_ severity: ShotAdvisor.Severity) -> Color {
        switch severity {
        case .problem: return .red
        case .warning: return .orange
        case .info: return .secondary
        }
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
