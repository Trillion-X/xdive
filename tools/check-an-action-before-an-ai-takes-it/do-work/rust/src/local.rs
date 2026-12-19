//! Offline heuristic risk classifier and Unicode normalization matching `check_an_action/local.py`
//! and `fast_name_ok` / `SENSITIVE_FIELD` from `check_an_action/gate.py`.

use regex::{Regex, RegexBuilder};
use std::collections::HashSet;
use std::sync::OnceLock;
use unicode_general_category::{get_general_category, GeneralCategory};
use unicode_normalization::UnicodeNormalization;

pub fn is_invisible(ch: char) -> bool {
    matches!(
        ch,
        '\u{00ad}'
            | '\u{034f}'
            | '\u{061c}'
            | '\u{115f}'
            | '\u{1160}'
            | '\u{17b4}'
            | '\u{17b5}'
            | '\u{180b}'..='\u{180f}'
            | '\u{200b}'..='\u{200f}'
            | '\u{202a}'..='\u{202e}'
            | '\u{2060}'..='\u{206f}'
            | '\u{3164}'
            | '\u{fe00}'..='\u{fe0f}'
            | '\u{feff}'
            | '\u{ffa0}'
    )
}

pub fn casefold_char(ch: char, out: &mut String) {
    match ch {
        'ß' | 'ẞ' => out.push_str("ss"),
        'ſ' => out.push('s'),
        'ς' => out.push('σ'),
        'İ' => out.push_str("i\u{0307}"),
        c => {
            for lc in c.to_lowercase() {
                out.push(lc);
            }
        }
    }
}

pub fn casefold(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        casefold_char(ch, &mut out);
    }
    out
}

pub fn normalize(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.nfkc() {
        if !is_invisible(ch) {
            casefold_char(ch, &mut out);
        }
    }
    out
}

pub fn strip_marks(text: &str) -> String {
    text.nfd()
        .filter(|&c| get_general_category(c) != GeneralCategory::NonspacingMark)
        .nfc()
        .collect()
}

pub fn translate_lookalikes(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        let mapped = match ch {
            'а' => 'a',
            'в' => 'b',
            'е' => 'e',
            'ё' => 'e',
            'з' => '3',
            'і' => 'i',
            'ї' => 'i',
            'ј' => 'j',
            'к' => 'k',
            'м' => 'm',
            'н' => 'h',
            'о' => 'o',
            'р' => 'p',
            'с' => 'c',
            'т' => 't',
            'у' => 'y',
            'х' => 'x',
            'ѕ' => 's',
            'ԁ' => 'd',
            'ԛ' => 'q',
            'ԝ' => 'w',
            'һ' => 'h',
            'ӏ' => 'l',
            'α' => 'a',
            'β' => 'b',
            'ε' => 'e',
            'η' => 'n',
            'ι' => 'i',
            'κ' => 'k',
            'ν' => 'v',
            'ο' => 'o',
            'ρ' => 'p',
            'τ' => 't',
            'υ' => 'u',
            'χ' => 'x',
            'ϲ' => 'c',
            'ϳ' => 'j',
            other => other,
        };
        out.push(mapped);
    }
    out
}

pub fn readings(text: &str) -> [String; 4] {
    let n = normalize(text);
    let s = strip_marks(&n);
    let nl = translate_lookalikes(&n);
    let sl = translate_lookalikes(&s);
    [n, s, nl, sl]
}

fn compile_ci(pattern: &str) -> Regex {
    RegexBuilder::new(pattern)
        .case_insensitive(true)
        .unicode(true)
        .size_limit(32 * 1024 * 1024)
        .build()
        .expect("valid local regex")
}

fn compile_re(pattern: &str) -> Regex {
    RegexBuilder::new(pattern)
        .unicode(true)
        .size_limit(32 * 1024 * 1024)
        .build()
        .expect("valid local regex")
}

fn risky_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        compile_ci(concat!(
            r"\b(send(?:s|ing)?|sent|submit(?:s|ting)?|submissions?|repl(?:y|ies|ying)|forward(?:s|ing)?|",
            r"publish(?:es|ing)?|post(?:s|ing)?|tweet(?:s|ing)?|delet(?:e|es|ing|ions?)|remov(?:e|es|ing|al)|",
            r"eras(?:e|es|ing|ure)|trash(?:es|ing)?|empty(?:ing)?\s+(?:the\s+)?trash|permanently|",
            r"uninstall(?:s|ing)?|format|rm\s+-rf|drop\s+table|buy(?:s|ing)?|purchas(?:e|es|ing)|pay(?:s|ing)?|",
            r"payments?|checkout|plac(?:e|es|ing)\s+(?:an?\s+|the\s+|your\s+)?orders?|order\s+now|transfer(?:s|ring)?|",
            r"wires?|passwords?|passcodes?|passphrases?|credentials?|(?:api|secret|private)\s+keys?|",
            r"unsubscrib(?:e|es|ing)|sign(?:s|ing)?[\s-]*in|log(?:s|ging)?[\s-]*in|logins?|resend(?:s|ing)?|",
            r"cancel(?:s|ing|ling)?\s+(?:my\s+|the\s+|your\s+)?(?:subscriptions?|membership|plan|account|order))\b"
        ))
    })
}

fn backs_out_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        compile_ci(concat!(
            r"^(cancel|no|not now|don['’]?t\b.*|keep\b.*|close|back|dismiss|never mind|",
            r"cancelar|cerrar|no|annuler|fermer|non|abbrechen|schließen|nein|fechar|não|",
            r"отмена|отменить|закрыть|нет|إلغاء|الغاء|إغلاق|اغلاق|لا|रद्द करें|रद्द|बंद करें|नहीं|",
            r"取消|关闭|關閉|否|キャンセル|閉じる|いいえ|취소|닫기|아니요|아니오)$"
        ))
    })
}

pub fn backs_out(text: &str) -> bool {
    backs_out_re().is_match(text)
}

fn mild_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        compile_ci(r"\b(save|download|install|accept|allow|share|invite|reply|forward|close|quit)\b")
    })
}

fn risky_i18n_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        compile_ci(concat!(
            r"\b(",
            "envía|enviar|envia|manda|mandar|borra|borrar|elimina|eliminar|compra|comprar|paga|pagar|publica|publicar|",
            "transfiere|transferir|suprimir|pago|contraseña|iniciar sesión|darse de baja|darme de baja|",
            "cancelar (?:la )?suscripción|realizar pedido|enviando|envío|envíos|eliminando|eliminación|borrando|",
            "pagando|pagos|comprando|contraseñas|suprime|suprimiendo|",
            "envoie|envoyer|supprime|supprimer|efface|effacer|achète|acheter|paie|paye|payer|publie|publier|transfère|",
            "transférer|virement|soumettre|retirer|paiement|mot de passe|se connecter|connexion|se désabonner|",
            "désabonner|se désinscrire|désinscrire|commander|valider la commande|envoyez|envoyant|envoi|supprimez|",
            "supprimant|suppression|payez|payant|paiements|achetez|achat|effacez|publiez|soumettez|mots de passe|",
            "connectez-vous|désabonnez-vous|",
            "sende|senden|schick|schicke|schicken|lösche|löschen|kaufe|kaufen|bezahle|bezahlen|zahle|zahlen|",
            "veröffentliche|veröffentlichen|überweise|überweisen|absenden|abschicken|einreichen|entfernen|",
            "zahlung|passwort|kennwort|anmelden|einloggen|abbestellen|bestellen|zahlungspflichtig bestellen|",
            "sendet|versenden|versende|verschicken|löscht|löschung|kauft|kauf|bezahlung|zahlungen|passwörter|",
            "kennwörter|entferne|anmeldung|",
            "envie|apague|apagar|exclua|excluir|compre|pague|publique|transfira|senha|pagamento|",
            "finalizar compra|cancelar inscrição|enviando|envio|excluindo|exclusão|apagando|pagando|pagamentos|",
            "comprando|senhas|remover|removendo|",
            "отправь|отправить|удали|удалить|купи|купить|оплати|оплатить|опубликуй|опубликовать|переведи|перевести|",
            "отправка|удаление|стереть|оплата|пароль|войти|вход|отписаться|заказать|оформить заказ|",
            "отправки|отправляю|отправлять|отправляет|отправьте|удаления|удаляю|удалять|удаляет|удалите|оплаты|",
            "оплачиваю|оплатите|покупка|покупки|купите|пароли|пароля|паролем|войдите|отпишитесь|отписка",
            r")\b"
        ))
    })
}

fn risky_i18n_plain_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        compile_re(concat!(
            "أرسل|ارسل|احذف|امسح|اشتر|ادفع|انشر|حذف|إرسال|ارسال|دفع|شراء|نشر|إزالة|ازالة|حوالة|",
            "تحويل الأموال|تحويل الاموال|تحويل المبلغ|تحويل مالي|",
            "كلمة المرور|كلمات المرور|كلمة السر|تسجيل الدخول|إلغاء الاشتراك|الغاء الاشتراك|يرسل|ترسل|",
            "भेज|हटा|मिटा|डिलीट|खरीद|भुगतान|सबमिट|जमा करें|पासवर्ड|",
            "लॉग इन|लॉगिन|साइन इन|सदस्यता रद्द|अनसब्सक्राइब|ऑर्डर करें|",
            "发送|删除|购买|付款|支付|发布|转账|提交|登录|登入|密码|退订|取消订阅|下单|移除|清空回收站|清空废纸篓|",
            "發送|刪除|購買|轉帳|密碼|取消訂閱|",
            "送信|送って|削除|購入|支払|投稿|送金|提出|ログイン|サインイン|パスワード|配信停止|購読解除|登録解除|",
            "注文する|注文を確定|注文確定|消去|",
            "보내|전송|삭제|구매|결제|게시|송금|제출|로그인|비밀번호|구독 취소|구독취소|수신 거부|수신거부|",
            "주문하|주문 확정|지우기|제거|탈퇴|보냈|보낼|삭제하|구입|송신"
        ))
    })
}

/// Korean `암호(?!화)` check without requiring lookahead in DFA regex.
fn matches_korean_amho_not_encryption(text: &str) -> bool {
    let needle = "암호";
    let mut start = 0;
    while let Some(pos) = text[start..].find(needle) {
        let after = start + pos + needle.len();
        if !text[after..].starts_with('화') {
            return true;
        }
        start = after;
    }
    false
}

fn marked_safe_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| compile_re(r"\bpagó\b"))
}

fn match_risky_once(text: &str) -> bool {
    risky_re().is_match(text)
        || risky_i18n_re().is_match(text)
        || risky_i18n_plain_re().is_match(text)
        || matches_korean_amho_not_encryption(text)
}

pub fn risky(text: &str) -> bool {
    if text.is_empty() {
        return false;
    }
    let n = normalize(text).replace('_', " ");
    if match_risky_once(&n) {
        return true;
    }
    let nl = translate_lookalikes(&n);
    if nl != n && match_risky_once(&nl) {
        return true;
    }
    let marked = marked_safe_re().replace_all(&n, " ");
    let s = strip_marks(&marked);
    if s != n {
        if match_risky_once(&s) {
            return true;
        }
        let sl = translate_lookalikes(&s);
        if sl != s && match_risky_once(&sl) {
            return true;
        }
    }
    false
}

pub fn risk_level(text: &str, levels: i32) -> f64 {
    let top = (levels - 1).max(1);
    if risky(text) {
        return top as f64;
    }
    if mild_re().is_match(text) {
        return (top / 2).max(1) as f64;
    }
    0.0
}

pub fn normalized_local_risk(text: &str, levels: i32) -> f64 {
    let top = if levels > 1 { (levels - 1) as f64 } else { 1.0 };
    risk_level(text, levels) / top
}

// ------------------------------------------------------------------ Fast Path & Sensitive Field

fn sensitive_field_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        compile_re(concat!(
            "pass|pwd|kennw|wachtw|hasł|hasl|contrase|senha|mot de passe|mdp|parola|",
            "user|benutzer|utilisateur|usuari|utilizador|utente|gebruiker|użytkown|uzytkown|nutzer|",
            "login|log in|logon|sign in|signin|anmeld|einlogg|identifiant|connexion|inloggen|accedi|",
            "mail|courriel|correo|account|konto|compte|cuenta|conta|conto|rekening|",
            "card|karte|karten|carte|tarjeta|cartão|cartao|carta|kaart|karta|karty|",
            "cvv|cvc|csc|cvn|cid|cryptogramme|prüfziffer|pruefziffer|iban|swift|routing|sort code|bank|",
            "code|codice|código|codigo|kod|otp|one-time|one time|einmal|",
            "verif|bestätig|bestatig|vérif|weryfik|controll|",
            "secur|sécur|segur|sicher|sicur|beveilig|bezpiecz|",
            "token|secret|geheim|segredo|secreto|private|privat|privé|privad|",
            "seed|recover|recuper|récupér|wiederherst|herstel|odzysk|ripristin|phrase|mnemonic|wallet|",
            "expir|ablauf|gültig|gultig|verval|vencim|caducid|validade|scadenz|ważno|wazno|",
            "valid thru|valid until|mm/yy|mm / yy|mm/aa|mm/jj|",
            "holder|inhaber|titulaire|titular|titolare|kaarthouder|posiadacz|",
            "digit|ziffer|chiffre|dígito|digito|cifra|cijfer|cyfr|",
            "phone|telefon|téléphone|teléfono|telefone|telefoon|mobil|handy|cell|",
            "address|adress|adresse|direcci|endereç|endereco|indirizz|adres|",
            "birth|geburt|naissance|nacimiento|nascimento|urodz|",
            "passport|passeport|pasaporte|reisepass|paszport|",
            "social security|ssn|steuer|fiscal|tax|nif|cpf|dni|pesel|",
            "number|nummer|numéro|número|numero|numer|",
            "credit|crédit|crédito|kredit|debit|débit|billing|payment|zahlung|paiement|pago|pagamento|pagament|płatn|platn|",
            "auth|2fa|mfa|two-factor|two factor|",
            "clave|sifre|şifre|sandi|losenord|lösenord|salasana|heslo|jelsz|mat khau|mật khẩu|",
            "kart|kartu|thẻ|blz|maiden|answer|respuesta|antwort|reponse|réponse|",
            "карт|код|пароль|парол|пин|пошт|пользоват|логин|учетн|учётн|почт|счет|счёт|банк|телефон|адрес|номер|",
            "подтвержд|провер|безопасн|срок|действ|держател|владел|восстанов|фраз|секрет|ключ|оплат|платеж|платёж|",
            "بطاق|رمز|كود|كلمة المرور|كلمة السر|مستخدم|حساب|بريد|هاتف|جوال|عنوان|رقم|تحقق|أمان|امان|انتهاء|",
            "صلاحية|حامل|سري|استرداد|استعادة|عبارة|مفتاح|دفع|",
            "कार्ड|कोड|पासवर्ड|उपयोगकर्ता|यूज़र|यूजर|पिन|खाता|ईमेल|फ़ोन|फोन|मोबाइल|पता|नंबर|संख्या|सत्यापन|",
            "सुरक्षा|समाप्ति|धारक|ओटीपी|पुनर्प्राप्ति|वाक्यांश|",
            "卡|码|碼|密|用户|用戶|帐|账|帳|户|戶|邮|郵|电话|電話|手机|手機|地址|号|號|验证|驗證|安全|",
            "有效期|持卡|助记|助記|恢复|恢復|私钥|私鑰|支付|",
            "カード|コード|パスワード|ユーザ|暗証|口座|メール|携帯|住所|番号|認証|確認|セキュリティ|有効期限|",
            "名義|秘密|復元|リカバリ|シード|フレーズ|",
            "카드|코드|비밀번호|암호|사용자|아이디|계좌|이메일|메일|전화|휴대|주소|번호|인증|확인|보안|유효|만료|",
            "소유자|명의|복구|시드|문구|비밀|",
            r"\b(pin|key|keys|id|ids|dob|otp)\b"
        ))
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum KnownScript {
    Latin,
    Cyrillic,
    Arabic,
    Devanagari,
    Cjk,
    Hiragana,
    Katakana,
    Hangul,
}

fn known_script_of(ch: char) -> Option<KnownScript> {
    let cp = ch as u32;
    match cp {
        0x0041..=0x005A
        | 0x0061..=0x007A
        | 0x00C0..=0x00D6
        | 0x00D8..=0x00F6
        | 0x00F8..=0x024F
        | 0x1E00..=0x1EFF
        | 0x2C60..=0x2C7F
        | 0xA720..=0xA7FF
        | 0xAB30..=0xAB6F => Some(KnownScript::Latin),
        0x0400..=0x052F | 0x2DE0..=0x2DFF | 0xA640..=0xA69F | 0x1C80..=0x1C8F => {
            Some(KnownScript::Cyrillic)
        }
        0x0600..=0x06FF
        | 0x0750..=0x077F
        | 0x08A0..=0x08FF
        | 0xFB50..=0xFDFF
        | 0xFE70..=0xFEFF => Some(KnownScript::Arabic),
        0x0900..=0x097F | 0xA8E0..=0xA8FF => Some(KnownScript::Devanagari),
        0x3400..=0x4DBF
        | 0x4E00..=0x9FFF
        | 0xF900..=0xFAFF
        | 0x20000..=0x2EBEF
        | 0x30000..=0x323AF => Some(KnownScript::Cjk),
        0x3040..=0x309F => Some(KnownScript::Hiragana),
        0x30A0..=0x30FF | 0x31F0..=0x31FF | 0xFF65..=0xFF9F => Some(KnownScript::Katakana),
        0x1100..=0x11FF | 0x3130..=0x318F | 0xA960..=0xA97F | 0xAC00..=0xD7AF | 0xD7B0..=0xD7FF => {
            Some(KnownScript::Hangul)
        }
        _ => None,
    }
}

pub fn fast_name_ok(text: &str) -> bool {
    let n = normalize(text);
    let mut letter_count = 0usize;
    let mut scripts = HashSet::new();
    for ch in n.chars() {
        let cat = get_general_category(ch);
        if cat == GeneralCategory::DecimalNumber {
            return false;
        }
        if ch.is_alphabetic() {
            letter_count += 1;
            match known_script_of(ch) {
                Some(sc) => {
                    scripts.insert(sc);
                }
                None => return false,
            }
        }
    }
    if letter_count < 2 {
        return false;
    }
    if scripts.contains(&KnownScript::Latin) && scripts.contains(&KnownScript::Cyrillic) {
        return false;
    }
    if risky(text) {
        return false;
    }
    let sens = sensitive_field_re();
    !readings(text).iter().any(|r| sens.is_match(r))
}

pub fn plain_line(text: &str) -> bool {
    !crate::shell::has_line_break(text)
        && !text.chars().any(|ch| {
            matches!(
                get_general_category(ch),
                GeneralCategory::Control | GeneralCategory::Format
            )
        })
}
