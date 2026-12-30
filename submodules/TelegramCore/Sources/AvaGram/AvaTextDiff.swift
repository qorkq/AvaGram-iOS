// SPDX-License-Identifier: GPL-2.0-or-later
// Adapted on 2026-12-30 from Jerkgram-iOS v1.3.1, Jerkgram contributors.
// https://github.com/jerkgram/Jerkgram-iOS/blob/9310c218dcab1a28bced9382088135b43ee646e9/submodules/JerkgramCore/Sources/JerkgramTextDiff.swift
// AvaGram compares whole words and individual symbols, trims the common ends
// before allocating a bounded LCS table and returns ranges in both inputs.
import Foundation

/// UTF-16 ranges for UIKit. Each range starts and ends on a Character boundary.
public struct AvaTextDiff: Equatable, Sendable {
    public let removed: [NSRange]
    public let added: [NSRange]

    private struct Token {
        let value: Substring
        let offset: Int
    }

    private static func tokens(_ text: String) -> [Token] {
        var result: [Token] = []
        var cursor = text.startIndex
        var offset = 0
        while cursor < text.endIndex {
            let start = cursor
            let word = text[cursor].isLetter || text[cursor].isNumber
            text.formIndex(after: &cursor)
            if word {
                while cursor < text.endIndex, text[cursor].isLetter || text[cursor].isNumber {
                    text.formIndex(after: &cursor)
                }
            }
            let part = text[start ..< cursor]
            result.append(Token(value: part, offset: offset))
            offset += part.utf16.count
        }
        // Sentinel supplies the upper UTF-16 boundary, including the empty case.
        result.append(Token(value: text[cursor...], offset: offset))
        return result
    }

    /// Ignore common prefixes and suffixes even for very long messages. On a
    /// wholesale rewrite highlight the changed block rather than stall scrolling.
    public static func compare(old: String, new: String) -> AvaTextDiff {
        guard old != new else { return AvaTextDiff(removed: [], added: []) }
        let a = tokens(old)
        let b = tokens(new)
        var start = 0
        var endA = a.count - 1
        var endB = b.count - 1
        while start < min(endA, endB), a[start].value == b[start].value { start += 1 }
        while start < min(endA, endB), a[endA - 1].value == b[endB - 1].value {
            endA -= 1
            endB -= 1
        }

        func range(_ tokens: [Token], _ from: Int, _ to: Int) -> NSRange {
            NSRange(location: tokens[from].offset, length: tokens[to].offset - tokens[from].offset)
        }
        let oldCount = endA - start
        let newCount = endB - start
        guard oldCount > 0, newCount > 0, oldCount <= 250_000 / newCount else {
            return AvaTextDiff(removed: oldCount == 0 ? [] : [range(a, start, endA)],
                               added: newCount == 0 ? [] : [range(b, start, endB)])
        }
        let width = newCount + 1
        // At most 500 matched tokens in the shorter side under this budget.
        // Interning values keeps long URLs and repeated words out of the DP loop.
        var symbols: [Substring: Int] = [:]
        func symbol(_ token: Token) -> Int {
            if let value = symbols[token.value] { return value }
            let value = symbols.count
            symbols[token.value] = value
            return value
        }
        let lhs = a[start ..< endA].map(symbol)
        let rhs = b[start ..< endB].map(symbol)
        var table = [UInt16](repeating: 0, count: (oldCount + 1) * width)
        for i in (0 ..< oldCount).reversed() {
            for j in (0 ..< newCount).reversed() {
                let cell = i * width + j
                table[cell] = lhs[i] == rhs[j]
                    ? table[cell + width + 1] + 1
                    : max(table[cell + width], table[cell + 1])
            }
        }
        var removed: [NSRange] = []
        var added: [NSRange] = []
        var i = 0
        var j = 0
        while i < oldCount || j < newCount {
            let before = i
            let after = j
            while i < oldCount || j < newCount {
                if i < oldCount, j < newCount, lhs[i] == rhs[j] { break }
                let cell = i * width + j
                if j < newCount, i == oldCount || table[cell + 1] >= table[cell + width] {
                    j += 1
                } else {
                    i += 1
                }
            }
            if before < i { removed.append(range(a, start + before, start + i)) }
            if after < j { added.append(range(b, start + after, start + j)) }
            if i < oldCount && j < newCount { i += 1; j += 1 }
        }
        return AvaTextDiff(removed: removed, added: added)
    }
}
