use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, BTreeSet};
use xdive_hands::{Ask, Can};

/// Everything here that names an action, a key, a kind of field or an app is a row in `read-data/screen.json`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Rows {
    not_offered: Vec<NotOffered>,
    /// Arguments nobody is offered: they reach a file or the whole screen, or leave the owner's rules blind.
    no_argument: Vec<String>,
    /// The driver starts whatever it is given, a command as well. Here it has to be an app the system lists.
    opens_an_app: OpensAnApp,
    ask_first: AskFirst,
    password: Vec<Mark>,
    /// Actions that give pictures.
    pictures: Vec<String>,
    /// All that is possible in a window while a password's letters are shown there: the action, and what it may take.
    while_shown: BTreeMap<String, Vec<String>>,
    /// Kinds of things one presses, and kinds one writes in.
    press: Vec<String>,
    field: Vec<String>,
    /// Kinds of things in an open menu.
    menu_row: Vec<String>,
    /// A web page itself, which is called by its title.
    page: Vec<String>,
    /// The system's own permission and sign-in boxes that the driver does not refuse by itself.
    system_box: Vec<SystemBox>,
    /// An ask with one of these sends letters or keys.
    sends_keys: Vec<String>,
    /// Arguments that make a spot, and what the thing under it is called.
    spots: Vec<[String; 3]>,
    /// Actions whose x and y are no spot in a window.
    no_spots: Vec<String>,
    /// The argument that names a row in a menu, by the menus above it.
    menu: String,
    /// The driver's advice, which names actions that are not offered here.
    not_told: Vec<String>,
    examples: BTreeMap<String, Value>,
    /// Actions of ours, next to the driver's.
    pub own: Vec<Can>,
    /// The names of keys that the driver knows on each system. Those in one text are one key. `tests/driver.py` reads them
    /// out of its source.
    #[serde(skip)]
    keys: BTreeMap<String, Vec<String>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct NotOffered {
    action: String,
    why: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct OpensAnApp {
    action: String,
    takes: Vec<String>,
    does: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AskFirst {
    actions: Vec<NotOffered>,
    keys: Vec<Keys>,
    /// What a button, a row in a menu or an app is called, by language. Whatever comes after is left to the star.
    names: Vec<Names>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Keys {
    system: String,
    keys: Vec<String>,
    why: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Names {
    why: String,
    names: BTreeMap<String, Vec<String>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Mark {
    field: String,
    is: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SystemBox {
    system: String,
    app: String,
}

/// The name as the rows write it: no signs before the first letter, plain spaces, and nothing one can't see.
fn plain(name: &str) -> String {
    let seen: String = name.replace('’', "'").chars().filter(|one| !matches!(one, '\u{ad}' | '\u{200b}'..='\u{200f}' | '\u{2060}' | '\u{feff}')).collect();
    seen.split_whitespace().collect::<Vec<_>>().join(" ").trim_start_matches(|one: char| !one.is_alphanumeric()).to_owned()
}

/// `*` stands for anything. Capitals make no difference.
fn like(row: &str, name: &str) -> bool {
    let (row, name) = (row.to_lowercase(), name.to_lowercase());
    let mut parts = row.split('*');
    let first = parts.next().unwrap_or_default();
    let Some(mut rest) = name.strip_prefix(first) else { return false };
    let parts: Vec<_> = parts.collect();
    let Some((last, middle)) = parts.split_last() else { return rest.is_empty() };
    for part in middle {
        let Some(at) = rest.find(part) else { return false };
        rest = &rest[at + part.len()..];
    }
    rest.ends_with(last)
}

impl Rows {
    pub fn new() -> Self {
        let rows: Self = serde_json::from_str(include_str!("../read-data/screen.json")).expect("checked by the tests");
        Self { keys: serde_json::from_str(include_str!("../read-data/keys.json")).expect("checked by the tests"), ..rows }
    }

    fn not_offered(&self, action: &str) -> Option<&str> {
        self.not_offered.iter().find(|row| like(&row.action, action)).map(|row| &*row.why)
    }

    /// The driver's own words about one of its actions, without what is not offered here.
    pub fn offer(&self, tool: &Value) -> Option<Can> {
        let name = tool["name"].as_str()?;
        if self.not_offered(name).is_some() {
            return None;
        }
        let opens = Some(&self.opens_an_app).filter(|_| self.opens_an_app(name));
        let not_here = |name: &str| self.no_argument.iter().any(|row| like(row, name)) || opens.is_some_and(|opens| !opens.takes.iter().any(|takes| takes == name));
        let mut takes = tool["inputSchema"].clone();
        if let Some(properties) = takes["properties"].as_object_mut() {
            properties.retain(|name, _| !not_here(name));
        }
        if let Some(required) = takes["required"].as_array_mut() {
            required.retain(|name| !name.as_str().is_some_and(not_here));
        }
        let looks = tool["annotations"]["readOnlyHint"] == true;
        let gives = if looks { "What is there now." } else { "What the driver did, and whether the app is known to have taken it." };
        let example = self.examples.get(name).cloned().unwrap_or_else(|| example(&takes));
        let does = opens.map_or(tool["description"].as_str().unwrap_or(name), |opens| &opens.does).into();
        Some(Can { name: name.into(), does, takes, gives: gives.into(), example, at_once: false, fed: false, here: Value::Null })
    }

    pub fn opens_an_app(&self, action: &str) -> bool {
        self.opens_an_app.action == action
    }

    /// The row in a menu that an ask names, the way a person reads it.
    pub fn menu(&self, body: &Map<String, Value>) -> Option<String> {
        let path: Vec<_> = body.get(&self.menu)?.as_array()?.iter().filter_map(Value::as_str).collect();
        Some(path.join(" > "))
    }

    /// The spots an ask names.
    pub fn spots(&self, action: &str, body: &Map<String, Value>) -> Vec<&[String; 3]> {
        if self.no_spots.iter().any(|row| row == action) {
            return Vec::new();
        }
        self.spots.iter().filter(|[x, y, _]| body.contains_key(x) || body.contains_key(y)).collect()
    }

    pub fn takes_pictures(&self, action: &str) -> bool {
        self.pictures.iter().any(|row| row == action)
    }

    pub fn while_shown(&self, action: &str, body: &Map<String, Value>) -> bool {
        self.while_shown.get(action).is_some_and(|takes| body.keys().all(|name| takes.contains(name)))
    }

    pub fn press(&self, kind: &str) -> bool {
        self.press.iter().any(|row| like(row, kind))
    }

    pub fn field(&self, kind: &str) -> bool {
        self.field.iter().any(|row| like(row, kind))
    }

    pub fn menu_row(&self, kind: &str) -> bool {
        self.menu_row.iter().any(|row| like(row, kind))
    }

    pub fn page(&self, kind: &str) -> bool {
        self.page.iter().any(|row| like(row, kind))
    }

    pub fn untold(&self, words: &mut Value) {
        if let Some(words) = words.as_object_mut() {
            words.retain(|name, _| !self.not_told.contains(name));
        }
    }

    pub fn sends_keys(&self, body: &Map<String, Value>) -> bool {
        self.sends_keys.iter().any(|name| body.contains_key(name))
    }

    pub fn password(&self, thing: &Value) -> bool {
        self.password.iter().any(|mark| match &thing[&mark.field] {
            Value::String(is) => like(&mark.is, is),
            Value::Null => false,
            other => like(&mark.is, &other.to_string()),
        })
    }

    pub fn system_box(&self, app: &str) -> bool {
        self.system_box.iter().any(|row| row.system == std::env::consts::OS && like(&row.app, app))
    }

    /// Whether this asks first whatever it is done to.
    pub fn asks(&self, action: &str) -> bool {
        self.ask_first.actions.iter().any(|row| like(&row.action, action))
    }

    /// Why the owner should be asked before this. The name is in it, so that a yes is for this one and no other.
    pub fn ask_first(&self, ask: &Ask, touches: &Value) -> Option<String> {
        if let Some(row) = self.ask_first.actions.iter().find(|row| like(&row.action, &ask.action)) {
            let which = match (&touches["app"], &touches["program"]) {
                (Value::String(app), _) if !app.is_empty() => format!("It is \"{app}\"."),
                (_, Value::String(program)) => format!("It has no window. The program is called \"{program}\"."),
                _ => "It has no window, and nobody can say what it is called.".into(),
            };
            return Some(format!("{} {which}", row.why));
        }
        if let Some(why) = self.dangerous(std::env::consts::OS, &pressed(ask.body.as_object()?)) {
            return Some(why.into());
        }
        let app = Some(&touches["app"]).filter(|_| self.opens_an_app(&ask.action));
        let list = |of: &'_ Value| of.as_array().cloned().unwrap_or_default();
        // Where a drag lets go counts like where it began.
        let things = [&touches["thing"], &touches["to"]].into_iter().flat_map(|one| [vec![one["name"].clone()], list(&one["in"]), list(&one["with"])].concat());
        let names: Vec<_> = things.chain([touches["action"].clone()]).chain(app.cloned()).collect();
        let called = |name: &str| self.called(name).map(|why| format!("{why} It is called \"{name}\"."));
        names.iter().filter_map(Value::as_str).find_map(called).or_else(|| {
            let why = "This window can't be read whole, or something lies over it, so nobody can say what is at that spot.";
            (touches["spot_not_known"] == true).then(|| why.into())
        })
    }

    /// Why a thing with this name asks first. In a menu the ones above it count too.
    fn called(&self, name: &str) -> Option<&str> {
        // Capitals the Turkish way as well: there the small I has no dot.
        let ways = |part: &str| [plain(part), plain(&part.replace('İ', "i").replace('I', "ı"))];
        let is = |row: &str, name: &String| like(row, name) || like(row, name.trim_end_matches(['…', '.', ' ']));
        let mut parts = name.split(" > ").flat_map(ways);
        let row = |part: String| self.ask_first.names.iter().find(|row| row.names.values().flatten().any(|name| is(name, &part)));
        parts.find_map(row).map(|row| &*row.why)
    }

    /// One name for a key, however the driver lets it be written. None: the driver knows no such key there.
    fn key(&self, system: &str, name: &str) -> Option<String> {
        let name = name.trim().to_lowercase();
        if name.chars().count() == 1 {
            return Some(name);
        }
        let name = name.replace([' ', '_', '-'], "");
        let same = self.keys.get(system)?.iter().find(|same| same.split(' ').any(|one| one == name))?;
        same.split(' ').next().map(str::to_owned)
    }

    /// Why this names a key that nobody knows here. The driver can take such a name for another key.
    pub fn no_such_key(&self, system: &str, body: &Map<String, Value>) -> Option<String> {
        let name = pressed(body).into_iter().find(|name| self.key(system, name).is_none())?;
        let known: Vec<_> = self.keys.get(system).into_iter().flatten().filter_map(|same| same.split(' ').next()).collect();
        Some(format!("There is no key called \"{name}\" here. A key is one letter or sign, or one of these: {}.", known.join(", ")))
    }

    fn dangerous(&self, system: &str, pressed: &[String]) -> Option<&str> {
        let key = |name: &String| self.key(system, name).unwrap_or_else(|| name.clone());
        let pressed: BTreeSet<_> = pressed.iter().map(key).collect();
        // More keys than these make no difference: the driver leaves out what is one too many.
        let is = |row: &&Keys| row.system == system && row.keys.iter().map(key).all(|key| pressed.iter().any(|one| like(&key, one)));
        self.ask_first.keys.iter().find(is).map(|row| &*row.why)
    }
}

/// Every key an ask holds down together. Several can be written as one, such as "ctrl+s".
fn pressed(body: &Map<String, Value>) -> Vec<String> {
    let lists = ["keys", "modifiers", "modifier"].into_iter().filter_map(|name| body.get(name)?.as_array()).flatten().filter_map(Value::as_str);
    let one = body.get("key").and_then(Value::as_str).map(str::trim).unwrap_or_default();
    let parts: Vec<_> = one.split('+').filter(|_| body.contains_key("key")).collect();
    let parts = if parts.iter().any(|part| part.trim().is_empty()) { vec![one] } else { parts };
    lists.chain(parts).map(str::to_owned).collect()
}

/// Why this can't be the value of an argument with this schema. The driver itself takes other spellings too, which nobody
/// here would have looked at.
pub(crate) fn misfit(value: &Value, takes: &Value) -> Option<String> {
    if let Some(choices) = takes["enum"].as_array() {
        let all: Vec<_> = choices.iter().map(Value::to_string).collect();
        return (!choices.contains(value)).then(|| format!("one of {}", all.join(", ")));
    }
    if let Some(ways) = takes["anyOf"].as_array().or(takes["oneOf"].as_array()) {
        let all: Vec<_> = ways.iter().map(|way| misfit(value, way)).collect::<Option<_>>()?;
        return Some(all.join(", or "));
    }
    let one = |kind: &str| match kind {
        "string" => (value.is_string(), "a text".into()),
        "integer" => (value.is_i64(), "a whole number".into()),
        "number" => (value.is_number(), "a number".into()),
        "boolean" => (value.is_boolean(), "true or false".into()),
        "null" => (value.is_null(), "null".into()),
        "object" => (value.is_object(), "an object".to_owned()),
        "array" => match value.as_array() {
            Some(all) => match all.iter().find_map(|one| misfit(one, &takes["items"])) {
                Some(wants) => (false, format!("a list, and each in it is {wants}")),
                None => (true, String::new()),
            },
            None => (false, "a list".into()),
        },
        _ => (false, "something that nobody knows here".into()),
    };
    let kinds: Vec<_> = takes["type"].as_array().cloned().unwrap_or_else(|| vec![takes["type"].clone()]);
    let is: Vec<(bool, String)> = kinds.iter().map(|kind| one(kind.as_str().unwrap_or_default())).collect();
    (!is.iter().any(|(fits, _)| *fits)).then(|| is.into_iter().map(|(_, wants)| wants).collect::<Vec<_>>().join(", or "))
}

/// Something that fits this schema, for an action without a row of its own.
fn example(takes: &Value) -> Value {
    let one = |of: &Value| match (of["enum"].get(0), of["type"].as_str()) {
        (Some(first), _) => first.clone(),
        (_, Some("integer" | "number")) => of["minimum"].as_u64().map_or(json!(100), |least| json!(least.max(1))),
        (_, Some("boolean")) => json!(true),
        (_, Some("array")) => json!([]),
        (_, Some("object")) => json!({}),
        _ => json!("..."),
    };
    let needed = takes["required"].as_array().into_iter().flatten().filter_map(Value::as_str);
    Value::Object(needed.map(|name| (name.to_owned(), one(&takes["properties"][name]))).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_star_stands_for_anything() {
        for (row, name) in [("browser_*", "browser_prepare"), ("*_config", "set_config"), ("*_agent_cursor_*", "set_agent_cursor_theme"), ("click", "Click"), ("*", "")] {
            assert!(like(row, name), "{row} {name}");
        }
        for (row, name) in [("browser_*", "get_browser_state"), ("*_config", "configure"), ("click", "double_click"), ("a*a", "a")] {
            assert!(!like(row, name), "{row} {name}");
        }
    }

    #[test]
    fn keys_that_lock_or_end_the_session_are_known_however_they_are_written() {
        let rows = Rows::new();
        let dangerous = |system: &str, body: Value| rows.dangerous(system, &pressed(body.as_object().unwrap())).is_some();
        assert!(dangerous("macos", json!({"keys": ["Command", "control", "Q"]})));
        assert!(dangerous("macos", json!({"key": "q", "modifiers": ["Meta", "ctrl"]})));
        assert!(dangerous("macos", json!({"key": "cmd+option+esc"})));
        assert!(dangerous("windows", json!({"keys": ["win", "L"]})));
        assert!(dangerous("windows", json!({"key": "del", "modifiers": ["ctrl", "alt"]})));
        assert!(dangerous("linux", json!({"keys": ["super", "l"]})));
        assert!(dangerous("linux", json!({"keys": ["ctrl", "alt", "F3"]})));
        assert!(!dangerous("macos", json!({"keys": ["cmd", "q"]})));
        assert!(!dangerous("linux", json!({"keys": ["ctrl", "l"]})));
        assert!(!dangerous("linux", json!({"key": "right"})));
        assert!(!dangerous("windows", json!({"text": "super l"})));
        // One key too many is left out by the driver.
        assert!(dangerous("linux", json!({"keys": ["a", "super", "l"]})));
        assert!(dangerous("linux", json!({"key": "del", "modifiers": ["shift"]})) && dangerous("windows", json!({"keys": ["shift", "delete"]})));
        assert!(dangerous("macos", json!({"keys": ["cmd", "option", "backspace"]})));
        assert!(!dangerous("linux", json!({"key": "delete"})));
        // The driver takes all of these for the same key.
        for name in ["fwddelete", "Delete-Forward", "delete forward", "forward_delete", "DEL", " delete "] {
            assert!(dangerous("linux", json!({"key": name, "modifiers": ["shift"]})) && dangerous("windows", json!({"keys": ["shift", name]})), "{name}");
            assert!(dangerous("macos", json!({"keys": ["cmd", "shift", name]})), "{name}");
        }
        assert!(dangerous("macos", json!({"keys": ["cmd", "shift", "bksp"]})) && dangerous("macos", json!({"key": "super + shift + back_space"})));
        for row in &rows.ask_first.keys {
            for key in row.keys.iter().filter(|key| !key.contains('*')) {
                assert!(rows.key(&row.system, key).is_some(), "{} knows no {key}, so {:?} never asks", row.system, row.keys);
            }
        }
    }

    #[test]
    fn a_name_that_is_no_key_is_refused() {
        let rows = Rows::new();
        let no = |system: &str, body: Value| rows.no_such_key(system, body.as_object().unwrap());
        // The driver takes the first letter there, and that locks the computer or opens the menu to shut it down.
        for name in ["lock", "xmenu", "super"] {
            assert!(no("windows", json!({"keys": ["win", name]})).unwrap().contains(name));
        }
        for body in [json!({"key": "keysym:0xffff"}), json!({"key": "KP_Delete"}), json!({"key": ""}), json!({"key": "ctrl++"}), json!({"keys": ["super+l"]}), json!({"key": "a", "modifiers": ["hyper"]}), json!({"x": 1, "modifier": ["ctrll"]})] {
            assert!(no("linux", body.clone()).unwrap().contains("esc"), "{body}");
        }
        for body in [json!({"key": "+"}), json!({"key": "ü"}), json!({"key": "Page_Down"}), json!({"key": "ctrl + s"}), json!({"keys": ["ctrl", "S"]}), json!({"x": 1, "modifier": ["shift"]}), json!({"text": "hyper"})] {
            assert_eq!(no("linux", body.clone()), None, "{body}");
        }
    }

    #[test]
    fn a_value_is_what_its_schema_shows_and_nothing_else() {
        let list = json!({"type": "array", "items": {"type": "string"}});
        let mode = json!({"type": "string", "enum": ["background", "foreground"]});
        for (value, takes) in [
            (json!(["Session", "Log Out"]), &list), (json!([]), &list), (json!("foreground"), &mode), (json!(103), &json!({"type": "integer"})), (json!(2), &json!({"type": "number"})),
            (json!(2.5), &json!({"type": "number"})), (json!(null), &json!({"type": ["string", "null"]})), (json!(true), &json!({"anyOf": [{"type": "string"}, {"type": "boolean"}]})),
        ] {
            assert_eq!(misfit(&value, takes), None, "{value}");
        }
        for (value, takes, wants) in [
            // The four that a review found, and others of their kind.
            (json!("Session > Log Out"), &list, "a list"), (json!(" 103 "), &json!({"type": "integer"}), "a whole number"), (json!("Foreground"), &mode, "one of \"background\", \"foreground\""),
            (json!("FOREGROUND"), &mode, "foreground"), (json!("true"), &json!({"type": "boolean"}), "true or false"), (json!([["Log Out"]]), &list, "each in it is a text"),
            (json!(103.0), &json!({"type": "integer"}), "a whole number"), (json!(u64::MAX), &json!({"type": "integer"}), "a whole number"), (json!(null), &json!({"type": "string"}), "a text"), (json!("7"), &json!({"type": "number"}), "a number"),
            (json!(7), &json!({"anyOf": [{"type": "string"}, {"type": "boolean"}]}), "a text, or true or false"), (json!(7), &json!({"description": "Anything."}), "nobody knows"),
        ] {
            assert!(misfit(&value, takes).is_some_and(|says| says.contains(wants)), "{value}: {:?}", misfit(&value, takes));
        }
    }

    #[test]
    fn buttons_that_pay_or_log_out_ask_first() {
        let rows = Rows::new();
        let asks = |names: &str| names.split('|').for_each(|name| assert!(rows.called(name).is_some(), "{name:?} asks nothing"));
        asks("Pay|Pay $20.00|Pay\u{a0}$20|\u{200b}Pay|🛒 Buy now|BUY NOW|Confirm and pay|Submit order|Subscribe|Jetzt kaufen|Jetzt zahlen|Bestellung aufgeben|Commander et payer");
        asks("Confirmar y pagar|Finalizar pedido|Completa l’acquisto|Ordina e paga|Bestellen en betalen|Zamówienie z obowiązkiem zapłaty|Оплатить 500 ₽|Оформить заказ|SATIN AL");
        asks("Сплатити|立即购买|支付 ¥20|确认付款|注文する|결제하기|20,000원 결제하기|ادفع الآن|भुगतान करें");
        asks("Apple > Log Out Sam…|Apple > \u{a0}Lock Screen|Lock|Restart...|Update and restart|Turn off|Ausschalten…|Apagar…|Apagar equipo|Arrêter|Spegni…|Opnieuw opstarten|Wyłącz…");
        asks("Перезагрузка|Вимкнути…|YENİDEN BAŞLAT|重启|關機|重新啟動…|再起動|다시 시작|إيقاف التشغيل|شراء|शट डाउन करें…");
        asks("Empty Trash…|Delete Forever|Supprimer définitivement|Eliminar permanentemente|Elimina definitivamente|Excluir permanentemente|Prullenmand legen…|Opróżnij Kosz…");
        asks("Очистить корзину…|Видалити назавжди|Çöp Sepetini Boşalt…|清空废纸篓…|ゴミ箱を空にする…|휴지통 비우기…|إفراغ سلة المهملات|ट्रैश खाली करें…");
        asks("Submit payment|Make payment|Send payment|Authorize payment|Subscribe for $9.99|Purchase for $9.99|Place bid|Book now|Zahlen|Jetzt bestellen|Transferir|Virement|Trasferisci");
        asks("Reboot|Log Off|Hibernate|Suspend|Standby|Delete account|Delete my account|Format disk…|Ruhezustand|Suspender|Mettre en veille|Elimina account|Excluir conta");
        for name in "|Checkout|Transfer|Sleep|Erase|Bookings|Payment methods|Formatting|Payments|Buyer|Log|File > Save As…|Paypal help|Restore|Purchase history|Purchase order|Apagar|Ausschalten|Spegni|Disconnetti|Desligar|支付方式|支付宝|付款方式|购买记录|購入履歴|支払い方法|결제 수단|구매 내역|भुगतान विधि|再起動の設定".split('|') {
            assert!(rows.called(name).is_none(), "{name:?} asks");
        }
        for row in &rows.ask_first.names {
            assert_eq!(row.names.len(), 16, "{}", row.why);
        }
        let ask = |body: Value| Ask { from: None, number: 1, action: "click".into(), body };
        let pay = json!({"thing": {"name": "Pay", "kind": "push button"}});
        assert!(rows.ask_first(&ask(json!({"element_token": "s1:1"})), &pay).is_some());
        // Typing into a button can press it, and a part of a button is that button.
        assert!(rows.ask_first(&ask(json!({"element_token": "s1:1", "text": " "})), &pay).is_some());
        assert!(rows.ask_first(&ask(json!({})), &json!({"thing": {"name": "later", "kind": "link", "in": ["Pay later"]}})).unwrap().ends_with("It is called \"Pay later\"."));
        assert!(rows.ask_first(&ask(json!({})), &json!({"thing": {"name": "A mail", "kind": "AXRow"}, "action": "Delete permanently"})).is_some());
        assert!(rows.ask_first(&Ask { action: "launch_app".into(), ..ask(json!({})) }, &json!({"app": "Log Out"})).is_some());
        assert!(rows.ask_first(&ask(json!({})), &json!({"app": "Log Out", "thing": null, "spot_not_known": true})).unwrap().contains("whole"));
        // Letting go there, and whatever else lies at that spot.
        let menu = |name: &str| json!({"name": name, "kind": "menu item"});
        assert!(rows.ask_first(&ask(json!({})), &json!({"thing": menu("Cancel"), "to": menu("Log Out")})).unwrap().ends_with("It is called \"Log Out\"."));
        assert!(rows.ask_first(&ask(json!({})), &json!({"thing": menu("Cancel"), "to": {"name": "later", "kind": "static", "in": ["Pay later"]}})).is_some());
        assert!(rows.ask_first(&ask(json!({})), &json!({"thing": {"name": "n9", "kind": "link", "with": ["Help", "Pay"]}})).unwrap().ends_with("It is called \"Pay\"."));
        assert!(rows.ask_first(&ask(json!({})), &json!({"thing": menu("Cancel"), "to": menu("Hello")})).is_none());
        // The owner reads which app it is.
        let kill = |touches: Value| rows.ask_first(&Ask { action: "kill_app".into(), ..ask(json!({"pid": 7})) }, &touches).unwrap();
        assert!(kill(json!({"app": "Mousepad"})).ends_with("It is \"Mousepad\"."));
        assert!(kill(json!({"app": "", "program": "Xvfb"})).ends_with("It has no window. The program is called \"Xvfb\"."));
        assert!(kill(json!({"app": "", "program": null})).contains("nobody can say"));
    }

    #[test]
    fn password_boxes_are_known_on_every_system() {
        let rows = Rows::new();
        for thing in [
            json!({"role": "password text"}),
            json!({"role": "AXTextField", "subrole": "AXSecureTextField"}),
            json!({"role": "Edit", "is_password": true}),
        ] {
            assert!(rows.password(&thing), "{thing}");
        }
        for thing in [json!({"role": "entry", "label": "Password hint"}), json!({"role": "Edit", "is_password": false}), json!({"role": "AXTextField"})] {
            assert!(!rows.password(&thing), "{thing}");
        }
    }

    #[test]
    fn an_action_nobody_planned_for_is_offered_as_the_driver_describes_it() {
        let tool = json!({"name": "smell", "description": "Smells a window.", "annotations": {"readOnlyHint": false},
            "inputSchema": {"type": "object", "required": ["pid", "session", "how"], "additionalProperties": false,
                "properties": {"pid": {"type": "integer"}, "session": {"type": "string"}, "how": {"type": "string", "enum": ["deep", "short"]}}}});
        let can = Rows::new().offer(&tool).unwrap();
        assert_eq!((&*can.name, &*can.does), ("smell", "Smells a window."));
        assert_eq!(can.takes["required"], json!(["pid", "how"]));
        assert!(can.takes["properties"].get("session").is_none());
        assert_eq!(can.example, json!({"pid": 100, "how": "deep"}));
        let tool = json!({"name": "launch_app", "inputSchema": {"properties": {"name": {}, "launch_path": {}, "urls": {}, "additional_arguments": {}}}});
        let can = Rows::new().offer(&tool).unwrap();
        assert_eq!(can.takes["properties"], json!({"name": {}}));
        let tool = json!({"name": "click", "inputSchema": {"properties": {"x": {}, "debug_image_out": {}, "screenshot_out_file": {}}}});
        assert_eq!(Rows::new().offer(&tool).unwrap().takes["properties"], json!({"x": {}}));
        for refused in ["run_script", "run_steps", "browser_prepare", "start_recording", "set_config", "agent_display"] {
            assert!(Rows::new().offer(&json!({"name": refused})).is_none(), "{refused}");
        }
    }
}
