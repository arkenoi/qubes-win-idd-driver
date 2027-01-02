// pretend PORT DIR WAYLAND-SOCKET [way=N]: the host's side of virtio-gpu for tests without Xen.
//   Registers: TCP 127.0.0.1:PORT, 16 bytes a request {op, a, b: u64}, 4 bytes an answer. Interrupts: PORT+1, a byte each.
//   Lent memory: files in DIR. Their pages get numbers that are out of order on purpose, as grants can be. What isn't lent stops this program.
//   way=N: only blobs asked for with exactly these flags become files, as hosts differ there. The queue, the commands and what is refused follow the virtio standard.
// SPDX-License-Identifier: GPL-2.0-or-later
use magma_gpu::util::{Handle, OwnedDescriptor, MAGMA_GPU_HANDLE_TYPE_MEM_SHM};
use rutabaga_gfx::*;
use std::collections::BTreeMap;
use std::fs::File;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::os::fd::AsRawFd;
use std::sync::{Arc, Mutex};

struct Region { file: File, base: usize, pages: usize }
#[derive(Default)]
struct Shared {
    regions: Vec<Region>,
    grants: BTreeMap<u32, (usize, usize)>,
    num: u32, desc: u64, avail: u64, used: u64, avail_at: u16, used_at: u16,
    irq: u32, pending: BTreeMap<(u32, u8, u64), (u16, usize, u32)>,
    line: Option<TcpStream>,
}
impl Shared {
    fn at(&self, a: u64, n: usize) -> *mut u8 {
        assert!(a >> 63 == 1, "{a:#x} isn't a lent page");
        let (r, p) = *self.grants.get(&(((a & !(1 << 63)) >> 12) as u32)).unwrap_or_else(|| panic!("{a:#x} was never lent"));
        let o = (a & 4095) as usize;
        assert!(o + n <= 4096, "{a:#x} + {n} reaches over its page");
        (self.regions[r].base + p * 4096 + o) as *mut u8
    }
    fn span(&self, a: u64, n: usize) -> Vec<(*mut u8, usize)> { // over several pages, when their numbers follow each other
        let (mut a, mut n, mut v) = (a, n, vec![]);
        while n > 0 { let k = n.min(4096 - (a & 4095) as usize); v.push((self.at(a, k), k)); a += k as u64; n -= k; }
        v
    }
    fn u16(&self, a: u64) -> u16 { unsafe { std::ptr::read_volatile(self.at(a, 2) as *const u16) } }
    fn done(&mut self, head: u16, written: u32) {
        let e = self.at(self.used + 4 + 8 * (self.used_at as u64 % self.num as u64), 8) as *mut u32;
        unsafe { e.write_volatile(head as u32); e.add(1).write_volatile(written); }
        self.used_at = self.used_at.wrapping_add(1);
        std::sync::atomic::fence(std::sync::atomic::Ordering::SeqCst);
        unsafe { (self.at(self.used + 2, 2) as *mut u16).write_volatile(self.used_at) };
        std::sync::atomic::fence(std::sync::atomic::Ordering::SeqCst);
        if self.u16(self.avail) & 1 == 0 { self.irq |= 1; if let Some(l) = &mut self.line { let _ = l.write_all(&[1]); } }
    }
}
fn w(b: &[u8], i: usize) -> u32 { u32::from_le_bytes(b[i * 4..i * 4 + 4].try_into().unwrap()) }
fn l(b: &[u8], i: usize) -> u64 { u64::from_le_bytes(b[i * 4..i * 4 + 8].try_into().unwrap()) }

fn library(s: &Arc<Mutex<Shared>>, wayland: &str) -> Rutabaga {
    let t = s.clone();
    let fences = RutabagaFenceHandler::new(move |f: RutabagaFence| {
        let mut s = t.lock().unwrap();
        if let Some((head, p, n)) = s.pending.remove(&(f.ctx_id, f.ring_idx, f.fence_id)) {
            unsafe { (p as *mut u32).write_volatile(0x1100) };
            s.done(head, n);
        }
    });
    RutabagaBuilder::new(1 << 5, fences).set_rutabaga_paths(Some(vec![RutabagaPath { path: wayland.into(), path_type: 1 }])).build().expect("the library doesn't start")
}

fn command(s: &Arc<Mutex<Shared>>, gpu: &mut Rutabaga, way: Option<u32>, q: &mut [u8]) -> Result<Vec<u8>, String> {
    let (kind, ctx) = (w(q, 0), w(q, 4));
    let mut a = vec![0u8; 24];
    a[0..4].copy_from_slice(&0x1100u32.to_le_bytes());
    let e = |x: RutabagaError| x.to_string();
    match kind {
        0x108 => {
            let (id, version, size) = gpu.get_capset_info(w(q, 6)).map_err(e)?;
            a[0..4].copy_from_slice(&0x1102u32.to_le_bytes());
            for v in [id, version, size, 0] { a.extend(v.to_le_bytes()); }
        }
        0x109 => { a[0..4].copy_from_slice(&0x1103u32.to_le_bytes()); a.extend(gpu.get_capset(w(q, 6), w(q, 7)).map_err(e)?); }
        0x10c => {
            let c = ResourceCreateBlob { blob_mem: w(q, 7), blob_flags: w(q, 8), blob_id: l(q, 10), size: l(q, 12) };
            let s = s.lock().unwrap();
            let (mut iov, mut pages) = (vec![], vec![]);
            for i in 0..w(q, 9) as usize {
                let (at, n) = (l(q, 14 + i * 4), w(q, 14 + i * 4 + 2) as usize);
                for (p, k) in s.span(at, n) { iov.push(RutabagaIovec { base: p as _, len: k }); pages.push(p as usize); }
            }
            let whole = s.regions.iter().find(|r| pages.len() == r.pages && pages.iter().enumerate().all(|(i, p)| *p == r.base + i * 4096));
            let asked = way.map_or(c.blob_flags & 2 != 0, |x| x == c.blob_flags);
            let handle = match whole {
                Some(r) if asked && c.blob_mem == 1 => Some(Handle { os_handle: OwnedDescriptor::from(r.file.try_clone().unwrap()), handle_type: MAGMA_GPU_HANDLE_TYPE_MEM_SHM }.into()),
                _ => None,
            };
            drop(s);
            gpu.resource_create_blob(ctx, w(q, 6), c, if iov.is_empty() { None } else { Some(iov) }, handle).map_err(e)?;
        }
        0x102 => gpu.unref_resource(w(q, 6)).map_err(e)?,
        0x200 => gpu.create_context(ctx, w(q, 7), None).map_err(e)?,
        0x201 => gpu.destroy_context(ctx).map_err(e)?,
        0x202 => gpu.context_attach_resource(ctx, w(q, 6)).map_err(e)?,
        0x207 => { let n = w(q, 6) as usize; gpu.submit_command(ctx, q.get_mut(32..32 + n).ok_or("shorter than it says")?, &[]).map_err(e)? }
        _ => return Err(format!("command {kind:#x} isn't known")),
    }
    Ok(a)
}

fn queue(s: &Arc<Mutex<Shared>>, gpu: &mut Rutabaga, way: Option<u32>) {
    loop {
        let (head, mut q, answer);
        {
            let mut s = s.lock().unwrap();
            if s.avail_at == s.u16(s.avail + 2) { return; }
            head = s.u16(s.avail + 4 + 2 * (s.avail_at as u64 % s.num as u64));
            s.avail_at = s.avail_at.wrapping_add(1);
            q = vec![];
            let (mut i, mut out) = (head, vec![]);
            loop {
                assert!((i as u32) < s.num, "descriptor {i} is outside the queue");
                let d = s.at(s.desc + 16 * i as u64, 16);
                let (at, n, flags, next) = unsafe { ((d as *const u64).read(), (d.add(8) as *const u32).read(), (d.add(12) as *const u16).read(), (d.add(14) as *const u16).read()) };
                for (p, k) in s.span(at, n as usize) { if flags & 2 != 0 { out.push((p as usize, k)) } else { q.extend(unsafe { std::slice::from_raw_parts(p, k) }) } }
                if flags & 1 == 0 { break; }
                i = next;
            }
            answer = out;
        }
        let fenced = w(&q, 1) & 1 != 0;
        let (fence, ctx, ring) = (l(&q, 2), w(&q, 4), q[20]);
        let r = command(s, gpu, way, &mut q);
        let a = r.unwrap_or_else(|e| { eprintln!("refused {:#x}: {e}", w(&q, 0)); let mut a = vec![0u8; 24]; a[0..4].copy_from_slice(&0x1200u32.to_le_bytes()); a });
        unsafe { std::ptr::copy_nonoverlapping(a.as_ptr(), answer[0].0 as *mut u8, a.len().min(answer[0].1)) };
        if fenced && w(&a, 0) == 0x1100 {
            s.lock().unwrap().pending.insert((ctx, ring, fence), (head, answer[0].0, a.len() as u32));
            if gpu.create_fence(RutabagaFence { flags: w(&q, 1), fence_id: fence, ctx_id: ctx, ring_idx: ring }).is_ok() { continue; }
            s.lock().unwrap().pending.remove(&(ctx, ring, fence));
        }
        s.lock().unwrap().done(head, a.len() as u32);
    }
}

fn main() {
    struct Log;
    impl log::Log for Log { fn enabled(&self, _: &log::Metadata) -> bool { true } fn log(&self, r: &log::Record) { eprintln!("library: {}", r.args()) } fn flush(&self) {} }
    log::set_logger(&Log).unwrap(); log::set_max_level(log::LevelFilter::Info);
    let a: Vec<String> = std::env::args().collect();
    let (port, dir, wayland) = (a[1].parse::<u16>().unwrap(), &a[2], &a[3]);
    let way = a.get(4).and_then(|x| x.strip_prefix("way=")).map(|x| x.parse().unwrap());
    let (regs, lines) = (TcpListener::bind(("127.0.0.1", port)).unwrap(), TcpListener::bind(("127.0.0.1", port + 1)).unwrap());
    println!("ready");
    for c in regs.incoming() { // one guest after the other
        let mut c = c.unwrap(); c.set_nodelay(true).unwrap();
        let line = lines.accept().unwrap().0; line.set_nodelay(true).unwrap();
        let s = Arc::new(Mutex::new(Shared { line: Some(line), ..Default::default() }));
        let mut gpu: Option<Rutabaga> = None;
        let (mut osel, mut tsel, mut takes, mut status, mut b) = (0u32, 0u32, 0u64, 0u32, [0u8; 16]);
        let offers: u64 = 1 | 1 << 3 | 1 << 4 | 1 << 5 | 1 << 32 | 1 << 33;
        while c.read_exact(&mut b).is_ok() {
            let (op, r, v) = (w(&b, 0), w(&b, 1), l(&b, 2));
            let mut out = 0u32;
            match op {
                1 => { let s = s.lock().unwrap(); out = match r {
                    0 => 0x74726976, 4 => 2, 8 => 16, 0x10 => if osel == 0 { offers as u32 } else if osel == 1 { (offers >> 32) as u32 } else { 0 },
                    0x34 => 1024, 0x60 => s.irq, 0x70 => status, 0x10c => gpu.as_ref().map_or(1, |g| g.get_num_capsets()), 0x110 => 4096, _ => 0 } }
                2 => { let v = v as u32; let mut g = s.lock().unwrap();
                    let lo = |x: u64| x & !0xffffffff | v as u64; let hi = |x: u64| x & 0xffffffff | (v as u64) << 32;
                    match r {
                        0x14 => osel = v, 0x24 => tsel = v, 0x20 => takes = if tsel == 0 { takes & !0xffffffff | v as u64 } else { takes & 0xffffffff | (v as u64) << 32 },
                        0x38 => g.num = v, 0x80 => g.desc = lo(g.desc), 0x84 => g.desc = hi(g.desc), 0x90 => g.avail = lo(g.avail), 0x94 => g.avail = hi(g.avail),
                        0xa0 => g.used = lo(g.used), 0xa4 => g.used = hi(g.used), 0x64 => g.irq &= !v,
                        0x50 => { drop(g); queue(&s, gpu.as_mut().expect("notified before DRIVER_OK"), way) }
                        0x70 => { drop(g);
                            status = v;
                            if v & 8 != 0 && (takes & !offers != 0 || takes >> 32 & 3 != 3) { status &= !8 }
                            if v == 0 { gpu = None; takes = 0; let mut g = s.lock().unwrap(); g.pending.clear(); g.irq = 0; g.avail_at = 0; g.used_at = 0; }
                            if v & 4 != 0 { gpu = Some(library(&s, wayland)) } }
                        _ => {} } }
                3 => { // file r of v pages; their numbers follow
                    let file = File::options().read(true).write(true).open(format!("{dir}/{r}")).unwrap();
                    let n = v as usize;
                    let base = unsafe { libc::mmap(std::ptr::null_mut(), n * 4096, 3, libc::MAP_SHARED, file.as_raw_fd(), 0) } as usize;
                    assert!(base != usize::MAX);
                    let mut refs = vec![0u8; n * 4]; c.read_exact(&mut refs).unwrap();
                    let mut g = s.lock().unwrap(); let id = g.regions.len();
                    for i in 0..n { assert!(g.grants.insert(w(&refs, i), (id, i)).is_none(), "lent twice"); }
                    g.regions.push(Region { file, base, pages: n }); }
                _ => panic!("what?"),
            }
            if c.write_all(&out.to_le_bytes()).is_err() { break; }
        }
        eprintln!("the guest went");
    }
}
