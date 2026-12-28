import Foundation
import ImageIO

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

enum AdaptiveImageGlyphContentValidator {
  static let maximumRepresentationCount = 8
  static let maximumRepresentationPixelDimension = 1_024
  static let maximumCumulativePixelCount = 1_048_576

  struct ValidationResult: Sendable {
    let isValid: Bool
    let contentIdentifier: String?
    let accessibilityDescription: String?
  }

  static func accepts(_ imageContent: Data) -> Bool {
    validate(imageContent).isValid
  }

  static func validate(_ imageContent: Data) -> ValidationResult {
    let invalid = ValidationResult(
      isValid: false,
      contentIdentifier: nil,
      accessibilityDescription: nil)
    guard !imageContent.isEmpty else { return invalid }
    guard imageContent.count <= AdaptiveImageGlyphForge.maximumImageContentByteCount else {
      return invalid
    }

    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(imageContent as CFData, options) else {
      return invalid
    }
    guard
      let sourceType = CGImageSourceGetType(source),
      sourceType as String == NSAdaptiveImageGlyph.contentType.identifier
    else {
      return invalid
    }

    let count = CGImageSourceGetCount(source)
    guard (1 ... maximumRepresentationCount).contains(count) else { return invalid }

    var totalPixels = 0
    var contentIdentifier: String?
    var accessibilityDescription: String?
    for index in 0 ..< count {
      guard
        let properties = CGImageSourceCopyPropertiesAtIndex(
          source, index, options) as? [CFString: Any],
        let dimensions = pixelDimensions(from: properties),
        let nextTotal = addingPixels(
          width: dimensions.width, height: dimensions.height, to: totalPixels),
        nextTotal <= maximumCumulativePixelCount
      else {
        return invalid
      }
      if index == 0,
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
      {
        if let documentName = tiff[kCGImagePropertyTIFFDocumentName] as? String {
          let trimmedIdentifier = documentName.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmedIdentifier.isEmpty {
            contentIdentifier = trimmedIdentifier
          }
        }
        accessibilityDescription = AdaptiveImageGlyphForge.normalizedAccessibilityDescription(
          tiff[kCGImagePropertyTIFFImageDescription] as? String)
      }
      totalPixels = nextTotal
    }
    return ValidationResult(
      isValid: true,
      contentIdentifier: contentIdentifier,
      accessibilityDescription: accessibilityDescription)
  }

  static func integralPixelDimension(
    _ value: Any?,
    maximumDimension: Int = maximumRepresentationPixelDimension
  ) -> Int? {
    guard maximumDimension >= 1 else { return nil }
    guard let number = value as? NSNumber else { return nil }
    guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    let raw = number.doubleValue
    guard
      raw.isFinite,
      raw.rounded(.towardZero) == raw,
      let integer = Int(exactly: raw),
      (1 ... maximumDimension).contains(integer)
    else {
      return nil
    }
    return integer
  }

  static func pixelDimensions(
    from properties: [CFString: Any],
    maximumDimension: Int = maximumRepresentationPixelDimension
  ) -> (width: Int, height: Int)? {
    guard
      let width = integralPixelDimension(
        properties[kCGImagePropertyPixelWidth],
        maximumDimension: maximumDimension),
      let height = integralPixelDimension(
        properties[kCGImagePropertyPixelHeight],
        maximumDimension: maximumDimension)
    else {
      return nil
    }
    return (width, height)
  }

  static func addingPixels(width: Int, height: Int, to total: Int) -> Int? {
    let (area, areaOverflow) = width.multipliedReportingOverflow(by: height)
    guard !areaOverflow else { return nil }
    let (sum, sumOverflow) = total.addingReportingOverflow(area)
    guard !sumOverflow else { return nil }
    return sum
  }
}
