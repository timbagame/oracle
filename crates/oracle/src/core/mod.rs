//! Core oracle: completion, event processing, scanning and signing.

pub mod completion;
pub mod events;
pub mod expiry;
pub mod registry;
pub mod scan;
pub mod service;
pub mod signer;
#[cfg(test)]
pub mod signer_scenarios;
#[cfg(test)]
pub mod testing;
pub mod types;

/// Aborts a timer unless it is the task currently running (a fired timer
/// clearing itself must not cancel its own continuation).
fn cancel_timer(timer: Option<tokio::task::JoinHandle<()>>) {
    if let Some(timer) = timer {
        if tokio::task::try_id() != Some(timer.id()) {
            timer.abort();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::cancel_timer;
    use std::time::Duration;
    use tokio::sync::oneshot;

    #[tokio::test]
    async fn cancelling_a_timer_aborts_it() {
        let (alive, gone) = oneshot::channel::<()>();
        let timer = tokio::spawn(async move {
            let _alive = alive;
            std::future::pending::<()>().await;
        });
        cancel_timer(Some(timer));
        // The abort drops the task and its sender.
        let result = tokio::time::timeout(Duration::from_secs(5), gone).await;
        assert!(matches!(result, Ok(Err(_))), "{result:?}");
        cancel_timer(None);
    }

    #[tokio::test]
    async fn a_timer_that_clears_itself_keeps_running() {
        let (handle_tx, handle_rx) = oneshot::channel();
        let (done_tx, done_rx) = oneshot::channel();
        let timer = tokio::spawn(async move {
            let Ok(own) = handle_rx.await else { return };
            cancel_timer(Some(own));
            tokio::task::yield_now().await;
            let _ = done_tx.send(());
        });
        assert!(handle_tx.send(timer).is_ok());
        let result = tokio::time::timeout(Duration::from_secs(5), done_rx).await;
        assert!(matches!(result, Ok(Ok(()))), "{result:?}");
    }
}
