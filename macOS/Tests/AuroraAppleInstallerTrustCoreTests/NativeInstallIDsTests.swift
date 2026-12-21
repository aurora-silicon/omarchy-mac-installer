#if os(macOS)
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class NativeInstallIDsTests: XCTestCase {
    private let image = NativeOSPartitionPlan.ImageIDs(
      espSerial: "1234-ABCD", bootUUID: "b0000000-0000-4000-8000-00000000000b",
      rootUUID: "a0000000-0000-4000-8000-00000000000a")
    private let plan = String(repeating: "ab", count: 32)

    func testEachInstallationGetsItsOwnIDsAndAResumeTheSameOnes() {
      let stub = "C3D7B2B0-6F1E-4A8E-9C55-0123456789AB"
      let first = NativeInstallIDs(stubUUID: stub, planDigest: plan)
      XCTAssertEqual(first, NativeInstallIDs(stubUUID: stub.lowercased(), planDigest: plan))
      let other = NativeInstallIDs(
        stubUUID: "C3D7B2B0-6F1E-4A8E-9C55-0123456789AC", planDigest: plan)
      XCTAssertNotEqual(first.espSerial, other.espSerial)
      XCTAssertNotEqual(first.bootUUID, other.bootUUID)
      XCTAssertNotEqual(first.rootUUID, other.rootUUID)
      XCTAssertNotEqual(first.bootUUID, first.rootUUID)
      for value in [first.bootUUID, first.rootUUID] {
        XCTAssertNotNil(
          value.range(
            of: #"\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z"#,
            options: .regularExpression), value)
      }
      XCTAssertNotNil(
        first.espSerial.range(of: #"\A[0-9A-F]{4}-[0-9A-F]{4}\z"#, options: .regularExpression))
      XCTAssertEqual(
        first.newfsVolumeID, "0x" + first.espSerial.replacingOccurrences(of: "-", with: ""))
    }

    func testAPayloadVolumeIDReadsAsTheSerialLinuxShows() {
      XCTAssertEqual(NativeInstallIDs.serial(volumeID: "0x1234ABCD"), "1234-ABCD")
      XCTAssertEqual(NativeInstallIDs.serial(volumeID: "b2c3d4"), "00B2-C3D4")
      for bad in ["", "0x", "123456789", "0xZZ", "-1"] {
        XCTAssertNil(NativeInstallIDs.serial(volumeID: bad), bad)
      }
    }

    func testTheFirstBootDocumentNamesThisInstallationsPartitionsAndIDs() throws {
      let own = NativeInstallIDs(stubUUID: "C3D7B2B0-6F1E-4A8E-9C55-0123456789AB", planDigest: plan)
      let document = try own.document(
        image: image, bootPartitionUUID: "11111111-2222-4333-8444-555555555555",
        rootPartitionUUID: "66666666-7777-4888-9999-AAAAAAAAAAAA")
      XCTAssertEqual(
        String(decoding: document, as: UTF8.self),
        """
        format=1
        image_esp_serial=1234-ABCD
        esp_serial=\(own.espSerial)
        image_boot_uuid=b0000000-0000-4000-8000-00000000000b
        image_root_uuid=a0000000-0000-4000-8000-00000000000a
        boot_partuuid=11111111-2222-4333-8444-555555555555
        root_partuuid=66666666-7777-4888-9999-aaaaaaaaaaaa
        boot_uuid=\(own.bootUUID)
        root_uuid=\(own.rootUUID)

        """)
      XCTAssertThrowsError(
        try own.document(
          image: image, bootPartitionUUID: "11111111-2222-4333-8444-555555555555",
          rootPartitionUUID: "11111111-2222-4333-8444-555555555555"))
      XCTAssertThrowsError(
        try own.document(
          image: image, bootPartitionUUID: "not-a-uuid",
          rootPartitionUUID: "66666666-7777-4888-9999-aaaaaaaaaaaa"))
    }
  }
#endif
