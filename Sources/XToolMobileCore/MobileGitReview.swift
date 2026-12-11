import Foundation

public enum MobileGitReview {
    public struct Line: Identifiable, Sendable {
        public let id: Int
        public let prefix: Character
        public let text: String
    }

    /// This is a bounded text preview, not a Git patch or a merge engine.
    public static func diff(before: String, after: String) -> [Line]? {
        let prior = before.split(separator: "\n", omittingEmptySubsequences: false)
        let next = after.split(separator: "\n", omittingEmptySubsequences: false)
        guard prior.count + next.count <= 1_600 else { return nil }
        let changes = next.difference(from: prior)
        var removals = Set<Int>(), inserts = Set<Int>()
        for change in changes {
            switch change {
            case .remove(let offset, _, _): removals.insert(offset)
            case .insert(let offset, _, _): inserts.insert(offset)
            }
        }
        var result: [Line] = []
        var previousIndex = 0, nextIndex = 0
        func append(_ prefix: Character, _ line: Substring) {
            result.append(Line(id: result.count, prefix: prefix, text: String(line)))
        }
        while previousIndex < prior.count || nextIndex < next.count {
            if previousIndex < prior.count && (removals.contains(previousIndex) || nextIndex == next.count) {
                append("-", prior[previousIndex]); previousIndex += 1
            } else if nextIndex < next.count && (inserts.contains(nextIndex) || previousIndex == prior.count) {
                append("+", next[nextIndex]); nextIndex += 1
            } else {
                append(" ", prior[previousIndex]); previousIndex += 1; nextIndex += 1
            }
        }
        return result
    }

    public static func validateBranch(_ branch: String) throws {
        guard !branch.isEmpty, branch.utf8.count <= 128, !branch.hasPrefix("-"), branch != "HEAD",
              !branch.contains(".."), !branch.contains("@{"),
              branch.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".") && !$0.hasSuffix(".lock") &&
                      $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }
              }) else {
            throw MobileProjectBuildError.invalid("Use a branch name like feature/my-change with letters, digits, dots, dashes, or underscores.")
        }
    }

    public static func validatePush(baseCommit: String, branchHead: String, isDefaultBranch: Bool,
                                    isProtected: Bool, creatingBranch: Bool) throws {
        guard baseCommit == branchHead else {
            throw MobileProjectBuildError.invalid("The remote branch moved. Pull, resolve any conflicts, then review your changes again.")
        }
        guard creatingBranch || (!isDefaultBranch && !isProtected) else {
            throw MobileProjectBuildError.invalid("Push to a new feature branch instead of updating the default or a protected branch.")
        }
    }
}
