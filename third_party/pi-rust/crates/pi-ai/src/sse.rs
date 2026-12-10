//! Server-sent events framing over a byte stream.

use futures::{Stream, StreamExt};

/// Largest accepted event, to bound memory on a misbehaving server.
const MAX_EVENT_BYTES: usize = 16 * 1024 * 1024;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SseEvent {
    pub event: Option<String>,
    pub data: String,
}

/// Split a byte stream into SSE events. Bytes are buffered until a full line
/// arrives, so multi-byte UTF-8 characters split across chunks decode correctly.
pub fn sse_events<S, B, E>(body: S) -> impl Stream<Item = Result<SseEvent, String>>
where
    S: Stream<Item = Result<B, E>> + Unpin,
    B: AsRef<[u8]>,
    E: std::error::Error,
{
    limited_sse_events(body, MAX_EVENT_BYTES, usize::MAX)
}

pub(crate) fn limited_sse_events<S, B, E>(
    body: S,
    max_event_bytes: usize,
    max_response_bytes: usize,
) -> impl Stream<Item = Result<SseEvent, String>>
where
    S: Stream<Item = Result<B, E>> + Unpin,
    B: AsRef<[u8]>,
    E: std::error::Error,
{
    assert!(max_event_bytes > 0 && max_event_bytes <= MAX_EVENT_BYTES);
    futures::stream::unfold(
        (body, Vec::<u8>::new(), SseEvent::default(), Vec::<String>::new(), false, 0usize, 0usize),
        move |(mut body, mut buffer, mut current, mut data, mut done, mut frame_bytes, mut response_bytes)| async move {
            loop {
                if let Some(position) = buffer.iter().position(|byte| *byte == b'\n') {
                    let line = buffer[..position].strip_suffix(b"\r").unwrap_or(&buffer[..position]);
                    if !line.is_empty() && frame_bytes.saturating_add(position + 1) > max_event_bytes {
                        return Some((
                            Err(format!("SSE event exceeds {max_event_bytes} bytes")),
                            (body, Vec::new(), SseEvent::default(), Vec::new(), true, 0, response_bytes),
                        ));
                    }
                    let line = String::from_utf8_lossy(line).into_owned();
                    buffer.drain(..=position);
                    if line.is_empty() {
                        frame_bytes = 0;
                        if !data.is_empty() || current.event.is_some() {
                            current.data = data.join("\n");
                            data.clear();
                            let event = std::mem::take(&mut current);
                            return Some((Ok(event), (body, buffer, current, data, done, frame_bytes, response_bytes)));
                        }
                        continue;
                    }
                    frame_bytes = frame_bytes.saturating_add(position + 1);
                    apply_line(&line, &mut current, &mut data);
                    continue;
                }
                if done {
                    if !buffer.is_empty() {
                        if frame_bytes.saturating_add(buffer.len()) > max_event_bytes {
                            return Some((
                                Err(format!("SSE event exceeds {max_event_bytes} bytes")),
                                (body, Vec::new(), SseEvent::default(), Vec::new(), true, 0, response_bytes),
                            ));
                        }
                        let line = String::from_utf8_lossy(&std::mem::take(&mut buffer)).into_owned();
                        apply_line(line.trim_end_matches('\r'), &mut current, &mut data);
                    }
                    if !data.is_empty() {
                        current.data = data.join("\n");
                        data.clear();
                        let event = std::mem::take(&mut current);
                        return Some((Ok(event), (body, buffer, current, data, done, frame_bytes, response_bytes)));
                    }
                    return None;
                }
                match body.next().await {
                    Some(Ok(chunk)) => {
                        response_bytes = response_bytes.saturating_add(chunk.as_ref().len());
                        if response_bytes > max_response_bytes {
                            return Some((
                                Err(format!("SSE response exceeds {max_response_bytes} bytes")),
                                (body, Vec::new(), SseEvent::default(), Vec::new(), true, 0, response_bytes),
                            ));
                        }
                        if buffer.len().saturating_add(chunk.as_ref().len()) > MAX_EVENT_BYTES
                            || (!chunk.as_ref().contains(&b'\n')
                                && frame_bytes.saturating_add(buffer.len()).saturating_add(chunk.as_ref().len())
                                    > max_event_bytes)
                        {
                            return Some((
                                Err(format!("SSE input buffer or event exceeds {max_event_bytes} bytes")),
                                (body, Vec::new(), SseEvent::default(), Vec::new(), true, 0, response_bytes),
                            ));
                        }
                        buffer.extend_from_slice(chunk.as_ref());
                    }
                    Some(Err(error)) => {
                        done = true;
                        buffer.clear();
                        data.clear();
                        let error = Err(crate::request::error_chain(&error));
                        return Some((error, (body, buffer, current, data, done, frame_bytes, response_bytes)));
                    }
                    None => done = true,
                }
            }
        },
    )
}

fn apply_line(line: &str, current: &mut SseEvent, data: &mut Vec<String>) {
    if line.starts_with(':') {
        return;
    }
    let (field, value) = match line.split_once(':') {
        Some((field, value)) => (field, value.strip_prefix(' ').unwrap_or(value)),
        None => (line, ""),
    };
    match field {
        "data" => data.push(value.to_string()),
        "event" => current.event = Some(value.to_string()),
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use futures::StreamExt;

    use super::*;

    #[tokio::test]
    async fn frame_byte_limit_covers_multiline_data_without_counting_previous_records() {
        let data = futures::stream::iter([
            Ok::<_, std::io::Error>(b"data: first\n\n".as_slice()),
            Ok(b"data: ready\n\n".as_slice()),
            Ok(b"data: item-0001\n".as_slice()),
            Ok(b"data: item-0002\n".as_slice()),
            Ok(b"data: item-0003\n\n".as_slice()),
        ]);
        let mut events = std::pin::pin!(limited_sse_events(data, 32, usize::MAX));
        assert_eq!(events.next().await.unwrap().unwrap().data, "first");
        assert_eq!(events.next().await.unwrap().unwrap().data, "ready");
        assert!(events.next().await.unwrap().unwrap_err().contains("exceeds 32 bytes"));
        assert!(events.next().await.is_none());
    }

    #[tokio::test]
    async fn response_limit_counts_every_http_chunk_once() {
        let data = futures::stream::iter([
            Ok::<_, std::io::Error>(b"data: first\n\n".as_slice()),
            Ok(b": arbitrary ignored line\n\n".as_slice()),
        ]);
        let mut events = std::pin::pin!(limited_sse_events(data, 32, 32));
        assert_eq!(events.next().await.unwrap().unwrap().data, "first");
        assert!(events.next().await.unwrap().unwrap_err().contains("response exceeds 32 bytes"));
        assert!(events.next().await.is_none());
    }

    #[tokio::test]
    async fn frames_events_across_chunk_boundaries() {
        let bytes = "event: a\ndata: {\"x\":\"é\"}\r\n\r\n: comment\ndata: one\ndata: two\n\ndata: tail".as_bytes();
        let chunks: Vec<Result<Vec<u8>, std::io::Error>> = bytes.chunks(3).map(|chunk| Ok(chunk.to_vec())).collect();
        let events: Vec<_> = sse_events(futures::stream::iter(chunks)).collect().await;
        let events: Vec<SseEvent> = events.into_iter().map(Result::unwrap).collect();
        assert_eq!(events[0], SseEvent { event: Some("a".into()), data: "{\"x\":\"é\"}".into() });
        assert_eq!(events[1].data, "one\ntwo");
        assert_eq!(events[2].data, "tail");
        assert_eq!(events.len(), 3);
    }
}
