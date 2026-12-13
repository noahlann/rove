use rove_core::{EventPayload, Session, SessionEvent};
use rove_store::Store;
use std::time::Instant;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let directory = tempfile::tempdir()?;
    let path = directory.path().join("cursor.db");
    let mut store = Store::open(&path)?;
    let session = Session::new("cursor-bench", "fixture", "fixture", "fixture", "epoch-1");
    store.create_session(&session, 0)?;
    let text = "x".repeat(256);
    let start = Instant::now();
    for first in (1..=100_000u64).step_by(64) {
        let events = (first..=(first + 63).min(100_000))
            .map(|sequence| SessionEvent {
                sequence,
                session_id: session.id.clone(),
                runtime_epoch: session.runtime_epoch.clone(),
                recorded_at_ms: sequence as i64,
                payload: EventPayload::OutputDelta { text: text.clone() },
            })
            .collect::<Vec<_>>();
        store.append_batch(&events)?;
    }
    let append_elapsed = start.elapsed();
    let mut samples = Vec::with_capacity(400);
    for after in [0u64, 10_000, 50_000, 99_000] {
        for _ in 0..100 {
            let start = Instant::now();
            let page = store.events(&session.id, after, 200)?;
            let elapsed = start.elapsed();
            assert_eq!(page.len(), 200);
            assert_eq!(page[0].sequence, after + 1);
            assert_eq!(page[199].sequence, after + 200);
            samples.push(elapsed.as_micros());
        }
    }
    samples.sort_unstable();
    let projection = store.session(&session.id)?;
    assert_eq!(projection.last_seq, 100_000);
    assert_eq!(projection.output.bytes(), 64 * 1024);
    println!("fixture_events=100000 output_bytes=256 batch_events=64 synchronous=FULL");
    println!(
        "append_ms={:.3} samples={} page_events=200 query_p50_us={} query_p95_us={} query_p99_us={}",
        append_elapsed.as_secs_f64() * 1000.0,
        samples.len(),
        samples[199],
        samples[379],
        samples[395]
    );
    println!("query_plan={:?}", store.event_query_plan()?);
    println!(
        "database_bytes={} wal_bytes={}",
        path.metadata()?.len(),
        path.with_file_name("cursor.db-wal").metadata()?.len()
    );
    Ok(())
}
