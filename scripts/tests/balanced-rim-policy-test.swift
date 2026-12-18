import Foundation

@main
struct BalancedRimPolicyChecks {
    static func main() {
        precondition(BalancedRimGeometry.defaultThickness == 9)
        precondition(BalancedRimGeometry.defaultRadius == 18)
        precondition(BalancedRimGeometry.solidBlur == 0.7)
        precondition(BalancedRimGeometry.thickness(-1) == 1)
        precondition(BalancedRimGeometry.thickness(100) == 18)
        precondition(BalancedRimGeometry.radius(-1) == 0)
        precondition(BalancedRimGeometry.radius(100) == 40)
        precondition(BalancedRimGeometry.radius(.nan) == 18)
        var gate = BalancedRimSpeechGate()
        precondition(gate.update(level: 0.2, now: 0) == .silent)
        precondition(gate.update(level: 0.2, now: 0.079) == .silent)
        precondition(gate.update(level: 0.2, now: 0.081) == .speaking)
        precondition(gate.update(level: 0.01, now: 0.1) == .speaking)
        precondition(gate.update(level: 0.2, now: 0.2) == .speaking)
        precondition(gate.update(level: 0.01, now: 0.25) == .speaking)
        precondition(gate.update(level: 0.01, now: 0.599) == .speaking)
        precondition(gate.update(level: 0.01, now: 0.601) == .silent)
        gate.reset()
        precondition(gate.state == .silent)
        precondition(BalancedRimMotion.feedbackDwell(for: .inputted, soundDuration: 2.1) == 2.1)
        precondition(BalancedRimMotion.feedbackDwell(for: .error, soundDuration: nil) == 1.8)
        precondition(BalancedRimMotion.cueEnergy(elapsed: 0, duration: 1.4) == 1)
        precondition(BalancedRimMotion.cueEnergy(elapsed: 1.4, duration: 1.4) == 0)
        print("Balanced Rim policy checks passed")
    }
}
