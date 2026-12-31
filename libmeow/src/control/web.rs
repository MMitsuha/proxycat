use super::{allowed, has_traversal, SERVER};
use crate::session::Live;
use anyhow::Result;
use axum::{
    body::Body,
    http::{Request, StatusCode},
    response::IntoResponse,
};
use hyper_util::{rt::TokioIo, service::TowerToHyperService};
use std::{
    future::Future,
    pin::Pin,
    sync::{atomic::Ordering, Arc},
    task::{Context as TaskContext, Poll},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    net::{TcpListener, TcpStream},
    sync::mpsc,
    task::{JoinHandle, JoinSet},
    time::timeout,
};
use tokio_util::sync::{CancellationToken, WaitForCancellationFutureOwned};

struct CancellableIo {
    inner: TcpStream,
    token: CancellationToken,
    cancelled: Pin<Box<WaitForCancellationFutureOwned>>,
    _guard: mpsc::Sender<()>,
}

impl CancellableIo {
    fn new(inner: TcpStream, token: CancellationToken, guard: mpsc::Sender<()>) -> Self {
        let cancelled = Box::pin(token.clone().cancelled_owned());
        Self {
            inner,
            token,
            cancelled,
            _guard: guard,
        }
    }

    fn check_cancelled(&mut self, cx: &mut TaskContext<'_>) -> std::io::Result<()> {
        if self.token.is_cancelled() || self.cancelled.as_mut().poll(cx).is_ready() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::ConnectionAborted,
                "Web controller stopped",
            ));
        }
        Ok(())
    }
}

impl AsyncRead for CancellableIo {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        if let Err(err) = self.check_cancelled(cx) {
            return Poll::Ready(Err(err));
        }
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl AsyncWrite for CancellableIo {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &[u8],
    ) -> Poll<std::io::Result<usize>> {
        if let Err(err) = self.check_cancelled(cx) {
            return Poll::Ready(Err(err));
        }
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<std::io::Result<()>> {
        if let Err(err) = self.check_cancelled(cx) {
            return Poll::Ready(Err(err));
        }
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
    ) -> Poll<std::io::Result<()>> {
        if let Err(err) = self.check_cancelled(cx) {
            return Poll::Ready(Err(err));
        }
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

pub(super) struct WebServer {
    cancel: CancellationToken,
    task: JoinHandle<()>,
}

impl WebServer {
    pub(super) async fn stop(self) {
        self.cancel.cancel();
        let _ = self.task.await;
    }
}

pub(super) fn web_task(live: &Arc<Live>, listener: TcpListener) -> WebServer {
    let weak = Arc::downgrade(live);
    let app = live.router.clone().layer(axum::middleware::from_fn(
        move |req: Request<Body>, next: axum::middleware::Next| {
            let weak = weak.clone();
            async move {
                let path = req.uri().path();
                let visible = weak.upgrade().is_some_and(|live| {
                    !live.stopped.load(Ordering::Acquire)
                        && !live.revoked.load(Ordering::Acquire)
                        && !live.settings.read().disable_external_controller
                });
                if !visible
                    || has_traversal(path)
                    || !(allowed(req.method().as_str(), path, false)
                        || (req.method() == "GET" && (path == "/ui" || path.starts_with("/ui/"))))
                {
                    return StatusCode::FORBIDDEN.into_response();
                }
                next.run(req).await
            }
        },
    ));
    let cancel = live.shutdown.child_token();
    let task_cancel = cancel.clone();
    let task = tokio::spawn(async move {
        let (guard_tx, mut guard_rx) = mpsc::channel::<()>(1);
        let mut conns = JoinSet::new();
        loop {
            tokio::select! {
                biased;
                _ = task_cancel.cancelled() => break,
                next = listener.accept() => {
                    match next {
                        Ok((stream, _)) => {
                            let io = TokioIo::new(CancellableIo::new(
                                stream,
                                task_cancel.clone(),
                                guard_tx.clone(),
                            ));
                            let service = TowerToHyperService::new(app.clone());
                            let conn_cancel = task_cancel.clone();
                            conns.spawn(async move {
                                let conn = hyper::server::conn::http1::Builder::new()
                                    .serve_connection(io, service)
                                    .with_upgrades();
                                tokio::select! {
                                    biased;
                                    _ = conn_cancel.cancelled() => {}
                                    _ = conn => {}
                                }
                            });
                        }
                        Err(_) => {
                            tokio::select! {
                                biased;
                                _ = task_cancel.cancelled() => break,
                                _ = tokio::time::sleep(Duration::from_millis(200)) => {}
                            }
                        }
                    }
                }
                _ = conns.join_next(), if !conns.is_empty() => {}
            }
        }
        drop(listener);
        drop(guard_tx);
        conns.abort_all();
        while conns.join_next().await.is_some() {}
        let _ = timeout(Duration::from_secs(2), guard_rx.recv()).await;
    });
    WebServer { cancel, task }
}

/// Bind a replacement before publishing the change. The dispatcher only
/// permits this operation when a live private command session owns the API.
pub async fn bind_web(enable: bool) -> Result<Option<TcpListener>> {
    if !enable {
        return Ok(None);
    }
    Ok(Some(
        TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 9090)).await?,
    ))
}

pub async fn change_web(listener: Option<TcpListener>) {
    let old = {
        let mut server = SERVER.lock();
        server.as_mut().and_then(|server| server.web.take())
    };
    if let Some(task) = old {
        task.stop().await;
    }
    if let Some(listener) = listener {
        let mut server = SERVER.lock();
        if let Some(server) = server.as_mut() {
            if !server.endpoint.live.stopped.load(Ordering::Acquire)
                && !server.endpoint.live.revoked.load(Ordering::Acquire)
            {
                server.web = Some(web_task(&server.endpoint.live, listener));
            }
        }
    }
}
