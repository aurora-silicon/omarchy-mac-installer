#if os(macOS)
  import AppKit
  import AuroraAppleInstallerTrustCore
  import AuroraInstallerUXCore
  import SwiftUI
  import XCTest
  @testable import AuroraAppleInstallerApp

  @MainActor
  final class InstallerPageLayoutTests: XCTestCase {
    private func containsPageScroll(_ view: NSView) -> Bool {
      view is NSScrollView || view.subviews.contains(where: containsPageScroll)
    }

    func testInstallerPageHasNoScrollContainerAtBothSupportedHeights() {
      for height: CGFloat in [580, 680] {
        let root = InstallerPageLayout {
          InstallerMasthead(device: .simulation)
        } content: {
          VStack(spacing: 20) {
            Text("Choose space for Aurora")
            DiskBar(
              macOSBytes: 272_000_000_000, auroraBytes: 128_000_000_000,
              unallocatedBytes: 48_000_000_000, otherAllocatedBytes: 64_000_000_000)
          }
        } actions: {
          Button("Install Aurora", action: {})
        }
        let view = NSHostingView(rootView: root)
        view.frame = CGRect(x: 0, y: 0, width: 840, height: height)
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(containsPageScroll(view))
      }
    }

    /// Frames read from GeometryReader during layout, in the page's space.
    @MainActor final class Frames {
      var values: [String: CGRect] = [:]
      func record(_ name: String, _ frame: CGRect) { values[name] = frame }
      subscript(_ name: String) -> CGRect { values[name] ?? .null }
    }

    private func laidOut<V: View>(_ root: V, width: CGFloat, height: CGFloat) -> NSHostingView<V> {
      let view = NSHostingView(rootView: root)
      let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless],
        backing: .buffered, defer: false)
      window.contentView = view
      view.frame = CGRect(x: 0, y: 0, width: width, height: height)
      view.layoutSubtreeIfNeeded()
      return view
    }

    private func size<V: View>(_ root: V) -> CGSize {
      NSHostingView(rootView: root).fittingSize
    }

    /// Developer mode's badge sits inline beside the channel pill on the
    /// masthead's single row without wrapping or colliding with content below.
    func testDeveloperModeBadgeSitsUnderTheTitleAtEveryTitleLength() {
      let column = InstallerPageLayout<EmptyView, EmptyView, EmptyView>.columnWidth
      let badge = size(DeveloperModeBadge(onTurnOff: {}).fixedSize())
      XCTAssertLessThan(badge.width, column)
      for distribution in AuroraDistribution.allCases {
        for channel: ReleaseChannel? in [nil, .testing] {
          let plain = size(
            InstallerMasthead(distribution: distribution, device: .simulation, channel: channel)
              .frame(width: column))
          let badged = size(
            InstallerMasthead(distribution: distribution, device: .simulation, channel: channel)
              .environment(\.developerModeTurnOff, {})
              .frame(width: column))
          XCTAssertEqual(badged.height, plain.height, accuracy: 2, "\(distribution.title)")

          let frames = Frames()
          let page = InstallerPageLayout {
            InstallerMasthead(distribution: distribution, device: .simulation, channel: channel)
              .background(
                GeometryReader { proxy in
                  let _ = frames.record("masthead", proxy.frame(in: .named("page")))
                  Color.clear
                })
          } content: {
            Text("Choose space for Aurora").font(InstallerTheme.title)
              .background(
                GeometryReader { proxy in
                  let _ = frames.record("content", proxy.frame(in: .named("page")))
                  Color.clear
                })
          } actions: {
            Button("Install Aurora", action: {})
          }
          .environment(\.developerModeTurnOff, {})
          .coordinateSpace(.named("page"))
          _ = laidOut(page, width: 800, height: 580)
          XCTAssertEqual(frames["masthead"].height, badged.height, accuracy: 1)
          XCTAssertGreaterThanOrEqual(
            frames["content"].minY, frames["masthead"].maxY, "\(distribution.title)")
        }
      }
    }

    /// A failure is one group in the middle of the page: as much room above
    /// it as below, and its button right under its text, at the smallest,
    /// default and a large window.
    func testAFailurePageIsCentredWithItsButtonUnderTheText() {
      let failure = FailureDisplay(
        headline: PlainLanguage.stubOverrideRefusedHeadline,
        plainDetail:
          "macOS stub 27.2 is not one this Mac’s policy knows. Choose one of: macOS 13.5 (22G74). The disk wasn’t changed.",
        technicalDetail: "stub-override: unknown", remedy: PlainLanguage.stubOverrideRefusedRemedy)
      XCTAssertEqual(OnePageInstallerView.contentAlignment(for: .failed(failure)), .center)
      XCTAssertTrue(OnePageInstallerView.showsActionsInline(for: .failed(failure)))
      for (width, height): (CGFloat, CGFloat) in [(800, 580), (840, 680), (1200, 900)] {
        let frames = Frames()
        let page = InstallerPageLayout(showsFooter: false, contentAlignment: .center) {
          InstallerMasthead(distribution: .debian, device: .simulation)
            .background(
              GeometryReader { proxy in
                let _ = frames.record("masthead", proxy.frame(in: .named("page")))
                Color.clear
              })
        } content: {
          InstallerMessage(
            symbol: "xmark.octagon.fill", tint: InstallerTheme.danger,
            headline: failure.headline, lines: PlainLanguage.messageLines(failure.plainDetail),
            remedy: PlainLanguage.messageLines(failure.remedy ?? "")
          ) {
            InstallerDetailsButton(title: "Details", text: failure.technicalDetail ?? "")
              .background(
                GeometryReader { proxy in
                  let _ = frames.record("details", proxy.frame(in: .named("page")))
                  Color.clear
                })
          } actions: {
            Button(PlainLanguage.checkAgain, action: {})
              .background(
                GeometryReader { proxy in
                  let _ = frames.record("button", proxy.frame(in: .named("page")))
                  Color.clear
                })
          }
          .background(
            GeometryReader { proxy in
              let _ = frames.record("message", proxy.frame(in: .named("page")))
              Color.clear
            })
        } actions: {
          EmptyView()
        }
        .coordinateSpace(.named("page"))
        _ = laidOut(page, width: width, height: height)
        let message = frames["message"]
        let above = message.minY - frames["masthead"].maxY
        let below = height - message.maxY
        XCTAssertEqual(above, below, accuracy: Space.xl, "\(width)x\(height)")
        XCTAssertLessThanOrEqual(
          frames["button"].minY - frames["details"].maxY, Space.xl + 1, "\(width)x\(height)")
        // The group sits on the page's centre line: the text column inside it
        // is capped at InstallerMessage.textWidth, and the Details and action
        // buttons line up under its middle.
        for name in ["details", "button"] {
          XCTAssertEqual(
            frames[name].midX, message.midX, accuracy: 1, "\(name) \(width)x\(height)")
        }
      }
    }

    /// Short pages sit in the middle with their buttons under them; pages
    /// with a disk layout or a list of steps keep reading from the top.
    func testShortPagesAreCentredAndLongPagesReadFromTheTop() {
      let failure = FailureDisplay(headline: "Couldn’t check this Mac", plainDetail: "Try again.")
      let done = CompletionDisplay(
        nextAction: .continueInstallation, headline: "Done", subheadline: "Quit the installer.",
        verified: [], handoff: nil)
      let installing = InstallerSessionPhase.installing(
        InstallProgressDisplay(
          phaseTitle: "Writing boot files…", stepIndex: 0, stepFractions: [0],
          stepLabels: ["Write"], feed: [], degraded: false, startedAt: Date()))
      for phase: InstallerSessionPhase in [
        .inspecting, installing, .unsupported(failure), .failed(failure), .done(done),
      ] {
        XCTAssertEqual(OnePageInstallerView.contentAlignment(for: phase), .center, "\(phase)")
      }
      for phase: InstallerSessionPhase in [.unsupported(failure), .failed(failure), .done(done)] {
        XCTAssertTrue(OnePageInstallerView.showsActionsInline(for: phase), "\(phase)")
      }
      XCTAssertFalse(OnePageInstallerView.showsActionsInline(for: installing))
      XCTAssertFalse(OnePageInstallerView.showsActionsInline(for: .inspecting))
    }

    func testSizePromptUsesAnExplicitApplyAndPreservesTheExactExistingSize() {
      var input = DiskSizeInput()
      let exact: UInt64 = 128_123_456_789
      input.begin(bytes: exact, minimum: 32_000_000_000, maximum: 192_000_000_000)
      XCTAssertEqual(input.text, "128")
      XCTAssertEqual(input.requestedBytes, exact)
      input.text = "193"
      XCTAssertNil(input.requestedBytes)
      XCTAssertNotNil(input.validationMessage)
      input.cancel()
      XCTAssertFalse(input.isEditing)
      XCTAssertEqual(input.text, "128")
    }
  }
#endif
