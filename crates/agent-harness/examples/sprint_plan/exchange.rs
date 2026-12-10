use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::io::{BufRead, Write};
use std::path::Path;

use anyhow::{Context, Result, bail, ensure};
use serde::Serialize;
use serde::de::{self, Deserialize, Deserializer, MapAccess, SeqAccess, Visitor};

/// Persistent foreground JSONL exchange over the process's stdin/stdout pipes.
/// Keeping one buffered reader for the entire process prevents losing
/// pipelined replies between exchanges.
pub(crate) struct Exchange<R, W> {
    reader: R,
    writer: W,
}

#[derive(Serialize)]
struct QuestionsRequest<'a> {
    #[serde(rename = "type")]
    kind: &'static str,
    briefing: &'a str,
    questions: Vec<QuestionItem<'a>>,
}

#[derive(Serialize)]
struct QuestionItem<'a> {
    id: &'a str,
    text: &'a str,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct AnswersReply {
    answers: BTreeMap<String, String>,
}

#[derive(Serialize)]
struct ApprovalRequest<'a> {
    #[serde(rename = "type")]
    kind: &'static str,
    candidate: &'a str,
    destination: &'a str,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct ApprovalReply {
    approved: bool,
}

#[derive(Serialize)]
#[serde(tag = "status", rename_all = "lowercase")]
enum ResultPayload<'a> {
    Published { plan: &'a str },
    Declined { candidate: &'a str },
}

#[derive(Serialize)]
struct ResultMessage<'a> {
    #[serde(rename = "type")]
    kind: &'static str,
    #[serde(flatten)]
    payload: ResultPayload<'a>,
}

/// Final planner publication outcome written as the last JSONL line on stdout.
pub(crate) enum Outcome<'a> {
    Published { plan: &'a Path },
    Declined { candidate: &'a Path },
}

/// Sentinel type whose `Deserialize` impl recursively rejects duplicate object
/// keys at every nesting level in a JSON value.
struct UniqueKeys;

impl<'de> Deserialize<'de> for UniqueKeys {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> std::result::Result<Self, D::Error> {
        struct UniqueVisitor;

        impl<'de> Visitor<'de> for UniqueVisitor {
            type Value = UniqueKeys;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("any valid JSON value with unique object keys")
            }

            fn visit_bool<E: de::Error>(self, _: bool) -> std::result::Result<UniqueKeys, E> {
                Ok(UniqueKeys)
            }

            fn visit_i64<E: de::Error>(self, _: i64) -> std::result::Result<UniqueKeys, E> {
                Ok(UniqueKeys)
            }

            fn visit_u64<E: de::Error>(self, _: u64) -> std::result::Result<UniqueKeys, E> {
                Ok(UniqueKeys)
            }

            fn visit_f64<E: de::Error>(self, _: f64) -> std::result::Result<UniqueKeys, E> {
                Ok(UniqueKeys)
            }

            fn visit_str<E: de::Error>(self, _: &str) -> std::result::Result<UniqueKeys, E> {
                Ok(UniqueKeys)
            }

            fn visit_unit<E: de::Error>(self) -> std::result::Result<UniqueKeys, E> {
                Ok(UniqueKeys)
            }

            fn visit_seq<A: SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> std::result::Result<UniqueKeys, A::Error> {
                while seq.next_element::<UniqueKeys>()?.is_some() {}
                Ok(UniqueKeys)
            }

            fn visit_map<A: MapAccess<'de>>(
                self,
                mut map: A,
            ) -> std::result::Result<UniqueKeys, A::Error> {
                let mut seen = BTreeSet::new();
                while let Some(key) = map.next_key::<String>()? {
                    if !seen.insert(key.clone()) {
                        return Err(de::Error::custom(format!("duplicate JSON key {key:?}")));
                    }
                    let _ = map.next_value::<UniqueKeys>()?;
                }
                Ok(UniqueKeys)
            }
        }

        deserializer.deserialize_any(UniqueVisitor)
    }
}

impl<R: BufRead, W: Write> Exchange<R, W> {
    pub(crate) fn new(reader: R, writer: W) -> Self {
        Self { reader, writer }
    }

    fn write_json_line<T: Serialize>(&mut self, value: &T) -> Result<()> {
        let line = serde_json::to_string(value).context("serialize JSONL message")?;
        writeln!(self.writer, "{line}").context("write JSONL message to stdout")?;
        self.writer.flush().context("flush JSONL stdout")?;
        Ok(())
    }

    fn read_json_line<T: for<'de> Deserialize<'de>>(&mut self, stage: &str) -> Result<T> {
        let mut line = String::new();
        let bytes = self
            .reader
            .read_line(&mut line)
            .with_context(|| format!("read {stage} reply from stdin"))?;
        if bytes == 0 {
            bail!("interrupted by EOF while awaiting {stage} reply");
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.trim().is_empty() {
            bail!("malformed {stage} reply: empty line");
        }
        serde_json::from_str::<UniqueKeys>(trimmed)
            .with_context(|| format!("validate {stage} reply JSON"))?;
        serde_json::from_str(trimmed).with_context(|| format!("parse {stage} reply JSON"))
    }

    /// Runs the single batched interview exchange.
    ///
    /// Skips stdout/stdin I/O completely when `questions` is empty.
    /// Rejects missing, extra, or duplicate answer keys; blank strings are valid answers.
    pub(crate) fn ask_all(
        &mut self,
        briefing: &str,
        questions: &[(String, String)],
    ) -> Result<BTreeMap<String, String>> {
        ensure!(
            questions.len() <= 4,
            "interview returned {} questions (maximum 4)",
            questions.len()
        );
        if questions.is_empty() {
            return Ok(BTreeMap::new());
        }
        let expected_ids: BTreeSet<&str> = questions.iter().map(|(id, _)| id.as_str()).collect();
        ensure!(
            expected_ids.len() == questions.len(),
            "interview question IDs must be unique"
        );
        let request = QuestionsRequest {
            kind: "questions",
            briefing,
            questions: questions
                .iter()
                .map(|(id, text)| QuestionItem {
                    id: id.as_str(),
                    text: text.as_str(),
                })
                .collect(),
        };
        self.write_json_line(&request)?;
        let reply: AnswersReply = self.read_json_line("interview")?;
        let actual_ids: BTreeSet<&str> = reply.answers.keys().map(String::as_str).collect();
        if actual_ids != expected_ids {
            let missing: Vec<&str> = expected_ids.difference(&actual_ids).copied().collect();
            let extra: Vec<&str> = actual_ids.difference(&expected_ids).copied().collect();
            bail!(
                "interview answer IDs mismatch (missing: {:?}, extra: {:?})",
                missing,
                extra
            );
        }
        Ok(reply.answers)
    }

    /// Emits an approval request naming both candidate and destination and
    /// awaits a strictly typed `{"approved": bool}` reply.
    pub(crate) fn request_approval(
        &mut self,
        candidate: &Path,
        destination: &Path,
    ) -> Result<bool> {
        let candidate_str = candidate.to_string_lossy();
        let destination_str = destination.to_string_lossy();
        let request = ApprovalRequest {
            kind: "approval",
            candidate: candidate_str.as_ref(),
            destination: destination_str.as_ref(),
        };
        self.write_json_line(&request)?;
        let reply: ApprovalReply = self.read_json_line("approval")?;
        Ok(reply.approved)
    }

    /// Emits the final `published` or `declined` JSONL result line.
    pub(crate) fn emit_result(&mut self, outcome: Outcome<'_>) -> Result<()> {
        let msg = match outcome {
            Outcome::Published { plan } => ResultMessage {
                kind: "result",
                payload: ResultPayload::Published {
                    plan: &plan.to_string_lossy(),
                },
            },
            Outcome::Declined { candidate } => ResultMessage {
                kind: "result",
                payload: ResultPayload::Declined {
                    candidate: &candidate.to_string_lossy(),
                },
            },
        };
        self.write_json_line(&msg)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn empty_interview_skips_exchange() {
        let mut out = Vec::new();
        let mut ex = Exchange::new(Cursor::new(b""), &mut out);
        let answers = ex.ask_all("ignored", &[]).expect("empty interview");
        assert!(answers.is_empty());
        assert!(out.is_empty());
    }

    #[test]
    fn ask_all_accepts_blank_answers_and_rejects_missing_extra_or_duplicate_ids() {
        let input = b"{\"answers\":{\"q1\":\"three routes\",\"q2\":\"\"}}\n";
        let mut out = Vec::new();
        let mut ex = Exchange::new(Cursor::new(input), &mut out);
        let qs = vec![
            ("q1".to_owned(), "How many routes?".to_owned()),
            ("q2".to_owned(), "Any extra note?".to_owned()),
        ];
        let answers = ex.ask_all("Tradeoff briefing", &qs).expect("answers");
        assert_eq!(answers["q1"], "three routes");
        assert_eq!(answers["q2"], "");
        let emitted: serde_json::Value = serde_json::from_slice(&out).expect("emitted valid jsonl");
        assert_eq!(emitted["type"], "questions");
        assert_eq!(emitted["briefing"], "Tradeoff briefing");
        assert_eq!(emitted["questions"][0]["id"], "q1");

        // Extra ID rejected
        let mut out = Vec::new();
        let mut ex = Exchange::new(
            Cursor::new(b"{\"answers\":{\"q1\":\"a\",\"q2\":\"b\",\"q3\":\"c\"}}\n"),
            &mut out,
        );
        let err = ex.ask_all("b", &qs).expect_err("extra key");
        assert!(err.to_string().contains("extra"));

        // Missing ID rejected
        let mut out = Vec::new();
        let mut ex = Exchange::new(Cursor::new(b"{\"answers\":{\"q1\":\"a\"}}\n"), &mut out);
        let err = ex.ask_all("b", &qs).expect_err("missing key");
        assert!(err.to_string().contains("missing"));

        // Duplicate answer key rejected (must not silently overwrite)
        let mut out = Vec::new();
        let mut ex = Exchange::new(
            Cursor::new(b"{\"answers\":{\"q1\":\"first\",\"q1\":\"second\",\"q2\":\"\"}}\n"),
            &mut out,
        );
        let err = ex.ask_all("b", &qs).expect_err("duplicate key");
        assert!(format!("{err:#}").contains("duplicate JSON key"), "{err:#}");
    }

    #[test]
    fn approval_requires_strict_boolean_without_unknown_or_duplicate_fields() {
        let mut out = Vec::new();
        let mut ex = Exchange::new(Cursor::new(b"{\"approved\":true}\n"), &mut out);
        assert!(
            ex.request_approval(Path::new("/tmp/cand.md"), Path::new("/tmp/dest.md"))
                .expect("approved")
        );

        let mut out = Vec::new();
        let mut ex = Exchange::new(Cursor::new(b"{\"approved\":\"true\"}\n"), &mut out);
        assert!(
            ex.request_approval(Path::new("/tmp/cand.md"), Path::new("/tmp/dest.md"))
                .is_err()
        );

        let mut out = Vec::new();
        let mut ex = Exchange::new(Cursor::new(b"{\"approved\":true,\"extra\":1}\n"), &mut out);
        assert!(
            ex.request_approval(Path::new("/tmp/cand.md"), Path::new("/tmp/dest.md"))
                .is_err()
        );

        let mut out = Vec::new();
        let mut ex = Exchange::new(
            Cursor::new(b"{\"approved\":false,\"approved\":true}\n"),
            &mut out,
        );
        let err = ex
            .request_approval(Path::new("/tmp/cand.md"), Path::new("/tmp/dest.md"))
            .expect_err("duplicate approved key");
        assert!(format!("{err:#}").contains("duplicate JSON key"), "{err:#}");

        let mut out = Vec::new();
        let mut ex = Exchange::new(Cursor::new(b""), &mut out);
        let err = ex
            .request_approval(Path::new("/tmp/cand.md"), Path::new("/tmp/dest.md"))
            .expect_err("eof");
        assert!(err.to_string().contains("EOF"));
    }
}
