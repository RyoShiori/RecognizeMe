// SPDX-License-Identifier: GPL-3.0-only
//
//  DualVerdictCoordinator.swift
//  RecognizeMe
//
//  Dual-Verdict agreement gate:
//    - Matching module produces independent `MatcherDecision` (derived purely from discrete
//      `UserIdentityConfidence` + raw quality + anti-spoofing consistency).
//    - Independent Adjudication module produces `Result<OperationOutcome, OutcomeUnavailable>`
//      via `lookUpOutcome(operationID:)`.
//    - Unlock succeeds if and only if both agree:
//        1. `matcherDecision.matched == true`
//        2. `matcherDecision.antiSpoofingVerified == true`
//        3. `adjudicatorOutcome == .success(.unlocked(receipt, _))`
//        4. `matcherDecision.matchedUserID == receipt.userID`
//    - Any disagreement, block, noMatch, spoofSuspected, or `OutcomeUnavailable` fails closed.
//

import Foundation

/// Reason a dual-verdict unlock request was rejected (fail-closed).
nonisolated enum DualVerdictRejectionReason: Equatable, Sendable {
    case matcherRejected(String)
    case adjudicatorNoMatch(LockoutStateChange)
    case adjudicatorBlocked(UnlockBlockReason)
    case adjudicatorSpoofSuspected(LockoutStateChange)
    case adjudicatorUnavailable(OutcomeUnavailable)
    /// Explicit dual-verdict disagreement: one side accepted while the other refused -> FAIL-CLOSED!
    case verdictDisagreement(matcherMatched: Bool, adjudicatorUnlocked: Bool, detail: String)
}

/// Final dual-verdict unlock decision emitted to `AuthenticationSession` callers.
/// Contains ZERO calibrated floating-point probabilities!
nonisolated enum DualVerdictResult: Equatable, Sendable {
    case unlocked(
        userID: UUID,
        operationID: UUID,
        discreteConfidence: UserIdentityConfidence,
        antiSpoofingVerified: Bool,
        receipt: UnlockAuthorizationReceipt
    )
    case rejected(
        operationID: UUID,
        discreteConfidence: UserIdentityConfidence,
        reason: DualVerdictRejectionReason
    )

    var isUnlocked: Bool {
        if case .unlocked = self { return true }
        return false
    }
}

/// Stateless dual-verdict agreement resolver.
nonisolated enum DualVerdictCoordinator {
    static func resolve(
        matcherDecision: MatcherDecision,
        adjudicatorLookup: Result<OperationOutcome, OutcomeUnavailable>
    ) -> DualVerdictResult {
        let opID = matcherDecision.operationID
        let tier = matcherDecision.discreteConfidence

        // 1. Adjudicator unreachable / notRecorded / inFlight -> strictly fail-closed.
        let outcome: OperationOutcome
        switch adjudicatorLookup {
        case .success(let recorded):
            outcome = recorded
        case .failure(let unavailable):
            return .rejected(
                operationID: opID,
                discreteConfidence: tier,
                reason: .adjudicatorUnavailable(unavailable)
            )
        }

        // 2. Compare both independent verdicts — ANY disagreement immediately rejects (fail-closed).
        switch (matcherDecision.matched, outcome) {
        case (true, .unlocked(let receipt, _)):
            // Verify userID identity match + anti-spoof agreement across both sides.
            guard matcherDecision.antiSpoofingVerified,
                  let matchedUser = matcherDecision.matchedUserID,
                  matchedUser == receipt.userID else {
                return .rejected(
                    operationID: opID,
                    discreteConfidence: tier,
                    reason: .verdictDisagreement(
                        matcherMatched: true,
                        adjudicatorUnlocked: true,
                        detail: "User ID or anti-spoof verification mismatch between matcher and adjudicator."
                    )
                )
            }
            return .unlocked(
                userID: receipt.userID,
                operationID: opID,
                discreteConfidence: tier,
                antiSpoofingVerified: true,
                receipt: receipt
            )

        case (true, .unlockBlocked(let reason)):
            return .rejected(
                operationID: opID,
                discreteConfidence: tier,
                reason: .verdictDisagreement(
                    matcherMatched: true,
                    adjudicatorUnlocked: false,
                    detail: "Matcher matched, adjudicator refused unlock (blocked: \(reason.rawValue))."
                )
            )

        case (true, .noMatch):
            return .rejected(
                operationID: opID,
                discreteConfidence: tier,
                reason: .verdictDisagreement(
                    matcherMatched: true,
                    adjudicatorUnlocked: false,
                    detail: "Matcher matched, adjudicator returned noMatch."
                )
            )

        case (true, .spoofSuspected):
            return .rejected(
                operationID: opID,
                discreteConfidence: tier,
                reason: .verdictDisagreement(
                    matcherMatched: true,
                    adjudicatorUnlocked: false,
                    detail: "Matcher matched, adjudicator flagged spoofSuspected."
                )
            )

        case (false, .unlocked):
            return .rejected(
                operationID: opID,
                discreteConfidence: tier,
                reason: .verdictDisagreement(
                    matcherMatched: false,
                    adjudicatorUnlocked: true,
                    detail: "Adjudicator unlocked, matcher rejected -> fail-closed rejection."
                )
            )

        case (false, .spoofSuspected(let change)):
            return .rejected(
                operationID: opID,
                discreteConfidence: tier,
                reason: .adjudicatorSpoofSuspected(change)
            )

        case (false, .unlockBlocked(let reason)):
            return .rejected(
                operationID: opID,
                discreteConfidence: tier,
                reason: .adjudicatorBlocked(reason)
            )

        case (false, .noMatch(let change)):
            if let reason = matcherDecision.failureReason {
                return .rejected(
                    operationID: opID,
                    discreteConfidence: tier,
                    reason: .matcherRejected(reason)
                )
            }
            return .rejected(
                operationID: opID,
                discreteConfidence: tier,
                reason: .adjudicatorNoMatch(change)
            )
        }
    }
}
