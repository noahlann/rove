use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use thiserror::Error;

pub const PROTOCOL_MAJOR: u32 = 1;
pub const MAX_OUTPUT_CHUNK: usize = 8 * 1024;
pub const OUTPUT_WINDOW_BYTES: usize = 64 * 1024;
pub const MAX_ANSWER_BYTES: usize = 8 * 1024;

pub mod workbench;
pub mod client;

pub mod sequence {
    use serde::{Deserialize, Deserializer, Serializer, de::Error};

    pub fn serialize<S: Serializer>(value: &u64, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&value.to_string())
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<u64, D::Error> {
        let value = String::deserialize(deserializer)?;
        value.parse().map_err(D::Error::custom)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Starting,
    Running,
    WaitingApproval,
    WaitingInput,
    Idle,
    Failed,
    Stopped,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Capabilities {
    pub prompt: bool,
    pub steer: bool,
    pub approve: bool,
    pub answer: bool,
    pub interrupt: bool,
    pub terminal: bool,
    pub attach: bool,
    pub resume: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum RequestKind {
    Approval { command: String },
    Input { choices: Vec<String> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Delivery {
    Open,
    Queued,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingRequest {
    pub id: String,
    pub revision: u64,
    pub prompt: String,
    pub expires_at_ms: i64,
    pub kind: RequestKind,
    pub delivery: Delivery,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Decision {
    Approve,
    Reject,
    Answer { text: String },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DecisionCommand {
    pub command_id: String,
    pub runtime_epoch: String,
    pub request_id: String,
    pub revision: u64,
    pub decision: Decision,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TurnOutcome {
    Completed,
    Failed,
    Interrupted,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum EventPayload {
    OutputDelta {
        text: String,
    },
    PhaseChanged {
        phase: Phase,
    },
    RequestOpened {
        request: PendingRequest,
    },
    DecisionQueued {
        request_id: String,
        decision: Decision,
    },
    RequestResolved {
        request_id: String,
    },
    TurnFinished {
        outcome: TurnOutcome,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionEvent {
    #[serde(with = "sequence")]
    pub sequence: u64,
    pub session_id: String,
    pub runtime_epoch: String,
    pub recorded_at_ms: i64,
    pub payload: EventPayload,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "OutputWindowData")]
pub struct OutputWindow {
    chunks: VecDeque<String>,
    bytes: usize,
}

#[derive(Deserialize)]
struct OutputWindowData {
    chunks: VecDeque<String>,
    bytes: usize,
}

impl TryFrom<OutputWindowData> for OutputWindow {
    type Error = &'static str;

    fn try_from(data: OutputWindowData) -> Result<Self, Self::Error> {
        if data.chunks.len() > 128 || data.bytes > OUTPUT_WINDOW_BYTES {
            return Err("output window exceeds retention bounds");
        }
        let mut actual = 0usize;
        for chunk in &data.chunks {
            if chunk.is_empty() || chunk.len() > MAX_OUTPUT_CHUNK {
                return Err("invalid output chunk");
            }
            actual += chunk.len();
        }
        if actual != data.bytes {
            return Err("output byte counter does not match content");
        }
        let mut window = Self::default();
        for chunk in data.chunks {
            window.append(&chunk);
        }
        Ok(window)
    }
}

impl Default for OutputWindow {
    fn default() -> Self {
        Self {
            chunks: VecDeque::new(),
            bytes: 0,
        }
    }
}

impl OutputWindow {
    pub fn bytes(&self) -> usize {
        self.bytes
    }
    pub fn chunks(&self) -> impl Iterator<Item = &str> {
        self.chunks.iter().map(String::as_str)
    }
    pub fn text(&self) -> String {
        self.chunks().collect()
    }

    fn append(&mut self, text: &str) {
        if text.is_empty() {
            return;
        }
        self.bytes += text.len();
        match self.chunks.back_mut() {
            Some(tail) if tail.len() + text.len() <= MAX_OUTPUT_CHUNK => tail.push_str(text),
            _ => self.chunks.push_back(text.to_owned()),
        }
        while self.bytes > OUTPUT_WINDOW_BYTES {
            let overflow = self.bytes - OUTPUT_WINDOW_BYTES;
            let Some(front) = self.chunks.front_mut() else {
                break;
            };
            if front.len() <= overflow {
                self.bytes -= front.len();
                self.chunks.pop_front();
            } else {
                let mut boundary = overflow;
                while !front.is_char_boundary(boundary) {
                    boundary += 1;
                }
                front.drain(..boundary);
                self.bytes -= boundary;
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Session {
    pub id: String,
    pub machine_id: String,
    pub project: String,
    pub agent: String,
    pub runtime_epoch: String,
    #[serde(with = "sequence")]
    pub last_seq: u64,
    pub phase: Phase,
    pub capabilities: Capabilities,
    pub pending: Option<PendingRequest>,
    pub output: OutputWindow,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionSummary {
    pub id: String,
    pub machine_id: String,
    pub project: String,
    pub agent: String,
    pub runtime_epoch: String,
    #[serde(with = "sequence")]
    pub last_seq: u64,
    pub phase: Phase,
    pub has_pending: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ApplyResult {
    Applied,
    Duplicate,
}

#[derive(Debug, Error, PartialEq, Eq)]
pub enum DomainError {
    #[error("event belongs to another session")]
    WrongSession,
    #[error("execution changed; refresh before acting")]
    StaleRuntime,
    #[error("event gap: expected {expected}, got {actual}")]
    Gap { expected: u64, actual: u64 },
    #[error("pending request changed; refresh before acting")]
    StaleRevision,
    #[error("request is no longer pending")]
    RequestNotPending,
    #[error("request already has a queued decision")]
    AlreadyDecided,
    #[error("request expired")]
    RequestExpired,
    #[error("decision is not valid for this request")]
    InvalidDecision,
    #[error("operation is unavailable in this execution")]
    Unsupported,
    #[error("payload exceeds the configured limit")]
    PayloadTooLarge,
    #[error("command ID is empty or too long")]
    InvalidCommandId,
    #[error("request state conflicts with the execution state")]
    InvalidTransition,
}

impl Session {
    pub fn new(id: &str, machine_id: &str, project: &str, agent: &str, epoch: &str) -> Self {
        Self {
            id: id.to_owned(),
            machine_id: machine_id.to_owned(),
            project: project.to_owned(),
            agent: agent.to_owned(),
            runtime_epoch: epoch.to_owned(),
            last_seq: 0,
            phase: Phase::Starting,
            capabilities: Capabilities::default(),
            pending: None,
            output: OutputWindow::default(),
        }
    }

    pub fn validate_decision(
        &self,
        command: &DecisionCommand,
        now_ms: i64,
    ) -> Result<(), DomainError> {
        if command.command_id.is_empty() || command.command_id.len() > 128 {
            return Err(DomainError::InvalidCommandId);
        }
        if command.runtime_epoch != self.runtime_epoch {
            return Err(DomainError::StaleRuntime);
        }
        let request = self
            .pending
            .as_ref()
            .ok_or(DomainError::RequestNotPending)?;
        if request.id != command.request_id {
            return Err(DomainError::RequestNotPending);
        }
        if request.revision != command.revision {
            return Err(DomainError::StaleRevision);
        }
        if now_ms >= request.expires_at_ms {
            return Err(DomainError::RequestExpired);
        }
        if request.delivery != Delivery::Open {
            return Err(DomainError::AlreadyDecided);
        }
        match (&request.kind, &command.decision) {
            (RequestKind::Approval { .. }, Decision::Approve | Decision::Reject) => {
                if !self.capabilities.approve {
                    return Err(DomainError::Unsupported);
                }
            }
            (RequestKind::Input { choices }, Decision::Answer { text }) => {
                if !self.capabilities.answer {
                    return Err(DomainError::Unsupported);
                }
                if text.len() > MAX_ANSWER_BYTES {
                    return Err(DomainError::PayloadTooLarge);
                }
                if text.trim().is_empty() || (!choices.is_empty() && !choices.contains(text)) {
                    return Err(DomainError::InvalidDecision);
                }
            }
            _ => return Err(DomainError::InvalidDecision),
        }
        Ok(())
    }

    pub fn apply(&mut self, event: &SessionEvent) -> Result<ApplyResult, DomainError> {
        if event.session_id != self.id {
            return Err(DomainError::WrongSession);
        }
        if event.runtime_epoch != self.runtime_epoch {
            return Err(DomainError::StaleRuntime);
        }
        if event.sequence <= self.last_seq {
            return Ok(ApplyResult::Duplicate);
        }
        if event.sequence != self.last_seq + 1 {
            return Err(DomainError::Gap {
                expected: self.last_seq + 1,
                actual: event.sequence,
            });
        }
        match &event.payload {
            EventPayload::OutputDelta { text } => {
                if text.len() > MAX_OUTPUT_CHUNK {
                    return Err(DomainError::PayloadTooLarge);
                }
                self.output.append(text);
            }
            EventPayload::PhaseChanged { phase } => {
                if self.pending.is_some() {
                    return Err(DomainError::InvalidTransition);
                }
                if matches!(phase, Phase::WaitingApproval | Phase::WaitingInput) {
                    return Err(DomainError::InvalidTransition);
                }
                self.phase = *phase;
            }
            EventPayload::RequestOpened { request } => {
                if self.pending.is_some() || request.delivery != Delivery::Open {
                    return Err(DomainError::InvalidTransition);
                }
                self.phase = match request.kind {
                    RequestKind::Approval { .. } => Phase::WaitingApproval,
                    RequestKind::Input { .. } => Phase::WaitingInput,
                };
                self.pending = Some(request.clone());
            }
            EventPayload::DecisionQueued {
                request_id,
                decision,
            } => {
                let command = DecisionCommand {
                    command_id: "event-projection".to_owned(),
                    runtime_epoch: self.runtime_epoch.clone(),
                    request_id: request_id.clone(),
                    revision: self.pending.as_ref().map_or(0, |r| r.revision),
                    decision: decision.clone(),
                };
                self.validate_decision(&command, event.recorded_at_ms)?;
                if let Some(request) = self.pending.as_mut() {
                    request.delivery = Delivery::Queued;
                }
            }
            EventPayload::RequestResolved { request_id } => {
                if self.pending.as_ref().map(|r| &r.id) != Some(request_id) {
                    return Err(DomainError::RequestNotPending);
                }
                self.pending = None;
                self.phase = Phase::Running;
            }
            EventPayload::TurnFinished { outcome } => {
                self.pending = None;
                self.phase = match outcome {
                    TurnOutcome::Completed => Phase::Idle,
                    TurnOutcome::Failed => Phase::Failed,
                    TurnOutcome::Interrupted => Phase::Stopped,
                };
            }
        }
        self.last_seq = event.sequence;
        Ok(ApplyResult::Applied)
    }
}

pub fn demo_session() -> Session {
    let mut session = Session::new(
        "session-demo",
        "machine-local",
        "rove",
        "demo",
        "runtime-demo-1",
    );
    session.capabilities.approve = true;
    session
}

pub fn demo_request(now_ms: i64) -> PendingRequest {
    PendingRequest {
        id: "approval-demo-1".to_owned(),
        revision: 1,
        prompt: "Demo only: inspect a queued approval without launching an agent".to_owned(),
        expires_at_ms: now_ms + 3_600_000,
        kind: RequestKind::Approval {
            command: "cargo test -p rove-core".to_owned(),
        },
        delivery: Delivery::Open,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn event(session: &Session, sequence: u64, payload: EventPayload) -> SessionEvent {
        SessionEvent {
            sequence,
            session_id: session.id.clone(),
            runtime_epoch: session.runtime_epoch.clone(),
            recorded_at_ms: 10,
            payload,
        }
    }

    #[test]
    fn duplicate_is_ignored_and_gap_does_not_mutate_projection() {
        let mut session = demo_session();
        let first = event(
            &session,
            1,
            EventPayload::OutputDelta {
                text: "hello".into(),
            },
        );
        assert_eq!(session.apply(&first), Ok(ApplyResult::Applied));
        assert_eq!(session.apply(&first), Ok(ApplyResult::Duplicate));
        let before = session.clone();
        let gap = event(
            &session,
            3,
            EventPayload::OutputDelta {
                text: "lost".into(),
            },
        );
        assert!(matches!(session.apply(&gap), Err(DomainError::Gap { .. })));
        assert_eq!(session, before);
    }

    #[test]
    fn queueing_a_decision_does_not_claim_native_execution_resumed() {
        let mut session = demo_session();
        session
            .apply(&event(
                &session,
                1,
                EventPayload::RequestOpened {
                    request: demo_request(0),
                },
            ))
            .unwrap();
        session
            .apply(&event(
                &session,
                2,
                EventPayload::DecisionQueued {
                    request_id: "approval-demo-1".into(),
                    decision: Decision::Approve,
                },
            ))
            .unwrap();
        assert_eq!(session.phase, Phase::WaitingApproval);
        assert_eq!(session.pending.as_ref().unwrap().delivery, Delivery::Queued);
        session
            .apply(&event(
                &session,
                3,
                EventPayload::RequestResolved {
                    request_id: "approval-demo-1".into(),
                },
            ))
            .unwrap();
        assert_eq!(session.phase, Phase::Running);
    }

    #[test]
    fn request_fences_epoch_revision_expiry_and_decision_kind() {
        let mut session = demo_session();
        session
            .apply(&event(
                &session,
                1,
                EventPayload::RequestOpened {
                    request: demo_request(0),
                },
            ))
            .unwrap();
        let mut command = DecisionCommand {
            command_id: "c1".into(),
            runtime_epoch: session.runtime_epoch.clone(),
            request_id: "approval-demo-1".into(),
            revision: 1,
            decision: Decision::Approve,
        };
        assert_eq!(session.validate_decision(&command, 10), Ok(()));
        command.runtime_epoch = "another".into();
        assert_eq!(
            session.validate_decision(&command, 10),
            Err(DomainError::StaleRuntime)
        );
        command.runtime_epoch = session.runtime_epoch.clone();
        command.revision = 2;
        assert_eq!(
            session.validate_decision(&command, 10),
            Err(DomainError::StaleRevision)
        );
        command.revision = 1;
        assert_eq!(
            session.validate_decision(&command, 3_600_000),
            Err(DomainError::RequestExpired)
        );
        command.decision = Decision::Answer {
            text: "wrong surface".into(),
        };
        assert_eq!(
            session.validate_decision(&command, 10),
            Err(DomainError::InvalidDecision)
        );
    }

    #[test]
    fn retained_output_is_bounded_and_utf8_remains_valid() {
        let mut session = demo_session();
        let text = "状态输出".repeat(500);
        for seq in 1..=200 {
            session
                .apply(&event(
                    &session,
                    seq,
                    EventPayload::OutputDelta { text: text.clone() },
                ))
                .unwrap();
        }
        assert!(session.output.bytes() <= OUTPUT_WINDOW_BYTES);
        assert!(!session.output.text().is_empty());
        assert_eq!(session.output.text().len(), session.output.bytes());
        assert_eq!(session.last_seq, 200);
    }

    #[test]
    fn rejected_payload_is_atomic_and_cursor_serialization_preserves_u64() {
        let mut session = demo_session();
        let oversized = event(
            &session,
            1,
            EventPayload::OutputDelta {
                text: "x".repeat(MAX_OUTPUT_CHUNK + 1),
            },
        );
        assert_eq!(session.apply(&oversized), Err(DomainError::PayloadTooLarge));
        assert_eq!(session.last_seq, 0);
        let large = event(
            &session,
            9_007_199_254_740_993,
            EventPayload::TurnFinished {
                outcome: TurnOutcome::Completed,
            },
        );
        let json = serde_json::to_string(&large).unwrap();
        assert!(json.contains("\"sequence\":\"9007199254740993\""));
        assert_eq!(serde_json::from_str::<SessionEvent>(&json).unwrap(), large);
    }

    #[test]
    fn foreign_snapshot_cannot_forge_output_accounting() {
        let malformed = r#"{"chunks":["payload"],"bytes":0}"#;
        assert!(serde_json::from_str::<OutputWindow>(malformed).is_err());
        let empty = r#"{"chunks":[""],"bytes":0}"#;
        assert!(serde_json::from_str::<OutputWindow>(empty).is_err());
        let mut window = OutputWindow::default();
        for _ in 0..10_000 {
            window.append("x");
        }
        assert!(window.chunks().count() < 4);
        let json = serde_json::to_string(&window).unwrap();
        assert_eq!(serde_json::from_str::<OutputWindow>(&json).unwrap(), window);
    }
}
