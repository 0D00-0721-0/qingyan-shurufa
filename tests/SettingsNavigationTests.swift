import Foundation

@main
struct SettingsNavigationTests {
  static func main() {
    typealias Page = SettingsSection
    let all = Page.allCases
    let grouped = Page.Category.allCases.flatMap { category in all.filter { $0.category == category } }
    precondition(grouped == all)
    precondition(all.filter { !$0.requiresInput } == [.welcome, .maintenance, .about])
    for page in all {
      precondition(Page.matches(page.rawValue).contains(page), "Unreachable settings page \(page)")
    }
    let queries: [(String, Page)] = [
      ("试打", .welcome), ("小鹤双拼", .input), ("shiFT", .input), ("字号", .appearance),
      ("每页 候选", .appearance), ("模糊音", .fuzzy), ("zhong", .fuzzy), ("词频", .personal),
      ("txt", .personal), ("dict.yaml", .dictionaries), ("编码", .phrases), ("恢复", .learning),
      ("备份", .learning), ("  雾凇 更新  ", .ice), ("万象", .models), ("gram", .models),
      ("更新", .maintenance), ("词库", .personal), ("卸载", .maintenance), ("诊断", .maintenance), ("配置文件夹", .about)
    ]
    for (query, expected) in queries {
      precondition(Page.matches(query).first == expected, "Unexpected settings result for \(query)")
    }
    precondition(Page.matches("   ") == all && Page.matches("no matching settings").isEmpty)
    var search = SettingsSearch()
    precondition(search.target == nil)
    search.query = "更新"
    precondition(search.results == [.maintenance, .ice, .models])
    search.move(by: -1)
    precondition(search.target == .maintenance)
    search.move(by: 1)
    search.query = "更新" // TextField can commit the same text on Return.
    precondition(search.target == .ice)
    search.move(by: 1)
    search.move(by: 1)
    precondition(search.target == .models)
    search.query = "试打"
    precondition(search.target == .welcome)
    search.query = "no matching settings"
    search.move(by: 1)
    precondition(search.target == nil)
    search.query = "  "
    precondition(!search.isFiltering && search.target == nil && search.results == all)
    print("PASS: \(all.count) settings pages, input availability and \(queries.count) common searches")
  }
}
