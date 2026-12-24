/// Where text goes when a request names no field. The same rule as computer-use-linux's src/typing_target.rs.
///
/// A browser puts the caret in its address bar when a page opens, but words to type are meant for the page.
struct Field {
    let index: Int, inPage: Bool, focused: Bool, password: Bool, y: Double
    var shown = true
}

/// The address bar is never the target, nor is a password field that is not in use.
/// It is told by the page below it, so a browser that shows no page has no target.
/// A field out of sight is one only while it is in use.
func typing(_ fields: [Field], page: Bool, browser: Bool, whole: Bool) -> [String: Any]? {
    guard !fields.isEmpty else { return nil }
    // The highest field outside the page. Find bars sit lower.
    let bar = page && browser ? fields.filter { !$0.inPage }.min { $0.y < $1.y }?.index : nil
    let inside = fields.filter(\.inPage).map(\.index), focused = fields.first(where: \.focused)?.index
    let open = fields.filter { $0.shown && (bar == nil || $0.inPage) }
    let only = whole && open.count == 1 && !open[0].password ? open[0].index : nil
    let target = browser && !page ? nil : focused != nil && focused != bar ? focused : only
    var got: [String: Any] = [:]
    if let target { got["target"] = target }
    if let focused { got["focused"] = focused }
    if let bar { got["address_bar"] = bar }
    if !inside.isEmpty { got["page_fields"] = inside }
    return got
}
