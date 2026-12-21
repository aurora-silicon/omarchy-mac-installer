// SPDX-License-Identifier: MIT
import Foundation
import Testing

@testable import AuroraFirmware

struct DisplayCalibrationFirmwareTests {
  private func der(_ tag: UInt8, _ body: Data) -> Data {
    if body.count < 0x80 {
      return Data([tag, UInt8(body.count)]) + body
    }
    let length = withUnsafeBytes(of: UInt64(body.count).bigEndian) { Data($0) }.drop { $0 == 0 }
    return Data([tag, 0x80 | UInt8(length.count)]) + length + body
  }

  private func im4p(_ kind: String, _ payload: Data) -> Data {
    der(
      0x30,
      der(0x16, Data("IM4P".utf8)) + der(0x16, Data(kind.utf8)) + der(0x16, Data("1.0".utf8))
        + der(0x04, payload))
  }

  private func img4(_ kind: String, _ payload: Data) -> Data {
    der(0x30, der(0x16, Data("IMG4".utf8)) + im4p(kind, payload))
  }

  private func comb(_ inner: Data) -> Data {
    let fdrd = der(0x30, der(0x16, Data("fdrd".utf8)) + der(0x04, inner))
    let secb = der(0x30, der(0x16, Data("secb".utf8)) + der(0x04, Data("synthetic-trust".utf8)))
    return der(0x30, der(0x16, Data("comb".utf8)) + fdrd + secb)
  }

  @Test func extractsADCLFromIMG4AndComb() throws {
    let payload = Data("LCDA".utf8) + Data([0, 0, 3, 0, 4, 0, 0, 0]) + Data("synthetic-adcl".utf8)
    #expect(try DisplayCalibrationFirmware.extractADCL(img4("ADCL", payload)) == payload)
    #expect(try DisplayCalibrationFirmware.extractADCL(comb(img4("ADCL", payload))) == payload)
    #expect(throws: (any Error).self) {
      try DisplayCalibrationFirmware.extractADCL(img4("BWCl", payload))
    }
    #expect(throws: (any Error).self) {
      try DisplayCalibrationFirmware.extractADCL(img4("ADCL", Data("NOTLCDA012345".utf8)))
    }
  }

  @Test func extractsDCfgFromIMG4AndComb() throws {
    let payload = der(0x30, der(0x02, Data("gfCf".utf8)) + der(0x04, Data("synthetic-dcfg".utf8)))
    #expect(try DisplayCalibrationFirmware.extractDCfg(img4("dCfg", payload)) == payload)
    #expect(try DisplayCalibrationFirmware.extractDCfg(comb(img4("dCfg", payload))) == payload)
    #expect(throws: (any Error).self) {
      try DisplayCalibrationFirmware.extractDCfg(img4("ADCL", payload))
    }
    #expect(throws: (any Error).self) {
      try DisplayCalibrationFirmware.extractDCfg(img4("dCfg", Data("not-der".utf8)))
    }
  }

  @Test func extractsDvenIM4P() throws {
    let payload = Data("LCDA".utf8) + Data([0, 0, 3, 0, 4, 0, 0, 0]) + Data("synthetic-dven".utf8)
    #expect(
      try DisplayCalibrationFirmware.extractVendorCalibration(im4p("dven", payload)) == payload)
    #expect(throws: (any Error).self) {
      try DisplayCalibrationFirmware.extractVendorCalibration(im4p("krnl", payload))
    }
    #expect(throws: (any Error).self) {
      try DisplayCalibrationFirmware.extractVendorCalibration(
        im4p("dven", Data("BAD!0123456789".utf8)))
    }
  }
}
