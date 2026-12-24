//! The order of rows, the way Trillion's lists keep it (`../../fractional-order.ts`, held to it by
//! `tests/order-as-trillion.json`): text keys where plain `<` is the order, and there is always room for one between two.

const DIGITS: &[u8] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

pub fn is_key(key: &str) -> bool {
    !key.is_empty() && !key.ends_with('0') && key.bytes().all(|b| b.is_ascii_alphanumeric())
}

fn digit(c: u8) -> usize {
    DIGITS.iter().position(|d| *d == c).unwrap_or(0)
}

fn midpoint(a: &[u8], b: Option<&[u8]>, out: &mut String) {
    if let Some(b) = b {
        let shared = b.iter().enumerate().take_while(|(i, c)| a.get(*i).copied().unwrap_or(b'0') == **c).count();
        if shared > 0 {
            out.extend(b[..shared].iter().map(|c| *c as char));
            return midpoint(&a[shared.min(a.len())..], Some(&b[shared..]), out);
        }
    }
    let low = a.first().map_or(0, |c| digit(*c));
    let high = b.map_or(DIGITS.len(), |b| digit(b[0]));
    if high - low > 1 {
        out.push(DIGITS[(low + high + 1) / 2] as char);
    } else if let Some(b) = b.filter(|b| b.len() > 1) {
        out.push(b[0] as char);
    } else {
        out.push(DIGITS[low] as char);
        midpoint(a.get(1..).unwrap_or(&[]), None, out);
    }
}

/// A key after `a` and before `b`. `None` is the start or the end. Nothing when there is no room: `a` is not before `b`.
pub fn between(a: Option<&str>, b: Option<&str>) -> Option<String> {
    let fits = a.is_none_or(is_key) && b.is_none_or(is_key) && a.zip(b).is_none_or(|(a, b)| a < b);
    fits.then(|| {
        let mut out = String::new();
        midpoint(a.unwrap_or("").as_bytes(), b.map(str::as_bytes), &mut out);
        out
    })
}

/// `count` keys in order between `a` and `b`. Halves the room each time, so the keys stay short however many there are.
pub fn many(a: Option<&str>, b: Option<&str>, count: usize) -> Option<Vec<String>> {
    if count == 0 {
        return Some(Vec::new());
    }
    let middle = between(a, b)?;
    let mut keys = many(a, Some(&middle), count / 2)?;
    let after = many(Some(&middle), b, count - count / 2 - 1)?;
    keys.push(middle);
    keys.extend(after);
    Some(keys)
}
