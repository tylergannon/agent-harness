//! Headless Pi runs exercised through the public Store with a synthetic router.
#![cfg(unix)]

use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::Command;
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use agent_harness::policy::Access;
use agent_harness::selection::Request;
use agent_harness::session::{OpenSession, Progress, ResumeRequest, SessionErrorKind, Store};
use agent_harness::turn::{CancelToken, Event, TurnError, channel_observer};
use serde_json::{Value, json};

const KEY_ENV: &str = "PI_SPRINT_FIXTURE_KEY";
const KEY: &str = "synthetic-pi-sprint-key-0006";
const MODEL: &str = "pi/vendor/exact";
const WAIT: Duration = Duration::from_secs(5);

fn child(test: &str) -> bool {
    if std::env::var_os(KEY_ENV).is_some() {
        return true;
    }
    let output = Command::new(std::env::current_exe().expect("fixture executable"))
        .args(["--exact", test, "--nocapture"])
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env(KEY_ENV, KEY)
        .output()
        .expect("launch isolated fixture");
    print!("{}", String::from_utf8_lossy(&output.stdout));
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    false
}

struct Lab {
    temp: tempfile::TempDir,
    store: Store,
    router: TcpListener,
}

impl Lab {
    fn new() -> Self {
        let temp = tempfile::tempdir().expect("temporary lab");
        let root = temp.path().canonicalize().expect("physical root");
        fs::create_dir(root.join("work")).expect("workspace");
        let router = TcpListener::bind(("127.0.0.1", 0)).expect("synthetic HTTP listener");
        router.set_nonblocking(true).expect("bounded accept");
        Self {
            temp,
            store: Store::new(root.join("state")),
            router,
        }
    }

    fn start(&self, access: Access) -> OpenSession {
        let addr = self.router.local_addr().expect("bound endpoint");
        let selected = agent_harness::fresh_selection(
            self.temp.path(),
            &Request {
                router: format!("http://{addr}/v1"),
                api_key_env: KEY_ENV.into(),
                access: Some(access.as_str().into()),
                model: MODEL.into(),
                ..Default::default()
            },
            "shell",
        )
        .expect("fresh selection");
        self.store
            .start(&selected, &self.work())
            .expect("Store admission")
            .with_deadline(Instant::now() + WAIT)
    }

    fn work(&self) -> std::path::PathBuf {
        self.temp.path().join("work")
    }
}

fn native_checkpoint(dir: &std::path::Path) -> Value {
    serde_json::from_slice(&fs::read(dir.join("native.json")).expect("checkpoint"))
        .expect("native identity")
}

fn request(listener: &TcpListener) -> (TcpStream, Value) {
    let start = Instant::now();
    let mut stream = loop {
        match listener.accept() {
            Ok((stream, _)) => break stream,
            Err(e) if e.kind() == io::ErrorKind::WouldBlock && start.elapsed() < WAIT => {
                thread::sleep(Duration::from_millis(5))
            }
            Err(e) => panic!("accept synthetic request: {e}"),
        }
    };
    stream
        .set_nonblocking(false)
        .expect("blocking fixture socket");
    stream.set_read_timeout(Some(WAIT)).expect("read timeout");
    stream.set_write_timeout(Some(WAIT)).expect("write timeout");
    let mut reader = BufReader::new(&mut stream);
    let mut line = String::new();
    reader.read_line(&mut line).expect("request line");
    assert_eq!(line.trim(), "POST /v1/chat/completions HTTP/1.1");
    let mut content_length = 0;
    let mut authenticated = false;
    loop {
        line.clear();
        reader.read_line(&mut line).expect("request header");
        if line.trim().is_empty() {
            break;
        }
        let (name, value) = line.split_once(':').expect("HTTP header");
        match name.to_ascii_lowercase().as_str() {
            "authorization" => authenticated = value.trim() == format!("Bearer {KEY}"),
            "content-length" => {
                content_length = value.trim().parse::<usize>().expect("HTTP length")
            }
            _ => {}
        }
    }
    assert!(authenticated);
    assert!(content_length < 2 * 1024 * 1024);
    let mut body = vec![0; content_length];
    reader.read_exact(&mut body).expect("request body");
    (stream, serde_json::from_slice(&body).expect("JSON body"))
}

fn start_stream(wire: &mut TcpStream) {
    wire.write_all(
        b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n",
    )
    .expect("SSE headers");
}

fn frame(wire: &mut TcpStream, value: &Value) {
    writeln!(wire, "data: {value}\n").expect("SSE frame");
}

fn delta(wire: &mut TcpStream, value: Value) {
    frame(wire, &json!({"choices":[{"delta":value}]}));
}

fn end(wire: &mut TcpStream, reason: &str) {
    frame(
        wire,
        &json!({"choices":[{"delta":{},"finish_reason":reason}],"usage":{
            "prompt_tokens":12,"completion_tokens":8,"prompt_tokens_details":{"cached_tokens":4},
            "completion_tokens_details":{"reasoning_tokens":2}
        }}),
    );
    wire.write_all(b"data: [DONE]\n\n").expect("SSE done");
}

fn tool(index: usize, id: &str, name: &str, args: Value) -> Value {
    json!({"index":index,"id":id,"type":"function","function":{"name":name,"arguments":args.to_string()}})
}

fn collect_event(events: &mut Vec<(String, Value)>, event: &Event) {
    let data: Value = serde_json::from_str(event.data.get()).expect("event data");
    let native: Value = serde_json::from_str(event.native_ref.as_ref().expect("native ref").get())
        .expect("native JSON");
    assert_eq!(native["provider"], "pi");
    assert_eq!(native["sessionID"], data["sessionID"]);
    events.push((event.kind.clone(), data));
}

#[test]
fn fresh_plan_and_reasoning_replay() {
    if !child("fresh_plan_and_reasoning_replay") {
        return;
    }
    plan_resume_close();
}

fn plan_resume_close() {
    let lab = Lab::new();
    fs::write(lab.work().join("note.txt"), "alpha\nbeta\n").expect("workspace fixture");
    let session = lab.start(Access::ReadOnly);
    let id = session.id().to_owned();
    let mut events = Vec::new();
    let report = thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut first, body) = request(&lab.router);
            assert_eq!(body["model"], MODEL);
            assert_eq!(body["max_tokens"], 1024);
            assert!(body.get("stream_options").is_none());
            assert_eq!(body["tools"].as_array().expect("tool array").iter()
                .map(|tool| tool["function"]["name"].as_str().expect("name")).collect::<Vec<_>>(),
                ["read", "grep", "find", "ls", "git_status", "git_diff", "git_log"]);
            assert!(body["messages"].to_string().contains("Return one JSON value matching this JSON Schema."));
            assert!(!body["messages"].to_string().contains("Plan mode:"));
            start_stream(&mut first);
            delta(&mut first, json!({"content":"Looking", "reasoning_content":"inspect first", "tool_calls":[
                {"index":0,"id":"read1","type":"function","function":{"name":"read","arguments":"{\"path\":"}},
                {"index":1,"id":"denied","type":"function","function":{"name":"write","arguments":"{\"path\":"}}
            ]}));
            delta(&mut first, json!({"tool_calls":[
                {"index":1,"function":{"arguments":"\"forbidden.txt\",\"content\":\"bad\"}"}},
                {"index":0,"function":{"arguments":"\"note.txt\",\"offset\":2}"}}
            ]}));
            end(&mut first, "tool_calls");
            drop(first);
            let (mut second, body) = request(&lab.router);
            let messages = body["messages"].as_array().expect("replay");
            let assistant = messages.iter().find(|m| m["role"] == "assistant").expect("assistant replay");
            assert_eq!(assistant["reasoning_content"], "inspect first");
            let tools: Vec<_> = messages.iter().filter(|m| m["role"] == "tool").collect();
            assert_eq!(tools.len(), 2);
            assert_eq!(tools[0]["content"], "beta\n");
            assert!(tools[1]["content"].to_string().contains("not found"));
            start_stream(&mut second);
            delta(&mut second, json!({"content":"```json\n{\"ok\":true}\n```"}));
            end(&mut second, "stop");
        });
        let report = session.run_turn(
            "inspect",
            Some(r#"{"type":"object","required":["ok"]}"#),
            &mut |p| {
                if let Progress::Event(event) = p {
                    collect_event(&mut events, event);
                }
                Ok(())
            },
            &CancelToken::new(),
        );
        peer.join().expect("synthetic router completed");
        report
    });
    let result = report.result.expect("fresh Pi turn");
    assert_eq!(result.output, r#"{"ok":true}"#);
    let usage = result.usage.expect("usage");
    assert_eq!(usage[MODEL].tokens.input, 16.0);
    assert_eq!(usage[MODEL].tokens.output, 12.0);
    assert_eq!(usage[MODEL].tokens.reasoning, 4.0);
    assert_eq!(usage[MODEL].tokens.cache.read, 8.0);
    assert!(!lab.work().join("forbidden.txt").exists());
    assert!(report.resumable);
    assert!(report.pending_run.is_none());
    assert_eq!(
        events
            .iter()
            .find(|(kind, _)| kind == "session.text.delta")
            .expect("text ordinal")
            .1["ordinal"],
        0
    );
    let complete = events
        .iter()
        .find(|(kind, event)| kind == "session.tool.called" && event["id"] == "read1")
        .expect("tool called");
    assert_eq!(complete.1["input"], json!({"offset":2,"path":"note.txt"}));
    let denied = events
        .iter()
        .find(|(kind, event)| kind == "session.tool.failed" && event["id"] == "denied")
        .expect("failed tool");
    assert_eq!(
        denied.1["error"]["Content"][0]["text"],
        "Tool write not found"
    );
    let report_path = report.run_dir.expect("run").join("run.json");
    let saved = fs::read_to_string(report_path).expect("run record");
    assert!(!saved.contains(KEY));
    let before = native_checkpoint(&lab.store.session_dir(&id));
    let resumed = lab
        .store
        .resume(&id, &ResumeRequest::default())
        .expect("Go v3 resume");
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, body) = request(&lab.router);
            assert!(body["messages"].to_string().contains("beta"));
            assert!(body["messages"].to_string().contains("inspect first"));
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"retained"}));
            end(&mut wire, "stop");
        });
        let report = resumed.run_turn("continue", None, &mut |_| Ok(()), &CancelToken::new());
        assert_eq!(
            report.result.expect("second Pi turn").output,
            r#""retained""#
        );
        assert!(report.resumable);
        peer.join().expect("continuation router");
    });
    let after = native_checkpoint(&lab.store.session_dir(&id));
    assert_eq!(before["NativeID"], after["NativeID"]);
    assert_ne!(after["NativeID"], after["ID"]);
    let close = lab.store.close(&id, WAIT).expect("local Pi close");
    assert!(!close.release_unconfirmed);
}

#[test]
fn workspace_prompt_lists_readable_skills_and_is_captured_on_resume() {
    if !child("workspace_prompt_lists_readable_skills_and_is_captured_on_resume") {
        return;
    }
    const SKILL: &str =
        "---\nname: 'fixture <skill>'\ndescription: 'Read & inspect'\n---\nSkill body marker.\n";
    let lab = Lab::new();
    let pi = lab.work().join(".pi");
    let skill = pi.join("skills/local&fixture/SKILL.md");
    fs::create_dir_all(skill.parent().expect("skill directory")).expect("workspace resources");
    fs::write(&skill, SKILL).expect("local skill");
    fs::write(pi.join("SYSTEM.md"), format!("Workspace base\n{KEY}\n")).expect("preamble");
    fs::write(pi.join("APPEND_SYSTEM.md"), "Workspace append").expect("addendum");
    fs::write(
        lab.temp.path().join("AGENTS.override.md"),
        "Ancestor override",
    )
    .expect("ancestor instructions");
    fs::write(lab.temp.path().join("AGENTS.md"), "Shadowed instructions")
        .expect("ancestor fallback");
    let skill = skill.canonicalize().expect("physical skill path");
    let location = skill
        .to_str()
        .expect("UTF-8 fixture path")
        .replace('&', "&amp;");

    let session = lab.start(Access::ReadOnly);
    let id = session.id().to_owned();
    let mut events = Vec::new();
    let captured = thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, body) = request(&lab.router);
            let message = &body["messages"][0];
            assert_eq!(message["role"], "system");
            let system = message["content"].as_str().expect("system text");
            assert!(system.starts_with("Workspace base\n[redacted]\n\n<tools>\n"));
            let mut previous = 0;
            for section in [
                "<tools>",
                "<rules>",
                "<addendum>\nWorkspace append",
                "<project_context>",
                "Ancestor override",
                "<available_skills>",
                "<cwd>",
            ] {
                let position = system.find(section).expect(section);
                assert!(position > previous, "section order for {section}");
                previous = position;
            }
            for absent in [
                KEY,
                "Skill body marker.",
                "Shadowed instructions",
                "<docs>",
                "Pi documentation",
            ] {
                assert!(
                    !system.contains(absent),
                    "unexpected prompt content {absent}"
                );
            }
            assert!(system.contains("<name>fixture &lt;skill&gt;</name>"));
            assert!(system.contains("<description>Read &amp; inspect</description>"));
            assert!(system.contains(&format!("<location>{location}</location>")));
            let offered = body["tools"]
                .as_array()
                .expect("wire tools")
                .iter()
                .map(|tool| tool["function"]["name"].as_str().expect("tool name"))
                .collect::<Vec<_>>();
            let (_, prompt_tools) = system.split_once("<tools>\n").expect("tools section");
            let prompt_tools = prompt_tools
                .lines()
                .take_while(|line| !line.is_empty())
                .map(|line| {
                    let (name, _) = line.split_once(':').expect("tool description");
                    name.strip_prefix("- ").expect("tool name")
                })
                .collect::<Vec<_>>();
            assert_eq!(
                offered,
                ["read", "grep", "find", "ls", "git_status", "git_diff", "git_log"]
            );
            assert_eq!(prompt_tools, offered);

            start_stream(&mut wire);
            delta(&mut wire, json!({"tool_calls":[
                tool(0, "skill-read", "read", json!({"path":skill})),
                tool(1, "denied-write", "write", json!({"path":"forbidden.txt","content":"bad"}))
            ]}));
            end(&mut wire, "tool_calls");
            drop(wire);

            let (mut wire, results) = request(&lab.router);
            let tools = results["messages"]
                .as_array()
                .expect("messages")
                .iter()
                .filter(|message| message["role"] == "tool")
                .collect::<Vec<_>>();
            assert_eq!(tools.len(), 2);
            assert_eq!(tools[0]["tool_call_id"], "skill-read");
            assert_eq!(tools[0]["content"], SKILL);
            assert_eq!(tools[1]["tool_call_id"], "denied-write");
            assert_eq!(tools[1]["content"], "Tool write not found");
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"skill loaded"}));
            end(&mut wire, "stop");
            message.clone()
        });
        let report = session.run_turn(
            "Read the local skill",
            None,
            &mut |progress| {
                if let Progress::Event(event) = progress {
                    collect_event(&mut events, event);
                }
                Ok(())
            },
            &CancelToken::new(),
        );
        let captured = peer.join().expect("workspace prompt router");
        assert_eq!(
            report.result.expect("first turn").output,
            r#""skill loaded""#
        );
        assert!(report.resumable && report.pending_run.is_none());
        captured
    });
    assert!(!lab.work().join("forbidden.txt").exists());
    let native_id = events.first().expect("fresh events").1["sessionID"].clone();
    assert!(native_id.as_str().is_some_and(|id| !id.is_empty()));

    fs::write(pi.join("SYSTEM.md"), "Changed preamble").expect("edit preamble");
    fs::write(pi.join("APPEND_SYSTEM.md"), "Changed addendum").expect("edit addendum");
    fs::write(skill, "---\ndescription: Changed skill\n---\n").expect("edit skill");
    let resumed = lab
        .store
        .resume(&id, &ResumeRequest::default())
        .expect("resume workspace session")
        .with_deadline(Instant::now() + WAIT);
    events.clear();
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, body) = request(&lab.router);
            let systems = body["messages"]
                .as_array()
                .expect("resumed messages")
                .iter()
                .filter(|message| message["role"] == "system")
                .collect::<Vec<_>>();
            assert_eq!(systems, [&captured]);
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"continued"}));
            end(&mut wire, "stop");
        });
        let report = resumed.run_turn(
            "Continue",
            None,
            &mut |progress| {
                if let Progress::Event(event) = progress {
                    collect_event(&mut events, event);
                }
                Ok(())
            },
            &CancelToken::new(),
        );
        peer.join().expect("resume router");
        assert_eq!(
            report.result.expect("resumed turn").output,
            r#""continued""#
        );
        assert!(report.resumable && report.pending_run.is_none());
    });
    assert!(!events.is_empty());
    assert!(
        events
            .iter()
            .all(|(_, event)| event["sessionID"] == native_id)
    );
    assert!(
        !lab.store
            .close(&id, WAIT)
            .expect("close")
            .release_unconfirmed
    );
}

#[test]
fn fresh_run_mutations_and_bash_isolation() {
    if !child("fresh_run_mutations_and_bash_isolation") {
        return;
    }
    let lab = Lab::new();
    let session = lab.start(Access::Full);
    let dir = session.dir().to_owned();
    let mut events = Vec::new();
    let report = thread::scope(|scope| {
        let peer = scope.spawn(|| {
            for (name, input) in [
                ("write", json!({"path":"greeting.txt","content":"hello\n"})),
                ("edit", json!({"path":"greeting.txt","edits":[{"oldText":"hello","newText":"world"}]})),
                ("bash", json!({"command":"printf '%s' \"${PI_SPRINT_FIXTURE_KEY-canary-absent}\"; printf '!' >&2"})),
                ("bash", json!({"command":"printf 'fixture failure'; exit 7"})),
            ] {
                let (mut wire, _) = request(&lab.router);
                start_stream(&mut wire);
                delta(&mut wire, json!({"tool_calls":[tool(0, name, name, input)]}));
                end(&mut wire, "tool_calls");
            }
            let (mut wire, body) = request(&lab.router);
            let history = body["messages"].to_string();
            assert!(history.contains("canary-absent!"));
            assert!(history.contains("Command exited with code 7"));
            assert!(!history.contains(KEY));
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"done"}));
            end(&mut wire, "stop");
        });
        let report = session.run_turn(
            "write and edit",
            None,
            &mut |p| {
                if let Progress::Event(event) = p {
                    collect_event(&mut events, event);
                }
                Ok(())
            },
            &CancelToken::new(),
        );
        peer.join().expect("synthetic router completed");
        report
    });
    assert_eq!(report.result.expect("run").output, r#""done""#);
    assert_eq!(
        fs::read_to_string(lab.work().join("greeting.txt")).expect("edited file"),
        "world\n"
    );
    let saved = native_checkpoint(&dir);
    let history =
        fs::read_to_string(saved["History"].as_str().expect("history path")).expect("journal");
    assert_eq!(history.matches("\"type\":\"mutation_started\"").count(), 4);
    assert_eq!(history.matches("\"type\":\"mutation_finished\"").count(), 4);
    assert!(!history.contains(KEY));
    println!(
        "synthetic run output=done; edited=world; credential=absent; mutation records=4/4; events={}",
        events.len()
    );
}

#[test]
fn cancelled_full_observer_releases_http() {
    if !child("cancelled_full_observer_releases_http") {
        return;
    }
    let lab = Lab::new();
    let session = lab.start(Access::Full);
    let cancel = CancelToken::new();
    let (mut observer, _receiver) = channel_observer(1, cancel.clone());
    let (started, ready) = mpsc::sync_channel(0);
    let elapsed = thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, _) = request(&lab.router);
            start_stream(&mut wire);
            for index in 0..16 {
                delta(&mut wire, json!({"content":format!("chunk-{index}")}));
            }
            started.send(()).expect("started");
            wire.set_read_timeout(Some(Duration::from_secs(1))).expect("cleanup budget");
            let closed = wire.read(&mut [0]);
            assert!(matches!(closed, Ok(0)) || matches!(closed, Err(ref err) if err.kind() == io::ErrorKind::ConnectionReset), "{closed:?}");
        });
        let runner = scope.spawn(|| {
            session.run_turn(
                "pause",
                None,
                &mut |p| {
                    if let Progress::Event(event) = p {
                        observer(event)
                    } else {
                        Ok(())
                    }
                },
                &cancel,
            )
        });
        ready.recv_timeout(WAIT).expect("provider streaming");
        thread::sleep(Duration::from_millis(50));
        let at = Instant::now();
        cancel.cancel();
        peer.join().expect("provider connection closed");
        let socket_elapsed = at.elapsed();
        let result = runner.join().expect("public operation returned");
        assert!(
            socket_elapsed < Duration::from_secs(1),
            "provider socket took {socket_elapsed:?}"
        );
        assert!(matches!(
            result.result,
            Err(TurnError::DeliveryUncertain { .. })
        ));
        (socket_elapsed, at.elapsed())
    });
    assert!(elapsed.1 < Duration::from_secs(3));
    println!(
        "paused observer HTTP closed in {} ms; public return in {} ms",
        elapsed.0.as_millis(),
        elapsed.1.as_millis()
    );
}

#[test]
fn redirect_does_not_forward_auth_or_error_body() {
    if !child("redirect_does_not_forward_auth_or_error_body") {
        return;
    }
    let lab = Lab::new();
    let session = lab.start(Access::Full);
    let report = thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, _) = request(&lab.router);
            write!(wire, "HTTP/1.1 307 Temporary Redirect\r\nLocation: /leak\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{KEY}", KEY.len()).expect("redirect");
        });
        let report = session.run_turn("redirect", None, &mut |_| Ok(()), &CancelToken::new());
        peer.join().expect("synthetic router completed");
        report
    });
    let error = report.result.expect_err("redirect rejected").to_string();
    assert!(error.contains("307"));
    assert!(!error.contains(KEY));
    assert!(matches!(lab.router.accept(), Err(e) if e.kind() == io::ErrorKind::WouldBlock));
    println!("redirect=307; requests=1; response body omitted");
}

#[test]
fn steer_is_receipted_by_consumption_and_sealed() {
    if !child("steer_is_receipted_by_consumption_and_sealed") {
        return;
    }
    let lab = Lab::new();
    let session = lab.start(Access::ReadOnly);
    let steering = session.steering();
    assert!(!steering.steer("before").expect("inactive"));
    let (started, ready) = mpsc::sync_channel(0);
    let (release, release_first) = mpsc::sync_channel(0);
    let (one, first) = mpsc::sync_channel(1);
    let (two, second) = mpsc::sync_channel(1);
    thread::scope(|scope| {
        let peer = scope.spawn(move || {
            let (mut wire, _) = request(&lab.router);
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"initial"}));
            started.send(()).expect("provider started");
            release_first
                .recv_timeout(WAIT)
                .expect("release first call");
            end(&mut wire, "stop");
            drop(wire);
            for count in 1..=2 {
                let (mut wire, body) = request(&lab.router);
                assert_eq!(
                    body["messages"]
                        .to_string()
                        .matches("duplicate steer")
                        .count(),
                    count
                );
                start_stream(&mut wire);
                delta(
                    &mut wire,
                    json!({"content": if count == 2 {"finished"} else {"follow through"}}),
                );
                end(&mut wire, "stop");
            }
        });
        let runner =
            scope.spawn(|| session.run_turn("steer", None, &mut |_| Ok(()), &CancelToken::new()));
        ready.recv_timeout(WAIT).expect("provider streaming");
        scope.spawn(|| {
            one.send(steering.steer("duplicate steer"))
                .expect("first receipt channel")
        });
        scope.spawn(|| {
            two.send(steering.steer("duplicate steer"))
                .expect("second receipt channel")
        });
        assert!(
            first.recv_timeout(Duration::from_millis(80)).is_err(),
            "admission is not a receipt"
        );
        assert!(
            second.try_recv().is_err(),
            "duplicate admission is not a receipt"
        );
        release.send(()).expect("settle first response");
        assert_eq!(first.recv_timeout(WAIT).expect("first receipt"), Ok(true));
        assert_eq!(second.recv_timeout(WAIT).expect("second receipt"), Ok(true));
        peer.join().expect("fixture router completed");
        assert_eq!(
            runner
                .join()
                .expect("turn thread")
                .result
                .expect("turn")
                .output,
            r#""finished""#
        );
        assert!(!steering.steer("after").expect("settled"));
    });
    println!(
        "steering=two identical messages, two consumption receipts, inactive before and after"
    );
}

#[test]
fn bash_group_stops_while_sync_observer_is_blocked() {
    if !child("bash_group_stops_while_sync_observer_is_blocked") {
        return;
    }
    let lab = Lab::new();
    let session = lab.start(Access::Full);
    let state = session.dir().to_owned();
    let cancel = CancelToken::new();
    let (start, started) = mpsc::sync_channel(0);
    let (release, callback) = mpsc::sync_channel(0);
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, _) = request(&lab.router);
            start_stream(&mut wire);
            delta(&mut wire, json!({"tool_calls":[tool(0,"bash-scope", "bash", json!({
                "command":"sleep 3 & child=$!; printf '%s' \"$child\" > child-pid; wait \"$child\"; printf done > late-effect"
            }))]}));
            end(&mut wire, "tool_calls");
        });
        let runner_cancel = cancel.clone();
        let runner = scope.spawn(move || {
            session.run_turn(
                "start Bash",
                None,
                &mut |progress| {
                    if let Progress::Event(event) = progress
                        && event.kind == "session.tool.called"
                    {
                        start.send(()).expect("observer reached tool invocation");
                        callback.recv_timeout(WAIT).expect("observer released");
                    }
                    Ok(())
                },
                &runner_cancel,
            )
        });
        started.recv_timeout(WAIT).expect("tool publication");
        let began = Instant::now();
        while !lab.work().join("child-pid").exists() {
            assert!(began.elapsed() < WAIT);
            thread::sleep(Duration::from_millis(10));
        }
        cancel.cancel();
        let saved = native_checkpoint(&state);
        let history = std::path::PathBuf::from(saved["History"].as_str().expect("native path"));
        let began = Instant::now();
        loop {
            let journal = fs::read_to_string(&history).expect("mutation journal");
            if journal.contains("\"type\":\"mutation_finished\"") {
                assert!(journal.contains("\"confirmed\":true"));
                break;
            }
            assert!(
                began.elapsed() < Duration::from_secs(2),
                "native cleanup stalled in observer"
            );
            thread::sleep(Duration::from_millis(10));
        }
        assert!(!lab.work().join("late-effect").exists());
        release.send(()).expect("release callback");
        assert!(runner.join().expect("turn owner").result.is_err());
        peer.join().expect("fixture router completed");
        let pid = fs::read_to_string(lab.work().join("child-pid")).expect("scoped child identity");
        let until = Instant::now() + Duration::from_secs(2);
        loop {
            let status = Command::new("/bin/ps")
                .args(["-p", &pid, "-o", "stat="])
                .output()
                .expect("child status");
            let state = String::from_utf8_lossy(&status.stdout);
            if !status.status.success() || state.trim().is_empty() || state.trim().starts_with('Z')
            {
                break;
            }
            assert!(
                Instant::now() < until,
                "Bash descendant still active: {state}"
            );
            thread::sleep(Duration::from_millis(10));
        }
    });
    println!("Bash group ceased and mutation outcome was durable before the callback returned");
}

#[test]
fn failed_history_after_effect_leaves_shared_pending_run() {
    if !child("failed_history_after_effect_leaves_shared_pending_run") {
        return;
    }
    let lab = Lab::new();
    let session = lab.start(Access::Full);
    let dir = session.dir().to_owned();
    let id = session.id().to_owned();
    let report = thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, _) = request(&lab.router);
            start_stream(&mut wire);
            delta(
                &mut wire,
                json!({"tool_calls":[tool(0, "effect", "write", json!({
                    "path":"effect.txt", "content":"one durable effect"
                }))]}),
            );
            end(&mut wire, "tool_calls");
            drop(wire);

            let (mut after_effect, request) = request(&lab.router);
            let messages = request["messages"].as_array().expect("second request");
            assert_eq!(
                messages.last().expect("actual result")["tool_call_id"],
                "effect"
            );
            assert_eq!(
                fs::read_to_string(lab.work().join("effect.txt")).expect("effect"),
                "one durable effect"
            );
            let saved = native_checkpoint(&dir);
            let path = std::path::PathBuf::from(saved["History"].as_str().expect("history"));
            let journal = fs::read_to_string(&path).expect("journal before injection");
            assert!(journal.contains("\"type\":\"mutation_finished\""));
            assert!(journal.contains("\"role\":\"toolResult\""));
            fs::rename(&path, path.with_extension("removed")).expect("inject history failure");
            start_stream(&mut after_effect);
            delta(
                &mut after_effect,
                json!({"content":"reply cannot be committed"}),
            );
            end(&mut after_effect, "stop");
        });
        let report = session.run_turn("one effect", None, &mut |_| Ok(()), &CancelToken::new());
        peer.join().expect("effect router");
        report
    });
    assert!(matches!(
        report.result,
        Err(TurnError::DeliveryUncertain { .. })
    ));
    let pending = report.pending_run.expect("retained pending assignment");
    let session: Value =
        serde_json::from_slice(&fs::read(dir.join("session.json")).expect("session checkpoint"))
            .expect("session record");
    assert_eq!(session["PendingRun"], pending);
    assert_eq!(
        lab.store
            .resume(&id, &ResumeRequest::default())
            .expect_err("refuse replay")
            .kind,
        SessionErrorKind::Pending
    );
    assert_eq!(
        lab.store
            .fork(&id, &ResumeRequest::default())
            .expect_err("refuse fork")
            .kind,
        SessionErrorKind::Pending
    );
    let close = lab.store.close(&id, WAIT).expect("close uncertainty");
    assert!(close.release_unconfirmed);
    assert_eq!(
        lab.router
            .accept()
            .expect_err("zero follow-up requests")
            .kind(),
        io::ErrorKind::WouldBlock
    );
}

#[test]
fn truncated_stream_after_settled_effect_keeps_fresh_prefix_for_manual_resume() {
    if !child("truncated_stream_after_settled_effect_keeps_fresh_prefix_for_manual_resume") {
        return;
    }
    let truncate = |wire: &mut TcpStream| {
        start_stream(wire);
        delta(wire, json!({"content":"UNFINISHED"}));
    };
    let lab = Lab::new();

    // A rejected write has a durable receipt but never entered mutation.
    let bare = lab.start(Access::Full);
    let bare_id = bare.id().to_owned();
    let report = thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, _) = request(&lab.router);
            start_stream(&mut wire);
            delta(
                &mut wire,
                json!({"tool_calls":[tool(0, "rejected", "write", json!({
                    "path":".", "content":"not a file"
                }))]}),
            );
            end(&mut wire, "tool_calls");
            drop(wire);
            let (mut wire, body) = request(&lab.router);
            assert_eq!(
                body["messages"]
                    .as_array()
                    .expect("messages")
                    .last()
                    .expect("result")["tool_call_id"],
                "rejected"
            );
            truncate(&mut wire);
        });
        let report = bare.run_turn("no effect", None, &mut |_| Ok(()), &CancelToken::new());
        peer.join().expect("bare router");
        report
    });
    assert!(matches!(report.result, Err(TurnError::Failed(_))));
    assert!(!report.resumable && report.pending_run.is_none());
    assert_eq!(
        lab.store
            .resume(&bare_id, &ResumeRequest::default())
            .expect_err("no settled prefix")
            .kind,
        SessionErrorKind::Closed
    );

    let session = lab.start(Access::Full);
    let id = session.id().to_owned();
    let effects = lab.work().join("effects.txt");
    let report = thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, _) = request(&lab.router);
            start_stream(&mut wire);
            delta(
                &mut wire,
                json!({"tool_calls":[tool(0, "effect", "bash", json!({
                    "command":"printf 'effect\\n' >> effects.txt"
                }))]}),
            );
            end(&mut wire, "tool_calls");
            drop(wire);
            let (mut wire, body) = request(&lab.router);
            assert_eq!(
                body["messages"]
                    .as_array()
                    .expect("messages")
                    .last()
                    .expect("result")["tool_call_id"],
                "effect"
            );
            truncate(&mut wire);
        });
        let report = session.run_turn("one effect", None, &mut |_| Ok(()), &CancelToken::new());
        peer.join().expect("effect router");
        report
    });
    // The original failure is returned; nothing was retried.
    assert!(
        matches!(&report.result, Err(TurnError::Failed(reason)) if reason.contains("finish_reason")),
        "{:?}",
        report.result
    );
    assert!(report.resumable && report.pending_run.is_none());
    assert_eq!(fs::read_to_string(&effects).expect("effect"), "effect\n");
    assert_eq!(
        lab.router.accept().expect_err("no retry").kind(),
        io::ErrorKind::WouldBlock
    );

    let resumed = lab
        .store
        .resume(&id, &ResumeRequest::default())
        .expect("manual resume from the settled prefix")
        .with_deadline(Instant::now() + WAIT);
    let report = thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, body) = request(&lab.router);
            let messages = body["messages"].as_array().expect("messages");
            let calls: usize = messages
                .iter()
                .filter_map(|m| m["tool_calls"].as_array())
                .map(Vec::len)
                .sum();
            let results = messages.iter().filter(|m| m["role"] == "tool").count();
            assert_eq!((calls, results), (1, 1));
            assert_eq!(messages.last().expect("prompt")["role"], "user");
            assert!(!body.to_string().contains("UNFINISHED"));
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"settled"}));
            end(&mut wire, "stop");
        });
        let report = resumed.run_turn("continue", None, &mut |_| Ok(()), &CancelToken::new());
        peer.join().expect("resume router");
        report
    });
    assert_eq!(report.result.expect("resumed").output, r#""settled""#);
    assert!(report.resumable);
    assert_eq!(fs::read_to_string(&effects).expect("effect"), "effect\n");
    assert!(
        !lab.store
            .close(&id, WAIT)
            .expect("close")
            .release_unconfirmed
    );
}

#[test]
fn one_context_overflow_recovers_without_replaying_prompt_or_tools() {
    if !child("one_context_overflow_recovers_without_replaying_prompt_or_tools") {
        return;
    }
    let lab = Lab::new();
    let settings = lab.work().join(".pi");
    fs::create_dir(&settings).expect("settings directory");
    fs::write(
        settings.join("settings.json"),
        r#"{"compaction":{"enabled":true,"reserveTokens":100,"keepRecentTokens":1}}"#,
    )
    .expect("settings");
    let session = lab.start(Access::ReadOnly);
    let id = session.id().to_owned();
    let parent = session.dir().to_owned();
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut origin, _) = request(&lab.router);
            start_stream(&mut origin);
            delta(&mut origin, json!({"content":"earliest reply"}));
            end(&mut origin, "stop");
            drop(origin);

            let (mut overflow, full) = request(&lab.router);
            assert!(full["messages"].to_string().contains("EARLY_ONLY"));
            let error = r#"{"error":{"message":"This model's maximum context length is 8192 tokens. Please reduce the length of the messages.","code":"context_length_exceeded"}}"#;
            write!(overflow, "HTTP/1.1 400 Bad Request\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{error}", error.len()).expect("overflow response");
            drop(overflow);

            let (mut summary, body) = request(&lab.router);
            assert!(body.get("tools").is_none());
            let text = body["messages"].to_string();
            assert!(text.contains("<conversation>") && text.contains("EARLY_ONLY"));
            assert!(!text.contains("KEEP_THIS"));
            start_stream(&mut summary);
            delta(&mut summary, json!({"content":"EARLY_SUMMARY"}));
            end(&mut summary, "stop");
            drop(summary);

            let (mut retry, body) = request(&lab.router);
            let messages = body["messages"].to_string();
            assert!(!messages.contains("EARLY_ONLY"));
            assert_eq!(messages.matches("KEEP_THIS").count(), 1);
            assert!(messages.contains("EARLY_SUMMARY"));
            start_stream(&mut retry);
            delta(&mut retry, json!({"content":"recovered"}));
            end(&mut retry, "stop");
        });
        let report = session.run_turn("EARLY_ONLY", None, &mut |_| Ok(()), &CancelToken::new());
        assert_eq!(report.result.expect("origin").output, r#""earliest reply""#);
        let continuing = lab
            .store
            .resume(&id, &ResumeRequest::default())
            .expect("owned continuation")
            .with_deadline(Instant::now() + WAIT);
        let report = continuing.run_turn("KEEP_THIS", None, &mut |_| Ok(()), &CancelToken::new());
        assert_eq!(
            report.result.expect("one compact-and-retry").output,
            r#""recovered""#
        );
        assert!(report.pending_run.is_none());
        peer.join().expect("all four requests");
    });
    let saved = native_checkpoint(&parent);
    let history =
        fs::read_to_string(saved["History"].as_str().expect("native history")).expect("Go v3");
    assert_eq!(history.matches("\"type\":\"context_edit\"").count(), 1);
    assert_eq!(history.matches("\"type\":\"compaction\"").count(), 1);
    assert_eq!(history.matches("KEEP_THIS").count(), 1);
}

#[test]
fn settled_import_repairs_orphans_only_on_the_wire_and_forks_complete_prefix() {
    if !child("settled_import_repairs_orphans_only_on_the_wire_and_forks_complete_prefix") {
        return;
    }
    let lab = Lab::new();
    let origin = lab.start(Access::ReadOnly);
    let id = origin.id().to_owned();
    let parent = origin.dir().to_owned();
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, _) = request(&lab.router);
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"COMPLETE_PREFIX"}));
            end(&mut wire, "stop");
        });
        origin
            .run_turn("initial", None, &mut |_| Ok(()), &CancelToken::new())
            .result
            .expect("settled origin");
        peer.join().expect("origin router");
    });

    let record = native_checkpoint(&parent);
    let path = std::path::PathBuf::from(record["History"].as_str().expect("owned native path"));
    let old = fs::read_to_string(&path).expect("origin history");
    let leaf: Value = serde_json::from_str(old.lines().last().expect("last entry")).expect("entry");
    let timestamp = leaf["timestamp"].clone();
    let usage = leaf["message"]["usage"].clone();
    let mut history = fs::OpenOptions::new()
        .append(true)
        .open(&path)
        .expect("import fixture");
    writeln!(history, "{}", json!({
        "type":"message", "id":"f1000001", "parentId":leaf["id"], "timestamp":timestamp,
        "message":{"role":"assistant", "stopReason":"toolUse", "api":"openai-completions",
            "provider":"custom-router", "model":MODEL, "timestamp":0, "usage":usage, "content":[
                {"type":"toolCall", "id":"historic-done", "name":"write", "arguments":{"path":"never-replay"}},
                {"type":"toolCall", "id":"historic-orphan", "name":"write", "arguments":{"path":"never-replay", "content":"effect"}}
            ]}
    })).expect("historical batch");
    write!(
        history,
        "{}",
        json!({
            "type":"message", "id":"f1000002", "parentId":"f1000001", "timestamp":timestamp,
            "message":{"role":"toolResult", "toolCallId":"historic-done", "toolName":"write",
                "timestamp":0, "isError":false, "content":[{"type":"text","text":"STORED_RECEIPT"}]}
        })
    )
    .expect("single result without terminal newline");
    history.sync_all().expect("durable imported fixture");
    let imported = fs::read(&path).expect("original bytes");
    let fork = lab
        .store
        .fork(&id, &ResumeRequest::default())
        .expect("complete-prefix fork");
    let child_record = native_checkpoint(fork.dir());
    let forked = fs::read_to_string(child_record["History"].as_str().expect("child history"))
        .expect("physical fork history");
    assert_ne!(record["NativeID"], child_record["NativeID"]);
    assert!(forked.contains("COMPLETE_PREFIX"));
    assert!(!forked.contains("historic-"));
    assert_eq!(fs::read(&path).expect("parent was left intact"), imported);
    drop(fork);

    let resumed = lab
        .store
        .resume(&id, &ResumeRequest::default())
        .expect("settled incomplete history")
        .with_deadline(Instant::now() + WAIT);
    thread::scope(|scope| {
        let peer =
            scope.spawn(|| {
                let (mut wire, body) = request(&lab.router);
                let messages = body["messages"].as_array().expect("retained messages");
                assert!(
                    messages.iter().any(|m| m["tool_call_id"] == "historic-done"
                        && m["content"] == "STORED_RECEIPT")
                );
                assert!(
                    messages
                        .iter()
                        .any(|m| m["tool_call_id"] == "historic-orphan"
                            && m["content"] == "No result provided")
                );
                start_stream(&mut wire);
                delta(&mut wire, json!({"content":"restored"}));
                end(&mut wire, "stop");
            });
        let report = resumed.run_turn("continue", None, &mut |_| Ok(()), &CancelToken::new());
        assert_eq!(
            report.result.expect("settled continuation").output,
            r#""restored""#
        );
        peer.join().expect("one continuation request");
    });
    let continued = fs::read(&path).expect("retained history");
    assert!(continued.starts_with(&imported));
    assert_eq!(continued[imported.len()], b'\n');
    assert!(!String::from_utf8_lossy(&continued).contains("No result provided"));
    assert!(!lab.work().join("never-replay").exists());
}

#[test]
fn imported_state_validation_precedes_any_router_work() {
    if !child("imported_state_validation_precedes_any_router_work") {
        return;
    }
    let lab = Lab::new();
    let origin = lab.start(Access::ReadOnly);
    let id = origin.id().to_owned();
    let dir = origin.dir().to_owned();
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, _) = request(&lab.router);
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"settled"}));
            end(&mut wire, "stop");
        });
        origin
            .run_turn("origin", None, &mut |_| Ok(()), &CancelToken::new())
            .result
            .expect("settled origin");
        peer.join().expect("origin router");
    });
    assert_eq!(
        lab.store
            .resume(
                &id,
                &ResumeRequest {
                    model: Some("wrong-model".into()),
                    ..ResumeRequest::default()
                }
            )
            .expect_err("explicit conflict")
            .kind,
        SessionErrorKind::Conflict
    );
    let mut record = native_checkpoint(&dir);
    let path = std::path::PathBuf::from(record["History"].as_str().expect("owned history"));
    let valid = fs::read(&path).expect("history");
    let mut bad = valid.clone();
    bad.extend_from_slice(b"{\"type\":\"message\"");
    fs::write(&path, &bad).expect("torn tail");
    assert_eq!(
        lab.store
            .resume(&id, &ResumeRequest::default())
            .expect_err("torn entry")
            .kind,
        SessionErrorKind::Invalid
    );
    assert_eq!(fs::read(&path).expect("no repair on open"), bad);
    fs::remove_file(&path).expect("remove history");
    assert_eq!(
        lab.store
            .resume(&id, &ResumeRequest::default())
            .expect_err("missing history")
            .kind,
        SessionErrorKind::Invalid
    );
    let outside = lab.work().join("sibling-history.jsonl");
    fs::write(&outside, &valid).expect("external file");
    std::os::unix::fs::symlink(&outside, &path).expect("malicious link");
    record["RetainHistory"] = json!(false);
    fs::write(
        dir.join("native.json"),
        serde_json::to_vec(&record).expect("checkpoint"),
    )
    .expect("non-retaining root");
    assert_eq!(
        lab.store
            .close(&id, WAIT)
            .expect_err("refuse owned file symlink")
            .kind,
        SessionErrorKind::Conflict
    );
    assert_eq!(fs::read(&outside).expect("external file survived"), valid);
    fs::remove_file(&path).expect("unlink fixture");
    fs::write(&path, b"{\"format\":\"agent-harness/pi-rust-fresh/v1\"}\n")
        .expect("retired preview");
    assert_eq!(
        lab.store
            .resume(&id, &ResumeRequest::default())
            .expect_err("retired reader")
            .kind,
        SessionErrorKind::Unsupported
    );
    assert!(
        !lab.store
            .close(&id, WAIT)
            .expect("explicit close still works")
            .release_unconfirmed
    );
    assert_eq!(
        lab.router
            .accept()
            .expect_err("zero invalid-state router calls")
            .kind(),
        io::ErrorKind::WouldBlock
    );
}

#[test]
fn a_post_turn_context_limit_does_not_make_completed_delivery_uncertain() {
    if !child("a_post_turn_context_limit_does_not_make_completed_delivery_uncertain") {
        return;
    }
    const CONTEXT_BUDGET: usize = 4 * 1024 * 1024;
    let lab = Lab::new();
    let origin = lab.start(Access::ReadOnly);
    let id = origin.id().to_owned();
    let dir = origin.dir().to_owned();
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, _) = request(&lab.router);
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"seed"}));
            end(&mut wire, "stop");
        });
        origin
            .run_turn("origin", None, &mut |_| Ok(()), &CancelToken::new())
            .result
            .expect("settled origin");
        peer.join().expect("origin router");
    });
    let saved = native_checkpoint(&dir);
    let path = saved["History"].as_str().expect("native history");
    let raw = fs::read_to_string(path).expect("initial history");
    let leaf: Value = serde_json::from_str(raw.lines().last().expect("last row")).expect("entry");
    let mut parent = leaf["id"].clone();
    let stamp = &leaf["timestamp"];
    let mut history = fs::OpenOptions::new()
        .append(true)
        .open(path)
        .expect("fixture history");
    let padding = "x".repeat((CONTEXT_BUDGET - raw.len() - 2048) / 3);
    for index in 0..3 {
        let entry = format!("load-user-{index}");
        let edit = format!("load-edit-{index}");
        writeln!(
            history,
            "{}",
            json!({"type":"message","id":entry,"parentId":parent,"timestamp":stamp,
            "message":{"role":"user","timestamp":0,"content":padding}})
        )
        .expect("extra retained data");
        writeln!(
            history,
            "{}",
            json!({"type":"context_edit","id":edit,"parentId":entry,
            "timestamp":stamp,"targetId":entry,"replacement":null})
        )
        .expect("omit from wire");
        parent = json!(edit);
    }
    history.sync_all().expect("durable setup");
    let reply = "settled response ".repeat(400);
    let resumed = lab
        .store
        .resume(&id, &ResumeRequest::default())
        .expect("below context limit")
        .with_deadline(Instant::now() + WAIT);
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, body) = request(&lab.router);
            assert!(!body["messages"].to_string().contains("xxxxxxxx"));
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":reply}));
            end(&mut wire, "stop");
        });
        let report = resumed.run_turn("settle", None, &mut |_| Ok(()), &CancelToken::new());
        assert_eq!(
            report.result.expect("known delivery").output,
            json!(reply.trim()).to_string()
        );
        assert!(report.pending_run.is_none());
        assert!(!report.resumable);
        peer.join().expect("one resumed request");
    });
    assert_eq!(
        lab.store
            .resume(&id, &ResumeRequest::default())
            .expect_err("context limit on next open")
            .kind,
        SessionErrorKind::Invalid
    );
    assert!(
        !lab.store
            .close(&id, WAIT)
            .expect("close despite projection limit")
            .release_unconfirmed
    );
}

// Run alone under the macOS allocator checker. Each cycle uses a fresh
// store and loopback peer but shares the same process and allocator.
#[cfg(target_os = "macos")]
#[test]
#[ignore = "release qualification on the trusted Mac"]
fn retained_pi_resources() {
    fn ps(args: &[&str]) -> String {
        let output = Command::new("/bin/ps").args(args).output().expect("ps");
        assert!(output.status.success());
        String::from_utf8(output.stdout).expect("ps output")
    }

    let pid = std::process::id().to_string();
    let mut windows = Vec::new();
    let mut baseline = None;
    for _ in 0..4 {
        let mut rss = Vec::new();
        for _ in 0..3 {
            plan_resume_close();
            let fds = fs::read_dir("/dev/fd").expect("open descriptors").count();
            let threads = ps(&["-M", "-p", &pid]).lines().skip(1).count();
            let counts = (fds, threads);
            assert_eq!(
                *baseline.get_or_insert(counts),
                counts,
                "resources after close"
            );
            rss.push(
                ps(&["-p", &pid, "-o", "rss="])
                    .trim()
                    .parse::<u64>()
                    .expect("RSS in KiB"),
            );
        }
        rss.sort_unstable();
        windows.push(rss[1]);
    }
    println!("Pi post-close RSS medians (KiB): {windows:?}, descriptors and threads: {baseline:?}");
    // Ignore warmup and small fluctuations from the allocator and test framework.
    assert!(
        !windows[1..].windows(2).all(|pair| pair[1] > pair[0] + 1024),
        "retained RSS grew by over 1 MiB in successive three-cycle windows"
    );
}

#[test]
fn read_only_git_tools_and_profile_filters_refresh_and_survive_resume() {
    if !child("read_only_git_tools_and_profile_filters_refresh_and_survive_resume") {
        return;
    }
    let lab = Lab::new();
    let repo = lab.work();
    let git = |args: &[&str]| {
        let status = Command::new("/usr/bin/git")
            .current_dir(&repo)
            .args(args)
            .status()
            .expect("run git");
        assert!(status.success(), "git {args:?}");
    };
    git(&["init", "-q", "-b", "main"]);
    git(&["config", "user.email", "pi@example.invalid"]);
    git(&["config", "user.name", "Pi"]);
    fs::write(repo.join("note.txt"), "base\n").expect("seed");
    git(&["add", "note.txt"]);
    git(&["commit", "-q", "-m", "seed PI-REV-101"]);
    fs::write(repo.join("note.txt"), "base\nPI_DIFF_V1\n").expect("diff v1");
    fs::write(repo.join("new_v1.txt"), "v1\n").expect("untracked v1");

    // 1. Unfiltered read-only Pi exposes git_status, git_diff, git_log and refreshes on resume.
    let session = lab.start(Access::ReadOnly);
    let id = session.id().to_owned();
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, body) = request(&lab.router);
            let offered: Vec<_> = body["tools"]
                .as_array()
                .expect("tools")
                .iter()
                .map(|t| t["function"]["name"].as_str().expect("name"))
                .collect();
            assert_eq!(
                offered,
                [
                    "read",
                    "grep",
                    "find",
                    "ls",
                    "git_status",
                    "git_diff",
                    "git_log"
                ]
            );
            start_stream(&mut wire);
            delta(
                &mut wire,
                json!({"tool_calls":[
                    tool(0, "gs", "git_status", json!({})),
                    tool(1, "gd", "git_diff", json!({})),
                    tool(2, "gl", "git_log", json!({"count":5})),
                    tool(3, "wr", "write", json!({"path":"note.txt","content":"BAD"}))
                ]}),
            );
            end(&mut wire, "tool_calls");
            drop(wire);

            let (mut wire, body) = request(&lab.router);
            let msgs = body["messages"].as_array().expect("messages");
            let by_id = |cid: &str| {
                msgs.iter()
                    .find(|m| m["role"] == "tool" && m["tool_call_id"] == cid)
                    .expect(cid)["content"]
                    .as_str()
                    .expect("content")
                    .to_owned()
            };
            assert!(by_id("gs").contains("new_v1.txt"));
            assert!(by_id("gd").contains("PI_DIFF_V1"));
            assert!(by_id("gl").contains("seed PI-REV-101"));
            assert_eq!(by_id("wr"), "Tool write not found");
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"reviewed v1"}));
            end(&mut wire, "stop");
        });
        let r = session.run_turn("review v1", None, &mut |_| Ok(()), &CancelToken::new());
        assert_eq!(r.result.expect("v1").output, r#""reviewed v1""#);
        peer.join().expect("v1 router");
    });
    assert_eq!(
        fs::read_to_string(repo.join("note.txt")).expect("intact"),
        "base\nPI_DIFF_V1\n"
    );

    // Mutate checkout between turns and verify fresh facts on resume.
    fs::write(repo.join("note.txt"), "base\nPI_DIFF_V2\n").expect("diff v2");
    fs::write(repo.join("new_v2.txt"), "v2\n").expect("untracked v2");
    let resumed = lab
        .store
        .resume(&id, &ResumeRequest::default())
        .expect("resume")
        .with_deadline(Instant::now() + WAIT);
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, _) = request(&lab.router);
            start_stream(&mut wire);
            delta(
                &mut wire,
                json!({"tool_calls":[
                    tool(0, "gs2", "git_status", json!({})),
                    tool(1, "gd2", "git_diff", json!({}))
                ]}),
            );
            end(&mut wire, "tool_calls");
            drop(wire);

            let (mut wire, body) = request(&lab.router);
            let msgs = body["messages"].as_array().expect("messages");
            let gs2 = msgs
                .iter()
                .find(|m| m["role"] == "tool" && m["tool_call_id"] == "gs2")
                .expect("gs2")["content"]
                .as_str()
                .expect("str");
            let gd2 = msgs
                .iter()
                .find(|m| m["role"] == "tool" && m["tool_call_id"] == "gd2")
                .expect("gd2")["content"]
                .as_str()
                .expect("str");
            assert!(gs2.contains("new_v2.txt"), "{gs2}");
            assert!(gd2.contains("PI_DIFF_V2"), "{gd2}");
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"reviewed v2"}));
            end(&mut wire, "stop");
        });
        let r = resumed.run_turn("review v2", None, &mut |_| Ok(()), &CancelToken::new());
        assert_eq!(r.result.expect("v2").output, r#""reviewed v2""#);
        peer.join().expect("v2 router");
    });
    lab.store.close(&id, WAIT).expect("close review");

    // 2. Role with explicit allowlist, empty allowlist, and changed role on resume.
    let agent_dir = lab.temp.path().join(".agent");
    fs::create_dir_all(&agent_dir).expect("config dir");
    let cfg_path = agent_dir.join("config.json");
    let addr = lab.router.local_addr().expect("addr");
    fs::write(
        &cfg_path,
        json!({
            "roles": {
                "narrow": { "access": "read-only", "tools": { "allow": ["read", "git_status", "unknown_tool"] } },
                "none": { "access": "full", "tools": { "allow": [] } },
                "nobash": { "access": "full", "tools": { "deny": ["bash", "missing_tool"] } }
            }
        })
        .to_string(),
    )
    .expect("write config");

    let select_role = |role: &str| {
        agent_harness::fresh_selection(
            lab.temp.path(),
            &Request {
                role: role.into(),
                router: format!("http://{addr}/v1"),
                api_key_env: KEY_ENV.into(),
                model: MODEL.into(),
                workdir: Some(lab.work()),
                ..Default::default()
            },
            "shell",
        )
        .expect("select role")
    };

    // narrow: allow ["read", "git_status", "unknown_tool"] -> ["read", "git_status"]
    let narrow_sel = select_role("narrow");
    assert_eq!(
        narrow_sel.effective_tools.as_deref(),
        Some(&["read".to_owned(), "git_status".to_owned()][..])
    );
    let narrow_session = lab
        .store
        .start(&narrow_sel, &lab.work())
        .expect("start narrow")
        .with_deadline(Instant::now() + WAIT);
    let narrow_id = narrow_session.id().to_owned();
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, body) = request(&lab.router);
            let offered: Vec<_> = body["tools"]
                .as_array()
                .expect("tools")
                .iter()
                .map(|t| t["function"]["name"].as_str().expect("name"))
                .collect();
            assert_eq!(offered, ["read", "git_status"]);
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"narrow 1"}));
            end(&mut wire, "stop");
        });
        assert!(
            narrow_session
                .run_turn("t1", None, &mut |_| Ok(()), &CancelToken::new())
                .result
                .is_ok()
        );
        peer.join().expect("narrow t1");
    });

    // Edit the role in config.json; resuming must keep the original retained filter!
    fs::write(
        &cfg_path,
        json!({
            "roles": {
                "narrow": { "access": "full", "tools": { "allow": ["bash", "write"] } }
            }
        })
        .to_string(),
    )
    .expect("edit config");
    let narrow_resumed = lab
        .store
        .resume(&narrow_id, &ResumeRequest::default())
        .expect("resume narrow")
        .with_deadline(Instant::now() + WAIT);
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, body) = request(&lab.router);
            let offered: Vec<_> = body["tools"]
                .as_array()
                .expect("tools")
                .iter()
                .map(|t| t["function"]["name"].as_str().expect("name"))
                .collect();
            assert_eq!(offered, ["read", "git_status"]);
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"narrow 2"}));
            end(&mut wire, "stop");
        });
        assert!(
            narrow_resumed
                .run_turn("t2", None, &mut |_| Ok(()), &CancelToken::new())
                .result
                .is_ok()
        );
        peer.join().expect("narrow t2");
    });
    lab.store.close(&narrow_id, WAIT).expect("close narrow");

    // Rewrite original roles to test empty allow (`none`) and deny (`nobash`)
    fs::write(
        &cfg_path,
        json!({
            "roles": {
                "none": { "access": "full", "tools": { "allow": [] } },
                "nobash": { "access": "full", "tools": { "deny": ["bash", "missing_tool"] } }
            }
        })
        .to_string(),
    )
    .expect("restore config");

    let none_sel = select_role("none");
    assert_eq!(none_sel.effective_tools.as_deref(), Some(&[][..]));
    let none_session = lab
        .store
        .start(&none_sel, &lab.work())
        .expect("start none")
        .with_deadline(Instant::now() + WAIT);
    let none_id = none_session.id().to_owned();
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, body) = request(&lab.router);
            assert!(
                body.get("tools").is_none() || body["tools"].as_array().is_some_and(Vec::is_empty),
                "empty allowlist offers zero tools: {body}"
            );
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"no tools"}));
            end(&mut wire, "stop");
        });
        assert!(
            none_session
                .run_turn("plain", None, &mut |_| Ok(()), &CancelToken::new())
                .result
                .is_ok()
        );
        peer.join().expect("none router");
    });
    lab.store.close(&none_id, WAIT).expect("close none");

    let nobash_sel = select_role("nobash");
    assert_eq!(
        nobash_sel.effective_tools.as_deref(),
        Some(&["read".to_owned(), "edit".to_owned(), "write".to_owned()][..])
    );
    let nobash_session = lab
        .store
        .start(&nobash_sel, &lab.work())
        .expect("start nobash")
        .with_deadline(Instant::now() + WAIT);
    let nobash_id = nobash_session.id().to_owned();
    thread::scope(|scope| {
        let peer = scope.spawn(|| {
            let (mut wire, body) = request(&lab.router);
            let offered: Vec<_> = body["tools"]
                .as_array()
                .expect("tools")
                .iter()
                .map(|t| t["function"]["name"].as_str().expect("name"))
                .collect();
            assert_eq!(offered, ["read", "edit", "write"]);
            start_stream(&mut wire);
            delta(&mut wire, json!({"content":"no bash"}));
            end(&mut wire, "stop");
        });
        assert!(
            nobash_session
                .run_turn("summarize", None, &mut |_| Ok(()), &CancelToken::new())
                .result
                .is_ok()
        );
        peer.join().expect("nobash router");
    });
    lab.store.close(&nobash_id, WAIT).expect("close nobash");
}
