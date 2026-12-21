import SwiftUI

/// The flow's progress under the masthead: one bar per segment, filled for
/// the steps behind, the brand gradient for the current one, empty ahead.
/// The names and their style come from the flavour.
struct StepBar: View {
  let step: InstallerFlowStep
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorSchemeContrast) private var contrast

  private var current: Int { flavour.stepBarIndex(for: step) ?? 0 }

  var body: some View {
    HStack(alignment: .top, spacing: 6) {
      ForEach(Array(flavour.stepBar.enumerated()), id: \.offset) { index, item in
        VStack(alignment: .leading, spacing: 6) {
          bar(index)
          Text(label(item, index: index))
            .font(labelFont)
            .foregroundStyle(
              index == current
                ? flavour.palette.text.color : flavour.palette.tertiaryText.color
            )
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Step \(current + 1) of \(flavour.stepBar.count)")
    .accessibilityValue(
      flavour.stepBar.indices.contains(current) ? flavour.stepBar[current].title : "")
  }

  @ViewBuilder private func bar(_ index: Int) -> some View {
    let shape = Capsule()
    if index < current {
      shape.fill(flavour.palette.accent.color).frame(height: 4)
    } else if index == current {
      shape.fill(
        LinearGradient(
          colors: flavour.palette.gradientColors, startPoint: .leading, endPoint: .trailing)
      )
      .frame(height: 4)
    } else {
      shape.fill(
        contrast == .increased
          ? flavour.palette.strongBorder.color : flavour.palette.border.color
      )
      .frame(height: 4)
    }
  }

  private func label(_ item: StepBarItem, index: Int) -> String {
    switch flavour.stepBarStyle {
    case .plain: item.title
    case .numberedMono: String(format: "%02d ", index + 1) + item.title.lowercased()
    }
  }

  private var labelFont: Font {
    switch flavour.stepBarStyle {
    case .plain: Font.caption.weight(.medium)
    case .numberedMono: Font.system(.caption, design: .monospaced).weight(.medium)
    }
  }
}

#Preview("Step bar") {
  VStack(spacing: 24) {
    StepBar(step: .choose)
    StepBar(step: .review)
    StepBar(step: .space).environment(\.installerFlavour, .omarchy)
  }
  .padding(40)
  .frame(width: 800)
  .background(InstallerTheme.window)
}
