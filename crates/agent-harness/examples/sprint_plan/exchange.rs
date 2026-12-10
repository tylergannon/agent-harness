use std::collections::BTreeMap;
use std::fmt;
use std::io::{self, BufRead, Write};
use std::path::Path;

use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serde::de::{self, Deserializer, MapAccess, Visitor};
use serde_json::json;

use crate::plan::AnsweredQuestion;

/// Persistent JSONL exchange over stdin and stdout.
/// Holding one locked stdin handle avoids dropping pipelined replies.
pub(crate) struct Exchange {
    reader: io::StdinLock<'static>,
    writer: io::StdoutLock<'static>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AnswersReply {
    #[serde(deserialize_with = "deserialize_unique_map")]
    answers: BTreeMap<String, String>,
}

fn deserialize_unique_map<'de, D: Deserializer<'de>>(
    deserializer: D,
) -> std::result::Result<BTreeMap<String, String>, D::Error> {
    struct UniqueMapVisitor;
    impl<'de> Visitor<'de> for UniqueMapVisitor {
        type Value = BTreeMap<String, String>;

        fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            f.write_str("a JSON object with unique string keys")
        }

        fn visit_map<A: MapAccess<'de>>(
            self,
            mut map: A,
        ) -> std::result::Result<Self::Value, A::Error> {
            let mut out = BTreeMap::new();
            while let Some((k, v)) = map.next_entry::<String, String>()? {
                if out.insert(k.clone(), v).is_some() {
                    return Err(de::Error::custom(format!("duplicate answer key {k:?}")));
                }
            }
            Ok(out)
        }
    }
    deserializer.deserialize_map(UniqueMapVisitor)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ApprovalReply {
    approved: bool,
}

impl Exchange {
    pub(crate) fn stdio() -> Self {
        Self {
            reader: io::stdin().lock(),
            writer: io::stdout().lock(),
        }
    }

    pub(crate) fn ask_questions(
        &mut self,
        briefing: &str,
        questions: &[String],
    ) -> Result<Vec<AnsweredQuestion>> {
        let numbered: Vec<(String, &str)> = questions
            .iter()
            .enumerate()
            .map(|(i, text)| (format!("q{}", i + 1), text.as_str()))
            .collect();
        let items: Vec<_> = numbered
            .iter()
            .map(|(id, text)| json!({ "id": id, "text": text }))
            .collect();
        self.write_line(&json!({
            "type": "questions",
            "briefing": briefing,
            "questions": items,
        }))?;

        let line = self
            .read_line()?
            .ok_or_else(|| anyhow::anyhow!("caller closed stdin while awaiting answers"))?;
        let mut reply: AnswersReply =
            serde_json::from_str(&line).context("decode caller interview answers")?;

        let mut answered = Vec::with_capacity(numbered.len());
        for (id, text) in numbered {
            let answer = reply
                .answers
                .remove(&id)
                .ok_or_else(|| anyhow::anyhow!("missing answer for question {id:?}"))?;
            answered.push(AnsweredQuestion {
                id,
                question: text.to_owned(),
                answer,
            });
        }
        ensure!(
            reply.answers.is_empty(),
            "unexpected answer key(s): {:?}",
            reply.answers.keys().collect::<Vec<_>>()
        );
        Ok(answered)
    }

    pub(crate) fn request_approval(
        &mut self,
        candidate: &Path,
        destination: &Path,
    ) -> Result<bool> {
        self.write_line(&json!({
            "type": "approval",
            "candidate": candidate.to_string_lossy(),
            "destination": destination.to_string_lossy(),
        }))?;
        let Some(line) = self.read_line()? else {
            bail!(
                "caller closed stdin before approving (candidate preserved at {})",
                candidate.display()
            );
        };
        let reply: ApprovalReply = serde_json::from_str(&line).with_context(|| {
            format!(
                "decode caller approval reply (candidate preserved at {})",
                candidate.display()
            )
        })?;
        Ok(reply.approved)
    }

    pub(crate) fn emit_published(&mut self, plan: &Path) -> Result<()> {
        self.write_line(&json!({
            "type": "result",
            "status": "published",
            "plan": plan.to_string_lossy(),
        }))
    }

    pub(crate) fn emit_declined(&mut self, candidate: &Path) -> Result<()> {
        self.write_line(&json!({
            "type": "result",
            "status": "declined",
            "candidate": candidate.to_string_lossy(),
        }))
    }

    fn write_line(&mut self, msg: &serde_json::Value) -> Result<()> {
        let encoded = serde_json::to_string(msg).context("encode JSONL message")?;
        writeln!(self.writer, "{encoded}").context("write JSONL message to stdout")?;
        self.writer.flush().context("flush stdout")
    }

    fn read_line(&mut self) -> Result<Option<String>> {
        let mut line = String::new();
        if self
            .reader
            .read_line(&mut line)
            .context("read JSONL reply from stdin")?
            == 0
        {
            return Ok(None);
        }
        Ok(Some(line.trim_end_matches(['\r', '\n']).to_owned()))
    }
}
