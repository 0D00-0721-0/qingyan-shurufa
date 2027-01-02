import Foundation

struct QingTypeCandidate: Equatable {
  let index: Int
  let text: String
  let isSentenceAlternative: Bool

  init(index: Int, text: String, comment: String? = nil) {
    self.index = index
    self.text = text
    // The C candidate API exposes comments but not the Lua candidate type.
    isSentenceAlternative = index == 1 && comment == "备选整句"
  }
}

struct QingTypeCandidateBatch: Equatable {
  let candidates: [QingTypeCandidate]
  let hasMore: Bool
}

enum QingTypeCandidateSource {
  static let expandedLimit = 64

  static func page(_ texts: [String], comments: [String], startingAt start: Int) -> [QingTypeCandidate] {
    texts.enumerated().map { i, text in
      QingTypeCandidate(index: start + i, text: text, comment: i < comments.count ? comments[i] : nil)
    }
  }

  // Collapsed presentation only displays up to one page of candidates. Reuse
  // Rime's current menu page directly when it already covers that row, or read
  // just one extra candidate to detect overflow without computing 64 items.
  static func collapsedBatch(api: RimeApi_stdbool, session: RimeSessionId,
                             pageCandidates: [String], comments: [String] = [], startingAt start: Int,
                             highlightedOffset: Int, pageSize: Int,
                             lastPage: Bool) -> QingTypeCandidateBatch {
    let needed = max(1, max(pageSize, highlightedOffset + 1))
    if pageCandidates.count < needed && !lastPage {
      let fetched = read(api: api, session: session, startingAt: start, limit: needed + 1)
      if !fetched.isEmpty {
        return QingTypeCandidateBatch(candidates: Array(fetched.prefix(needed)), hasMore: fetched.count > needed)
      }
    }
    let items = page(pageCandidates, comments: comments, startingAt: start)
    return QingTypeCandidateBatch(candidates: items, hasMore: !items.isEmpty && !lastPage)
  }

  // Read a bounded snapshot without changing the engine page. All UI selections
  // use absolute indices, including candidates beyond the current Rime page.
  static func read(api: RimeApi_stdbool, session: RimeSessionId, startingAt start: Int,
                   limit: Int = expandedLimit) -> [QingTypeCandidate] {
    guard start >= 0, limit > 0, start <= Int(Int32.max) else { return [] }
    var iterator = RimeCandidateListIterator()
    guard api.candidate_list_from_index(session, &iterator, Int32(start)) else { return [] }
    defer { api.candidate_list_end(&iterator) }
    var result: [QingTypeCandidate] = []
    while result.count < limit && api.candidate_list_next(&iterator) {
      guard let value = iterator.candidate.text else { continue }
      let comment = iterator.index == 1 ? iterator.candidate.comment.map { String(cString: $0) } : nil
      result.append(QingTypeCandidate(index: Int(iterator.index), text: String(cString: value), comment: comment))
    }
    return result
  }
}
