//  TestTranscript.swift
//  tca-kit
//
//  Created by Amit Sen on 2024-12-19.
//  © 2024 Coding With Amit. All rights reserved.

import Foundation

// MARK: - Test Transcript

/// A transcript of test steps for debugging and documentation
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
public struct TestTranscript<State, Action> {
    public let steps: [TestStep<State, Action>]

    public init(steps: [TestStep<State, Action>]) {
        self.steps = steps
    }

    /// Returns a human-readable description of the test transcript
    public var description: String {
        var result = "Test Transcript:\n"
        for (index, step) in steps.enumerated() {
            result += "\(index + 1). \(step.description)\n"
        }
        return result
    }
}

// MARK: - Test Step

/// A single step in a test transcript
@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
public struct TestStep<State, Action> {
    public enum StepType {
        case send
        case receive
    }

    public let type: StepType
    public let action: Action
    public let previousState: State
    public let newState: State
    public let timestamp: Date

    public init(
        type: StepType,
        action: Action,
        previousState: State,
        newState: State,
        timestamp: Date
    ) {
        self.type = type
        self.action = action
        self.previousState = previousState
        self.newState = newState
        self.timestamp = timestamp
    }

    /// Returns a human-readable description of this test step
    public var description: String {
        let actionType = type == .send ? "Send" : "Receive"
        return "\(actionType) \(action) - State: \(previousState) → \(newState)"
    }
}
