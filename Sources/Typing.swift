/// Where text goes when a request names no field. The same rule as computer-use-linux's src/typing_target.rs.
///
/// A browser puts the caret in its address bar when a page opens, but words to type are meant for the page.
struct Field {
    let index: Int, inPage: Bool, focused: Bool, y: Double
}

func typing(_ fields: [Field], page: Bool, browser: Bool) -> [String: Any]? {
    guard !fields.isEmpty else { return nil }
    // The highest field outside the page. Find bars sit lower.
    let bar = page && browser ? fields.filter { !$0.inPage }.min { $0.y < $1.y }?.index : nil
    let inside = fields.filter(\.inPage).map(\.index), focused = fields.first(where: \.focused)?.index
    var target = focused ?? (fields.count == 1 ? fields[0].index : nil)
    if bar != nil, !inside.isEmpty, focused == nil || focused == bar { target = inside.count == 1 ? inside[0] : nil }
    var got: [String: Any] = [:]
    if let target { got["target"] = target }
    if let focused { got["focused"] = focused }
    if let bar { got["address_bar"] = bar }
    if !inside.isEmpty { got["page_fields"] = inside }
    return got
}
