/// The names Messages shows for its send effects.
enum MessageEffect {
    private static let names = [
        "invisibleink": "invisible_ink", "impact": "slam", "loud": "loud", "gentle": "gentle",
        "CKEchoEffect": "echo", "CKSpotlightEffect": "spotlight", "CKHappyBirthdayEffect": "balloons",
        "CKConfettiEffect": "confetti", "CKHeartEffect": "love", "CKLasersEffect": "lasers",
        "CKFireworksEffect": "fireworks", "CKSparklesEffect": "celebration",
    ]

    static func name(_ identifier: String?) -> String? {
        identifier?.split(separator: ".").last.flatMap { names[String($0)] }
    }
}
