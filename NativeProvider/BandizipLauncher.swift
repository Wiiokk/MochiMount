import Foundation

enum BandizipArchive: String {
    case extract = "bandizipExtract"
    case compress = "bandizipCompress"

    static let serviceName = "app.kcloudplus.desktop.location.provider.bandizip"

    var arguments: [String] {
        switch self {
        case .extract: return ["bx", "-target:auto", "-aou"]
        case .compress: return ["bc", "-fmt:zip"]
        }
    }
}

@objc(MochiMountBandizipLauncher)
protocol BandizipLauncher {
    func launch(_ action: String, paths: [String], reply: @escaping (NSError?) -> Void)
}
