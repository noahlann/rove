use rove_core::{EventPayload, MAX_OUTPUT_CHUNK, OUTPUT_WINDOW_BYTES, Session, SessionEvent};
use std::{hint::black_box, time::Instant};

fn main() {
    let count = 200_000u64;
    for bytes in [256, 4096, MAX_OUTPUT_CHUNK] {
        let mut session = Session::new("bench", "local", "rove", "fixture", "epoch");
        let mut event = SessionEvent {
            sequence: 0,
            session_id: session.id.clone(),
            runtime_epoch: session.runtime_epoch.clone(),
            recorded_at_ms: 0,
            payload: EventPayload::OutputDelta {
                text: "x".repeat(bytes),
            },
        };
        let started = Instant::now();
        for sequence in 1..=count {
            event.sequence = sequence;
            black_box(
                session
                    .apply(black_box(&event))
                    .expect("valid benchmark fixture"),
            );
        }
        let elapsed = started.elapsed();
        assert!(session.output.bytes() <= OUTPUT_WINDOW_BYTES);
        println!(
            "projection bytes={bytes} events={count} elapsed_ms={:.3} ns_per_event={:.1} retained_bytes={} bound_bytes={OUTPUT_WINDOW_BYTES}",
            elapsed.as_secs_f64() * 1000.0,
            elapsed.as_nanos() as f64 / count as f64,
            session.output.bytes()
        );
    }
}
