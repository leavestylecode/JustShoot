import Foundation

enum FilmPreset: String, CaseIterable, Identifiable, Sendable {
    case fujiRawVelvia, fujiRawASTIA, fujiRawClassicChrome, fujiRawClassicNeg, fujiRawACROS
    case fujiC200
    case fujiPro400H
    case fujiProvia100F
    case kodakPortra400
    case kodakGold200, kodakEktar100, kodakPortra800
    case fujiSuperiaXTRA400, fujiVelvia50, fujiSlideProvia100F
    case kodakKodachrome64, kodakTriX400, ilfordHP5Plus400, kodakTMax100

    var id: String { rawValue }

    /// Old recipes still resolve every case. Only this canonical preset may start a new capture.
    var selectablePreset: Self? {
        switch self {
        case .fujiRawASTIA, .fujiSuperiaXTRA400, .kodakPortra800, .kodakTMax100,
             .fujiRawVelvia, .fujiVelvia50:
            nil
        case .fujiSlideProvia100F:
            .fujiProvia100F
        default:
            self
        }
    }
}
