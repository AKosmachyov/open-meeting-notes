import Foundation

@main struct ProcessSelectionGateCheck {
    static func main() {
        let gate = ProcessSelectionGate()
        precondition(gate.isOpen() && gate.suppressedCount() == 0)
        gate.close()
        precondition(!gate.isOpen())
        gate.recordSuppressed()
        gate.recordSuppressed()
        gate.close()
        precondition(!gate.isOpen() && gate.suppressedCount() == 2)
        print("Process selection gate checks passed")
    }
}
