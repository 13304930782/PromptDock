import Foundation

enum PromptSearchService {
    static func results(
        in prompts: [Prompt],
        query proposedQuery: String,
        locale: Locale = .autoupdatingCurrent,
        limit: Int? = nil
    ) -> [Prompt] {
        let query = proposedQuery.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !query.isEmpty else { return [] }

        if let limit, limit <= 0 { return [] }

        var matches: [RankedPrompt] = []
        if let limit {
            matches.reserveCapacity(limit)
        }

        for prompt in prompts {
            guard let rank = rank(prompt, query: query) else {
                continue
            }
            let candidate = RankedPrompt(prompt: prompt, rank: rank)

            if let limit {
                let insertionIndex = matches.firstIndex {
                    isOrderedBefore(candidate, $0, locale: locale)
                } ?? matches.endIndex
                matches.insert(candidate, at: insertionIndex)
                if matches.count > limit {
                    matches.removeLast()
                }
            } else {
                matches.append(candidate)
            }
        }

        if limit == nil {
            matches.sort {
                isOrderedBefore($0, $1, locale: locale)
            }
        }
        return matches.map(\.prompt)
    }

    static func matches(
        _ prompt: Prompt,
        query: String,
        locale: Locale = .autoupdatingCurrent
    ) -> Bool {
        rank(prompt, query: query) != nil
    }

    private static let matchLocale = Locale(identifier: "en_US_POSIX")
    private static let categoryAliases: [String: Set<String>] = {
        let english = Locale(identifier: "en")
        let chinese = Locale(identifier: "zh-Hans")
        return Dictionary(uniqueKeysWithValues: ["Teaching", "Coding", "AI", "Writing", "Uncategorized"].map { name in
            (name, Set([name, BuiltInCategoryPresentation.displayName(for: name, locale: english),
                        BuiltInCategoryPresentation.displayName(for: name, locale: chinese)]))
        })
    }()

    // A category is one field, even when multiple translations match. Preserve
    // repeated occurrences within one spelling (including custom categories).
    static func categoryMatchCount(in category: String, query: String) -> Int {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return 0 }
        let names = categoryAliases[category] ?? [category]
        return names.reduce(0) { best, name in
            var count = 0
            var start = name.startIndex
            while start < name.endIndex,
                  let hit = name.range(of: term, options: [.caseInsensitive, .diacriticInsensitive],
                                       range: start..<name.endIndex, locale: matchLocale),
                  !hit.isEmpty {
                count += 1
                start = hit.upperBound
            }
            return max(best, count)
        }
    }

    private struct RankedPrompt {
        let prompt: Prompt
        let rank: Int
    }

    private static func rank(
        _ prompt: Prompt,
        query: String
    ) -> Int? {
        // Membership must not depend on the current UI language. The caller's
        // locale is still used to order otherwise tied results.
        let locale = matchLocale
        if prompt.title.compare(
            query,
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: locale
        ) == .orderedSame {
            return 0
        }
        if prompt.title.range(
            of: query,
            options: [.anchored, .caseInsensitive, .diacriticInsensitive],
            locale: locale
        ) != nil {
            return 1
        }
        if contains(prompt.title, query: query, locale: locale) {
            return 2
        }
        let aliases = categoryAliases[prompt.category] ?? [prompt.category]
        if aliases.contains(where: { equals($0, query: query, locale: locale) }) { return 3 }
        if aliases.contains(where: { contains($0, query: query, locale: locale) }) { return 4 }
        if contains(prompt.content, query: query, locale: locale) {
            return 5
        }
        return nil
    }

    private static func isOrderedBefore(
        _ first: RankedPrompt,
        _ second: RankedPrompt,
        locale: Locale
    ) -> Bool {
        if first.rank != second.rank { return first.rank < second.rank }
        if first.prompt.isFavorite != second.prompt.isFavorite {
            return first.prompt.isFavorite
        }
        if first.prompt.updatedDate != second.prompt.updatedDate {
            return first.prompt.updatedDate > second.prompt.updatedDate
        }
        return first.prompt.title.compare(
            second.prompt.title,
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: locale
        ) == .orderedAscending
    }

    private static func equals(
        _ value: String,
        query: String,
        locale: Locale
    ) -> Bool {
        value.compare(
            query,
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: locale
        ) == .orderedSame
    }

    private static func contains(
        _ value: String,
        query: String,
        locale: Locale
    ) -> Bool {
        value.range(
            of: query,
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: locale
        ) != nil
    }
}
