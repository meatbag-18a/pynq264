//! UDP client for the board's control port: request/reply with retries, fire-and-forget
//! sends (keepalive), and draining unsolicited replies.

use crate::proto::Reply;
use std::io::ErrorKind;
use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::time::{Duration, Instant};

pub struct Ctl {
    sock: UdpSocket,
    pub board: SocketAddr,
    timeout: Duration,
    retries: u32,
}

impl Ctl {
    /// `bind`: the local address to send from (the board streams to the address `start`
    /// came from).
    pub fn new(board: SocketAddr, bind: IpAddr, timeout: Duration, retries: u32) -> Result<Ctl, String> {
        let sock = UdpSocket::bind(SocketAddr::new(bind, 0))
            .map_err(|e| format!("control socket on {}: {}", bind, e))?;
        Ok(Ctl { sock, board, timeout, retries: retries.max(1) })
    }

    /// Send a request and wait for its reply (re-sent up to `retries` times). Replies to
    /// other requests (late keepalive or nack replies) are skipped.
    pub fn request(&self, text: &str) -> Result<Reply, String> {
        self.drain();
        for _ in 0..self.retries {
            self.send_only(text)?;
            let deadline = Instant::now() + self.timeout;
            loop {
                let left = deadline.saturating_duration_since(Instant::now());
                if left.is_zero() {
                    break;
                }
                let _ = self.sock.set_read_timeout(Some(left));
                let mut buf = [0u8; 2048];
                match self.sock.recv_from(&mut buf) {
                    Ok((n, src)) => {
                        if src.ip() != self.board.ip() {
                            continue;
                        }
                        let r = Reply::parse(&buf[..n]);
                        if r.answers(text) {
                            return Ok(r);
                        }
                    }
                    Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => break,
                    // e.g. ICMP port unreachable reported on the next receive (Linux, Windows)
                    Err(e) if e.kind() == ErrorKind::ConnectionReset || e.kind() == ErrorKind::ConnectionRefused => break,
                    Err(e) => return Err(format!("control socket: {}", e)),
                }
            }
        }
        Err(format!(
            "no reply from {} to '{}' ({} tries, {} ms each): board not reachable? (check the cable, \
             this PC's address in 192.168.1.0/24, `ping {}`)",
            self.board, text, self.retries, self.timeout.as_millis(), self.board.ip()))
    }

    pub fn send_only(&self, text: &str) -> Result<(), String> {
        self.sock
            .send_to(text.as_bytes(), self.board)
            .map(|_| ())
            .map_err(|e| format!("send to {}: {}", self.board, e))
    }

    /// Replies that arrived without being waited for (keepalive replies), without blocking.
    pub fn drain(&self) -> Vec<Reply> {
        let mut out = Vec::new();
        let _ = self.sock.set_nonblocking(true);
        let mut buf = [0u8; 2048];
        loop {
            match self.sock.recv_from(&mut buf) {
                Ok((n, src)) => {
                    if src.ip() == self.board.ip() {
                        out.push(Reply::parse(&buf[..n]));
                    }
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => break,
                Err(e) if e.kind() == ErrorKind::ConnectionReset || e.kind() == ErrorKind::ConnectionRefused => continue,
                Err(_) => break,
            }
        }
        let _ = self.sock.set_nonblocking(false);
        out
    }
}
