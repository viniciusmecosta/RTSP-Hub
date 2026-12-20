use std::collections::BTreeMap;
use std::fmt;

use serde::de::{self, Deserialize, Deserializer, MapAccess, SeqAccess, Visitor};

pub(crate) const MAX_SAFE_INTEGER: i64 = 9_007_199_254_740_991;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum WireError {
    Version,
    Format,
    Limit,
}

pub(crate) type Wire<T> = Result<T, WireError>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Number {
    Integer(i128),
    Fraction,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Json {
    Null,
    Bool(bool),
    Number(Number),
    Text(String),
    Array(Vec<Json>),
    Object(BTreeMap<String, Json>),
}

impl Json {
    pub(crate) fn parse(bytes: &[u8]) -> Wire<Self> {
        serde_json::from_slice(bytes).map_err(|_| WireError::Format)
    }
}

struct JsonVisitor;

impl<'de> Visitor<'de> for JsonVisitor {
    type Value = Json;

    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("a json value without duplicate keys")
    }

    fn visit_bool<E: de::Error>(self, value: bool) -> Result<Json, E> {
        Ok(Json::Bool(value))
    }

    fn visit_i64<E: de::Error>(self, value: i64) -> Result<Json, E> {
        Ok(Json::Number(Number::Integer(i128::from(value))))
    }

    fn visit_u64<E: de::Error>(self, value: u64) -> Result<Json, E> {
        Ok(Json::Number(Number::Integer(i128::from(value))))
    }

    fn visit_f64<E: de::Error>(self, _value: f64) -> Result<Json, E> {
        Ok(Json::Number(Number::Fraction))
    }

    fn visit_str<E: de::Error>(self, value: &str) -> Result<Json, E> {
        Ok(Json::Text(value.to_owned()))
    }

    fn visit_string<E: de::Error>(self, value: String) -> Result<Json, E> {
        Ok(Json::Text(value))
    }

    fn visit_unit<E: de::Error>(self) -> Result<Json, E> {
        Ok(Json::Null)
    }

    fn visit_none<E: de::Error>(self) -> Result<Json, E> {
        Ok(Json::Null)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Json, A::Error> {
        let mut items = Vec::new();
        while let Some(item) = seq.next_element::<Json>()? {
            items.push(item);
        }
        Ok(Json::Array(items))
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Json, A::Error> {
        let mut fields = BTreeMap::new();
        while let Some(key) = map.next_key::<String>()? {
            let value = map.next_value::<Json>()?;
            if fields.insert(key, value).is_some() {
                return Err(de::Error::custom("duplicate key"));
            }
        }
        Ok(Json::Object(fields))
    }
}

impl<'de> Deserialize<'de> for Json {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        deserializer.deserialize_any(JsonVisitor)
    }
}

pub(crate) struct Reader<'a> {
    fields: &'a BTreeMap<String, Json>,
    seen: usize,
}

impl<'a> Reader<'a> {
    pub(crate) fn root(json: &'a Json) -> Wire<Self> {
        match json {
            Json::Object(fields) => Ok(Self { fields, seen: 0 }),
            _ => Err(WireError::Format),
        }
    }

    fn take(&mut self, key: &str) -> Wire<&'a Json> {
        let value = self.fields.get(key).ok_or(WireError::Format)?;
        self.seen += 1;
        Ok(value)
    }

    pub(crate) fn version(&mut self, expected: u32) -> Wire<()> {
        match self.take("version")? {
            Json::Number(Number::Integer(found)) if *found == i128::from(expected) => Ok(()),
            Json::Number(Number::Integer(_)) => Err(WireError::Version),
            _ => Err(WireError::Format),
        }
    }

    pub(crate) fn finish(&self) -> Wire<()> {
        if self.seen == self.fields.len() {
            Ok(())
        } else {
            Err(WireError::Format)
        }
    }

    pub(crate) fn text(&mut self, key: &str) -> Wire<&'a str> {
        match self.take(key)? {
            Json::Text(value) => Ok(value),
            _ => Err(WireError::Format),
        }
    }

    pub(crate) fn id(&mut self, key: &str) -> Wire<u64> {
        decimal(self.take(key)?)
    }

    pub(crate) fn non_zero_id(&mut self, key: &str) -> Wire<u64> {
        match self.id(key)? {
            0 => Err(WireError::Format),
            value => Ok(value),
        }
    }

    pub(crate) fn optional_non_zero_id(&mut self, key: &str) -> Wire<Option<u64>> {
        match self.take(key)? {
            Json::Null => Ok(None),
            value => match decimal(value)? {
                0 => Err(WireError::Format),
                id => Ok(Some(id)),
            },
        }
    }

    pub(crate) fn optional_id(&mut self, key: &str) -> Wire<Option<u64>> {
        match self.take(key)? {
            Json::Null => Ok(None),
            value => decimal(value).map(Some),
        }
    }

    pub(crate) fn integer(&mut self, key: &str, min: i64, max: i64) -> Wire<i64> {
        bounded(self.take(key)?, min, max)
    }

    pub(crate) fn optional_integer(&mut self, key: &str, min: i64, max: i64) -> Wire<Option<i64>> {
        match self.take(key)? {
            Json::Null => Ok(None),
            value => bounded(value, min, max).map(Some),
        }
    }

    pub(crate) fn flag(&mut self, key: &str) -> Wire<bool> {
        match self.take(key)? {
            Json::Bool(value) => Ok(*value),
            _ => Err(WireError::Format),
        }
    }

    pub(crate) fn optional_flag_if_present(&mut self, key: &str) -> Wire<Option<bool>> {
        let Some(value) = self.fields.get(key) else {
            return Ok(None);
        };
        self.seen += 1;
        match value {
            Json::Bool(flag) => Ok(Some(*flag)),
            _ => Err(WireError::Format),
        }
    }

    pub(crate) fn choice<T: Copy>(&mut self, key: &str, table: &[(&str, T)]) -> Wire<T> {
        select(self.take(key)?, table)
    }

    pub(crate) fn optional_choice<T: Copy>(
        &mut self,
        key: &str,
        table: &[(&str, T)],
    ) -> Wire<Option<T>> {
        match self.take(key)? {
            Json::Null => Ok(None),
            value => select(value, table).map(Some),
        }
    }

    pub(crate) fn object(&mut self, key: &str) -> Wire<Reader<'a>> {
        Reader::root(self.take(key)?)
    }

    #[cfg(test)]
    pub(crate) fn optional_object(&mut self, key: &str) -> Wire<Option<Reader<'a>>> {
        match self.take(key)? {
            Json::Null => Ok(None),
            value => Reader::root(value).map(Some),
        }
    }

    #[cfg(test)]
    pub(crate) fn optional_object_if_present(&mut self, key: &str) -> Wire<Option<Reader<'a>>> {
        let Some(value) = self.fields.get(key) else {
            return Ok(None);
        };
        self.seen += 1;
        Reader::root(value).map(Some)
    }

    pub(crate) fn objects(&mut self, key: &str, max: usize, min: usize) -> Wire<Vec<Reader<'a>>> {
        let Json::Array(items) = self.take(key)? else {
            return Err(WireError::Format);
        };
        if items.len() > max {
            return Err(WireError::Limit);
        }
        if items.len() < min {
            return Err(WireError::Format);
        }
        items.iter().map(Reader::root).collect()
    }
}

fn decimal(value: &Json) -> Wire<u64> {
    let Json::Text(text) = value else {
        return Err(WireError::Format);
    };
    let canonical = !text.is_empty()
        && text.len() <= 20
        && text.bytes().all(|byte| byte.is_ascii_digit())
        && (text == "0" || !text.starts_with('0'));
    if !canonical {
        return Err(WireError::Format);
    }
    text.parse::<u64>().map_err(|_| WireError::Format)
}

fn bounded(value: &Json, min: i64, max: i64) -> Wire<i64> {
    let Json::Number(Number::Integer(found)) = value else {
        return Err(WireError::Format);
    };
    if *found < i128::from(min) || *found > i128::from(max) {
        return Err(WireError::Limit);
    }
    i64::try_from(*found).map_err(|_| WireError::Limit)
}

fn select<T: Copy>(value: &Json, table: &[(&str, T)]) -> Wire<T> {
    let Json::Text(text) = value else {
        return Err(WireError::Format);
    };
    table
        .iter()
        .find(|(wire, _)| *wire == text)
        .map(|(_, item)| *item)
        .ok_or(WireError::Format)
}
