import Foundation
import AVFoundation
import VideoToolbox

/// Colour tags written into every video Takeshot makes. Frames are captured
/// and rendered in sRGB, whose primaries are Rec. 709's; tagging the file
/// tells players not to guess (untagged files shift colour in browsers).
enum VideoColor {
    static let rec709: [String: Any] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ]

    /// True when VideoToolbox lists a hardware encoder for `codec`.
    static func hasHardwareEncoder(_ codec: CMVideoCodecType) -> Bool {
        var list: CFArray?
        guard VTCopyVideoEncoderList(nil, &list) == noErr, let encoders = list as? [[String: Any]] else { return false }
        return encoders.contains { info in
            (info[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value == codec
                && (info[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool ?? false)
        }
    }
}
