//! Strict configuration decoding with Go `encoding/json/v2` semantics.
//!
//! The Go harness decodes `config.json` with `jsonv2.Unmarshal` and
//! `RejectUnknownMembers(true)`. That decoder matches member names exactly,
//! rejects duplicate names in every object (including map objects), treats a
//! nested `null` as the zero value, rejects fractional or out-of-range
//! integers, and reports the first problem in document order. `serde`'s
//! derived structs match names case-sensitively and can deny unknown fields,
//! but silently keep the last duplicate map entry and reject `null` for
//! strings. The decoder below uses `serde_json`'s streaming visitors so that
//! syntax and semantic errors surface in the same order as Go.

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::marker::PhantomData;

use serde::de::{self, DeserializeSeed, Deserializer, MapAccess, SeqAccess, Visitor};

use crate::config::{RoleConfig, ToolFilter, UserConfig};
use crate::gotext::quote;
use crate::router::Router;

/// A configuration document that Go's decoder would reject.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DecodeError {
    /// Malformed JSON, including invalid UTF-8 and trailing data.
    Syntax {
        /// The parser's description.
        message: String,
    },
    /// The input ended inside a value.
    UnexpectedEof,
    /// An object repeats a member name.
    DuplicateName {
        /// The repeated name.
        name: String,
        /// The JSON pointer of the enclosing object.
        pointer: String,
    },
    /// A struct object has a member Go does not define.
    UnknownName {
        /// The Go type being decoded.
        go_type: &'static str,
        /// The unknown name.
        name: String,
        /// The JSON pointer of the enclosing object.
        pointer: String,
    },
    /// A value has the wrong JSON kind.
    WrongKind {
        /// The JSON kind found.
        found: &'static str,
        /// The Go type expected.
        go_type: &'static str,
        /// The JSON pointer of the value.
        pointer: String,
    },
    /// A number cannot be stored in a Go `int`.
    Integer {
        /// The number as written.
        literal: String,
        /// The JSON pointer of the value.
        pointer: String,
        /// `invalid syntax` or `value out of range`.
        reason: &'static str,
    },
    /// The document is the JSON literal `null`.
    NotAnObject,
}

fn within(pointer: &str) -> String {
    if pointer.is_empty() {
        String::new()
    } else {
        format!(" within {}", quote(pointer))
    }
}

impl fmt::Display for DecodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Syntax { message } => write!(f, "jsontext: {message}"),
            Self::UnexpectedEof => f.write_str("jsontext: unexpected EOF"),
            Self::DuplicateName { name, pointer } => write!(
                f,
                "jsontext: duplicate object member name {}{}",
                quote(name),
                within(pointer)
            ),
            Self::UnknownName {
                go_type,
                name,
                pointer,
            } => write!(
                f,
                "json: cannot unmarshal JSON string into Go {go_type}: unknown object member name {}{}",
                quote(name),
                within(pointer)
            ),
            Self::WrongKind {
                found,
                go_type,
                pointer,
            } => write!(
                f,
                "json: cannot unmarshal JSON {found} into Go {go_type}{}",
                within(pointer)
            ),
            Self::Integer {
                literal,
                pointer,
                reason,
            } => write!(
                f,
                "json: cannot unmarshal JSON number {literal} into Go int{}: {reason}",
                within(pointer)
            ),
            Self::NotAnObject => f.write_str("expected a configuration object"),
        }
    }
}

impl std::error::Error for DecodeError {}

/// Decodes a configuration document without validating its values.
pub(crate) fn decode(data: &[u8]) -> Result<UserConfig, DecodeError> {
    let failure = RefCell::new(None);
    let mut de = serde_json::Deserializer::from_slice(data);
    let result = Seed::<ConfigKind>::new(&failure, String::new())
        .deserialize(&mut de)
        .and_then(|config| de.end().map(|()| config));
    match result {
        Ok(config) => {
            // A top-level null decodes to the zero value in Go; the harness
            // rejects it separately.
            if std::str::from_utf8(data).is_ok_and(|s| s.trim() == "null") {
                return Err(DecodeError::NotAnObject);
            }
            Ok(config)
        }
        Err(err) => Err(failure.into_inner().unwrap_or_else(|| {
            if err.is_eof() {
                DecodeError::UnexpectedEof
            } else {
                DecodeError::Syntax {
                    message: err.to_string(),
                }
            }
        })),
    }
}

fn child(pointer: &str, name: &str) -> String {
    format!("{pointer}/{}", name.replace('~', "~0").replace('/', "~1"))
}

/// One Go type in the configuration schema.
trait Kind: Sized {
    type Out: Default;
    const GO_TYPE: &'static str;

    fn visit_str<E: de::Error>(ctx: Ctx<'_>, _: &str) -> Result<Self::Out, E> {
        Err(ctx.wrong::<Self, E>("string"))
    }
    fn visit_map<'de, A: MapAccess<'de>>(ctx: Ctx<'_>, _: A) -> Result<Self::Out, A::Error> {
        Err(ctx.wrong::<Self, A::Error>("object"))
    }
    fn visit_seq<'de, A: SeqAccess<'de>>(ctx: Ctx<'_>, _: A) -> Result<Self::Out, A::Error> {
        Err(ctx.wrong::<Self, A::Error>("array"))
    }

    fn deserialize<'de, D: Deserializer<'de>>(ctx: Ctx<'_>, d: D) -> Result<Self::Out, D::Error> {
        d.deserialize_any(KindVisitor::<Self> {
            ctx,
            kind: PhantomData,
        })
    }
}

/// The decoding position and the shared slot for the first Go error.
#[derive(Clone, Copy)]
struct Ctx<'a> {
    failure: &'a RefCell<Option<DecodeError>>,
    pointer: &'a str,
}

impl Ctx<'_> {
    fn fail<E: de::Error>(self, err: DecodeError) -> E {
        let message = err.to_string();
        self.failure.borrow_mut().get_or_insert(err);
        E::custom(message)
    }

    fn wrong<K: Kind, E: de::Error>(self, found: &'static str) -> E {
        self.fail(DecodeError::WrongKind {
            found,
            go_type: K::GO_TYPE,
            pointer: self.pointer.to_owned(),
        })
    }
}

struct Seed<'a, K> {
    failure: &'a RefCell<Option<DecodeError>>,
    pointer: String,
    kind: PhantomData<K>,
}

impl<'a, K> Seed<'a, K> {
    fn new(failure: &'a RefCell<Option<DecodeError>>, pointer: String) -> Self {
        Self {
            failure,
            pointer,
            kind: PhantomData,
        }
    }
}

impl<'de, K: Kind> DeserializeSeed<'de> for Seed<'_, K> {
    type Value = K::Out;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<K::Out, D::Error> {
        let ctx = Ctx {
            failure: self.failure,
            pointer: &self.pointer,
        };
        K::deserialize(ctx, deserializer)
    }
}

struct KindVisitor<'a, K> {
    ctx: Ctx<'a>,
    kind: PhantomData<K>,
}

impl<'de, K: Kind> Visitor<'de> for KindVisitor<'_, K> {
    type Value = K::Out;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Go {}", K::GO_TYPE)
    }

    fn visit_unit<E: de::Error>(self) -> Result<K::Out, E> {
        Ok(K::Out::default())
    }

    fn visit_bool<E: de::Error>(self, _: bool) -> Result<K::Out, E> {
        Err(self.ctx.wrong::<K, E>("boolean"))
    }

    fn visit_i64<E: de::Error>(self, _: i64) -> Result<K::Out, E> {
        Err(self.ctx.wrong::<K, E>("number"))
    }

    fn visit_u64<E: de::Error>(self, _: u64) -> Result<K::Out, E> {
        Err(self.ctx.wrong::<K, E>("number"))
    }

    fn visit_f64<E: de::Error>(self, _: f64) -> Result<K::Out, E> {
        Err(self.ctx.wrong::<K, E>("number"))
    }

    fn visit_str<E: de::Error>(self, v: &str) -> Result<K::Out, E> {
        K::visit_str(self.ctx, v)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<K::Out, A::Error> {
        K::visit_seq(self.ctx, seq)
    }

    fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<K::Out, A::Error> {
        K::visit_map(self.ctx, map)
    }
}

/// Reads the next member name and rejects a repeat.
fn next_name<'de, A: MapAccess<'de>>(
    ctx: Ctx<'_>,
    map: &mut A,
    seen: &mut BTreeSet<String>,
) -> Result<Option<String>, A::Error> {
    let Some(name) = map.next_key::<String>()? else {
        return Ok(None);
    };
    if !seen.insert(name.clone()) {
        return Err(ctx.fail(DecodeError::DuplicateName {
            name,
            pointer: ctx.pointer.to_owned(),
        }));
    }
    Ok(Some(name))
}

fn value<'de, K: Kind, A: MapAccess<'de>>(
    ctx: Ctx<'_>,
    map: &mut A,
    name: &str,
) -> Result<K::Out, A::Error> {
    map.next_value_seed(Seed::<K>::new(ctx.failure, child(ctx.pointer, name)))
}

fn unknown<K: Kind, E: de::Error>(ctx: Ctx<'_>, name: String) -> E {
    ctx.fail(DecodeError::UnknownName {
        go_type: K::GO_TYPE,
        name,
        pointer: ctx.pointer.to_owned(),
    })
}

struct StringKind;

impl Kind for StringKind {
    type Out = String;
    const GO_TYPE: &'static str = "string";

    fn visit_str<E: de::Error>(_: Ctx<'_>, v: &str) -> Result<String, E> {
        Ok(v.to_owned())
    }
}

struct IntKind;

impl Kind for IntKind {
    type Out = i64;
    const GO_TYPE: &'static str = "int";

    /// Reads the literal text, because serde_json reports `-0` and `-0.0`
    /// as the same float while Go accepts only the first.
    fn deserialize<'de, D: Deserializer<'de>>(ctx: Ctx<'_>, d: D) -> Result<i64, D::Error> {
        let raw = <Box<serde_json::value::RawValue> as serde::Deserialize>::deserialize(d)?;
        let text = raw.get();
        let found = match text.as_bytes().first() {
            Some(b'n') => return Ok(0),
            Some(b'"') => "string",
            Some(b'{') => "object",
            Some(b'[') => "array",
            Some(b't' | b'f') => "boolean",
            _ => {
                if let Ok(v) = text.parse::<i64>() {
                    return Ok(v);
                }
                let reason = if text.contains(['.', 'e', 'E']) {
                    "invalid syntax"
                } else {
                    "value out of range"
                };
                return Err(ctx.fail(DecodeError::Integer {
                    literal: text.to_owned(),
                    pointer: ctx.pointer.to_owned(),
                    reason,
                }));
            }
        };
        Err(ctx.wrong::<Self, D::Error>(found))
    }
}

struct MapKind<V>(PhantomData<V>);

trait MapTypeName {
    const MAP_GO_TYPE: &'static str;
}

impl MapTypeName for StringKind {
    const MAP_GO_TYPE: &'static str = "map[string]string";
}

impl MapTypeName for RoleKind {
    const MAP_GO_TYPE: &'static str = "map[string]main.roleConfig";
}

impl MapTypeName for RouterKind {
    const MAP_GO_TYPE: &'static str = "map[string]pi.Router";
}

impl<V: Kind + MapTypeName> Kind for MapKind<V> {
    type Out = BTreeMap<String, V::Out>;
    const GO_TYPE: &'static str = V::MAP_GO_TYPE;

    fn visit_map<'de, A: MapAccess<'de>>(ctx: Ctx<'_>, mut map: A) -> Result<Self::Out, A::Error> {
        let mut seen = BTreeSet::new();
        let mut out = BTreeMap::new();
        while let Some(name) = next_name(ctx, &mut map, &mut seen)? {
            let v = value::<V, A>(ctx, &mut map, &name)?;
            out.insert(name, v);
        }
        Ok(out)
    }
}

struct RoleKind;

impl Kind for RoleKind {
    type Out = RoleConfig;
    const GO_TYPE: &'static str = "main.roleConfig";

    fn visit_map<'de, A: MapAccess<'de>>(ctx: Ctx<'_>, mut map: A) -> Result<RoleConfig, A::Error> {
        let mut seen = BTreeSet::new();
        let mut role = RoleConfig::default();
        while let Some(name) = next_name(ctx, &mut map, &mut seen)? {
            match name.as_str() {
                "model" => role.model = value::<StringKind, A>(ctx, &mut map, &name)?,
                "effort" => role.effort = value::<StringKind, A>(ctx, &mut map, &name)?,
                "access" => role.access = value::<StringKind, A>(ctx, &mut map, &name)?,
                "tools" => role.tools = value::<ToolsKind, A>(ctx, &mut map, &name)?,
                _ => return Err(unknown::<Self, A::Error>(ctx, name)),
            }
        }
        Ok(role)
    }
}

/// A list of names. `null` is an absent list; `[]` is an empty one.
struct NamesKind;

impl Kind for NamesKind {
    type Out = Option<Vec<String>>;
    const GO_TYPE: &'static str = "[]string";

    fn visit_seq<'de, A: SeqAccess<'de>>(ctx: Ctx<'_>, mut seq: A) -> Result<Self::Out, A::Error> {
        let mut names = Vec::new();
        loop {
            let pointer = child(ctx.pointer, &names.len().to_string());
            match seq.next_element_seed(Seed::<StringKind>::new(ctx.failure, pointer))? {
                Some(name) => names.push(name),
                None => return Ok(Some(names)),
            }
        }
    }
}

struct ToolsKind;

impl Kind for ToolsKind {
    type Out = ToolFilter;
    const GO_TYPE: &'static str = "main.toolFilter";

    fn visit_map<'de, A: MapAccess<'de>>(ctx: Ctx<'_>, mut map: A) -> Result<ToolFilter, A::Error> {
        let mut seen = BTreeSet::new();
        let mut tools = ToolFilter::default();
        while let Some(name) = next_name(ctx, &mut map, &mut seen)? {
            match name.as_str() {
                "allow" => tools.allow = value::<NamesKind, A>(ctx, &mut map, &name)?,
                "deny" => tools.deny = value::<NamesKind, A>(ctx, &mut map, &name)?,
                _ => return Err(unknown::<Self, A::Error>(ctx, name)),
            }
        }
        Ok(tools)
    }
}

struct RouterKind;

impl Kind for RouterKind {
    type Out = Router;
    const GO_TYPE: &'static str = "pi.Router";

    fn visit_map<'de, A: MapAccess<'de>>(ctx: Ctx<'_>, mut map: A) -> Result<Router, A::Error> {
        let mut seen = BTreeSet::new();
        let mut router = Router::default();
        while let Some(name) = next_name(ctx, &mut map, &mut seen)? {
            match name.as_str() {
                "baseURL" => router.base_url = value::<StringKind, A>(ctx, &mut map, &name)?,
                "apiKeyEnv" => router.api_key_env = value::<StringKind, A>(ctx, &mut map, &name)?,
                "contextWindow" => {
                    router.context_window = value::<IntKind, A>(ctx, &mut map, &name)?;
                }
                "maxTokens" => router.max_tokens = value::<IntKind, A>(ctx, &mut map, &name)?,
                _ => return Err(unknown::<Self, A::Error>(ctx, name)),
            }
        }
        Ok(router)
    }
}

struct ConfigKind;

impl Kind for ConfigKind {
    type Out = UserConfig;
    const GO_TYPE: &'static str = "main.userConfig";

    fn visit_map<'de, A: MapAccess<'de>>(ctx: Ctx<'_>, mut map: A) -> Result<UserConfig, A::Error> {
        let mut seen = BTreeSet::new();
        let mut c = UserConfig::default();
        while let Some(name) = next_name(ctx, &mut map, &mut seen)? {
            match name.as_str() {
                "default" => c.default = value::<StringKind, A>(ctx, &mut map, &name)?,
                "providers" => {
                    c.providers = value::<MapKind<StringKind>, A>(ctx, &mut map, &name)?;
                }
                "callers" => c.callers = value::<MapKind<StringKind>, A>(ctx, &mut map, &name)?,
                "roles" => c.roles = value::<MapKind<RoleKind>, A>(ctx, &mut map, &name)?,
                "aliases" => c.aliases = value::<MapKind<StringKind>, A>(ctx, &mut map, &name)?,
                "access" => c.access = value::<StringKind, A>(ctx, &mut map, &name)?,
                "router" => c.router = value::<StringKind, A>(ctx, &mut map, &name)?,
                "routers" => c.routers = value::<MapKind<RouterKind>, A>(ctx, &mut map, &name)?,
                _ => return Err(unknown::<Self, A::Error>(ctx, name)),
            }
        }
        Ok(c)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn err(json: &str) -> String {
        match decode(json.as_bytes()) {
            Ok(c) => panic!("{json} decoded to {c:?}"),
            Err(e) => e.to_string(),
        }
    }

    #[test]
    fn rejects_duplicates_in_structs_and_maps() {
        assert_eq!(
            err(r#"{"default":"sol","default":"sonnet"}"#),
            r#"jsontext: duplicate object member name "default""#
        );
        assert_eq!(
            err(r#"{"providers":{"codex":"sol","codex":"opus"}}"#),
            r#"jsontext: duplicate object member name "codex" within "/providers""#
        );
    }

    #[test]
    fn names_are_case_sensitive_and_closed() {
        assert_eq!(
            err(r#"{"Default":"sol"}"#),
            r#"json: cannot unmarshal JSON string into Go main.userConfig: unknown object member name "Default""#
        );
        assert_eq!(
            err(r#"{"roles":{"a/b":{"model":"sonnet","Model":"x"}}}"#),
            r#"json: cannot unmarshal JSON string into Go main.roleConfig: unknown object member name "Model" within "/roles/a~1b""#
        );
    }

    #[test]
    fn nested_null_is_zero_and_top_level_null_is_rejected() {
        let c =
            decode(br#"{"providers":null,"roles":{"x":null},"default":null}"#).expect("decodes");
        assert!(c.providers.is_empty() && c.default.is_empty());
        assert_eq!(c.roles.get("x"), Some(&RoleConfig::default()));
        assert_eq!(err(" null "), "expected a configuration object");
    }

    #[test]
    fn reports_the_first_error_in_document_order() {
        assert!(err(r#"{"Default":1,"x":}"#).contains(r#"unknown object member name "Default""#));
        assert_eq!(
            err(r#"{"default":1"#),
            r#"json: cannot unmarshal JSON number into Go string within "/default""#
        );
        assert_eq!(err(""), "jsontext: unexpected EOF");
        assert!(err("{} x").starts_with("jsontext: "));
    }

    #[test]
    fn integers_follow_go_int_rules() {
        let router = |n: &str| format!(r#"{{"routers":{{"a":{{"contextWindow":{n}}}}}}}"#);
        assert_eq!(
            err(&router("1.0")),
            r#"json: cannot unmarshal JSON number 1.0 into Go int within "/routers/a/contextWindow": invalid syntax"#
        );
        assert!(err(&router("-0.0")).ends_with("invalid syntax"));
        assert!(err(&router("99999999999999999999")).ends_with("value out of range"));
        assert!(err(&router(r#""1""#)).contains("JSON string into Go int"));
        assert!(decode(router("-0").as_bytes()).is_ok());
    }

    #[test]
    fn kinds_are_reported_with_go_types() {
        assert_eq!(
            err("[]"),
            "json: cannot unmarshal JSON array into Go main.userConfig"
        );
        assert_eq!(
            err(r#"{"providers":[]}"#),
            r#"json: cannot unmarshal JSON array into Go map[string]string within "/providers""#
        );
        assert_eq!(
            err(r#"{"default":true}"#),
            r#"json: cannot unmarshal JSON boolean into Go string within "/default""#
        );
        assert_eq!(
            err(r#"{"roles":{"x":"y"}}"#),
            r#"json: cannot unmarshal JSON string into Go main.roleConfig within "/roles/x""#
        );
        assert_eq!(
            err(r#"{"roles":{"x":{"tools":{"allow":["Read",1]}}}}"#),
            r#"json: cannot unmarshal JSON number into Go string within "/roles/x/tools/allow/1""#
        );
        assert_eq!(
            err(r#"{"roles":{"x":{"tools":{"only":[]}}}}"#),
            r#"json: cannot unmarshal JSON string into Go main.toolFilter: unknown object member name "only" within "/roles/x/tools""#
        );
    }

    #[test]
    fn rejects_invalid_text() {
        assert!(decode(b"{\"default\":\"\xff\"}").is_err());
        assert!(decode(br#"{"default":"\ud800"}"#).is_err());
        assert!(decode("\u{feff}{}".as_bytes()).is_err());
    }
}
